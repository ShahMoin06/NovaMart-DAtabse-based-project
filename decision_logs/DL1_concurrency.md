# Decision Log 1: Concurrency — Deadlocks, Phantom Inventory, NovaPay Lost Updates

## Quantitative Diagnosis

**Deadlocks:**
- Frequency: 1 deadlock event every 20 minutes during business hours
- Each deadlock triggers application retry loop; under heavy load, the retry amplifies pressure and produces additional deadlocks
- Operations team procedure: restart connection pool when alert threshold exceeded — takes 3–4 minutes of degraded service
- Root cause identified: Two code paths acquire locks on Inventory and OrderItems in opposite order. Order placement: locks Inventory first, then OrderItems. Order cancellation (third-party logistics vendor code): locks OrderItems first, then Inventory. Concurrent execution = deadly embrace.

**Phantom Inventory:**
- 847 incidents in Q3 (3 months)
- 134 incidents: NovaMart fulfilled by drawing from a different store — direct express shipping cost
- 713 incidents: customer received cancellation after confirmed payment
- Direct support cost: PKR 2.3 million last quarter (not including brand damage)
- Root cause: Read-decide-write sequence for inventory without isolation control. Two concurrent checkout sessions both read the same available quantity, both decide the purchase is valid, both decrement — driving inventory negative.
- Temporal pattern: incidents cluster Friday evenings and sale events (high concurrent checkout activity)

**NovaPay Lost Updates:**
- 2,847 customer accounts with incorrect available_credit balances at any given weekly snapshot
- Discrepancies range PKR 500 to PKR 340,000 per account
- Manual reconciliation cost: 14 person-hours per week
- Root cause: Every code path that modifies available_credit performs read-compute-write without a version check. Under concurrent access on payday weekends, updates race. Last writer wins; earlier writes are silently overwritten. Audit log records each operation correctly (sum is correct); the database value drifts.
- Maximum observed concurrent writers to a single available_credit value: 8 (payday weekend, customer with 8 active plans)

---

## Options Considered

### Option A: Serializable Snapshot Isolation (SSI)
Set all relevant transactions to `ISOLATION LEVEL SERIALIZABLE`.

**Pros:**
- Mathematically elegant — eliminates all serialization anomalies automatically
- No schema changes required
- PostgreSQL 16's SSI implementation (Cahill, Röhm & Fekete, TODS 2009) uses predicate locking with relatively low overhead for read-heavy workloads
- Would handle phantom inventory correctly by detecting the read-write conflict

**Cons:**
- Serialization failures are returned to the application as errors (`ERROR: could not serialize access due to concurrent update`, code `40001`)
- NovaMart's Node.js middleware currently has no retry logic for serialization failures — all paths assume success or throw immediately
- Implementing robust retry logic across 4,800 lines of middleware, the Python NovaPay backend, and the Java POS system is a multi-week effort
- Risk: without retry logic, SSI produces user-visible errors instead of silently lost updates — trading one problem for a more visible one
- The third-party vendor logistics code cannot be modified (acquired company, no source access) — SSI failures from vendor code cannot be caught and retried

**Would choose if:** Application had existing retry infrastructure, or if we had 8+ weeks instead of 30 days.

### Option B: Optimistic Concurrency Control (OCC) via Version Column
Add a `version` integer column to affected tables. Applications read version, compute new state, write with `WHERE version = expected_version`. If 0 rows updated, retry.

**Reference:** Bernstein, Goodman & Haas (ICDE 2020), *Optimistic Concurrency Control Revisited*. Wu et al. (VLDB 2021), *BCC: Reducing False Aborts in OCC*.

**Pros:**
- Explicit retry logic controlled by the application — testable, observable, logged
- Works well for available_credit updates specifically (low write contention per account outside of payday weekends)
- No isolation level change required

**Cons:**
- Requires schema changes (version column) on every affected table
- Requires application code changes on every write path
- Does NOT solve the inventory phantom problem alone — phantom inventory requires either SELECT FOR UPDATE or SSI at the point of the read-decide-write, not just at the write step

### Option C: Pessimistic Row-Level Locking with Enforced Global Lock Ordering
Use `SELECT ... FOR UPDATE` to acquire exclusive row locks before the critical read-decide-write sequence. Enforce a strict global lock acquisition order: always lock **Inventory before OrderItems**, regardless of the operation type (placement or cancellation).

**Reference:** Gray & Reuter, *Transaction Processing: Concepts and Techniques* (1992). Deadlock prevention via ordered lock acquisition is the classical solution and does not require serializable isolation.

**Pros:**
- Directly eliminates the deadlock root cause: impossible to have a cycle if both code paths acquire locks in the same order
- Directly eliminates phantom inventory: the SELECT FOR UPDATE holds the row lock until commit, so a second session cannot read the same quantity and independently decrement it
- Does not require retry logic for serialization failures (locks are acquired, not failed)
- Implementable in the existing Node.js middleware without touching the Python or Java codebases for the deadlock fix

**Cons:**
- Slightly lower throughput under low contention compared to OCC (lock overhead even when no conflict)
- Lock wait time is bounded by `lock_timeout` setting but can still cause queuing under very high concurrency
- Third-party vendor code cannot be directly modified — requires a workaround (advisory lock wrapper) until vendor code is replaced

---

## Option Chosen: Pessimistic Row-Level Locking + Enforced Global Lock Order + OCC for NovaPay Credit

**Justification:**

The three concurrency problems require two different tools:

**For inventory checkout and deadlocks:** Pessimistic locking with SELECT FOR UPDATE, combined with enforced lock order (Inventory → OrderItems in all paths). This is implementable immediately. The vendor code workaround (advisory lock wrapper in `src/middleware/vendor_lock_wrapper.js`) serializes vendor operations with our checkout flow at the advisory lock level, avoiding the inversion without modifying vendor code.

**For NovaPay available_credit:** Optimistic concurrency with version column. The contention pattern here is different — conflicts are relatively rare except on payday weekends, and OCC with retry is appropriate. The version column is added in migration 02, and the retry logic is implemented in `src/middleware/novapay_credit_service.js` with exponential backoff and a 5-attempt ceiling.

SSI was the academically preferable choice but is not viable within the 30-day window given the absence of retry infrastructure across three codebases. We document this as a recommended upgrade in the long-term roadmap.

---

## Trade-offs Accepted

- Pessimistic locking under low-contention is slightly slower than OCC (lock acquisition overhead). On the current hardware (128GB RAM, NVMe), this overhead is negligible relative to the 47-second search query.
- Advisory lock wrapper for vendor code introduces a serialization point for vendor logistics operations. This is a deliberate bottleneck — vendor operations are now serialized per (product, store) pair. Under high volume this could become a concern, but it is vastly preferable to intermittent deadlocks that degrade the entire connection pool.
- OCC for NovaPay requires client-side retry. In the rare case of 5 consecutive version conflicts (the retry ceiling), the operation fails and is surfaced to the application. This is a visible failure mode that was previously a silent data corruption. We consider visibility an improvement.

## Conditions Under Which We Would Choose Differently

If the retry infrastructure existed across all three codebases (Node.js, Python, Java), SSI would be the preferred solution — it eliminates all anomalies without requiring the application to know about lock ordering at all. This should be the target architecture for the next 6-month engineering cycle.

---

*References:*
- Cahill, Röhm & Fekete. *Serializable Isolation for Snapshot Databases*. ACM TODS 2009.
- Bernstein, Goodman & Haas. *Optimistic Concurrency Control Revisited*. ICDE 2020.
- Wu et al. *BCC: Reducing False Aborts in OCC with Low Cost for In-Memory Databases*. VLDB 2021.
- Gray & Reuter. *Transaction Processing: Concepts and Techniques*. Morgan Kaufmann 1992.
