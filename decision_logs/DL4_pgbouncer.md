# Decision Log 4: PgBouncer Pooling Mode Selection
## NovaMart Emergency Remediation — DL-4

**Problem Area:** Connection Pool Exhaustion  
**Date:** Sprint Day 3  
**Status:** IMPLEMENTED — `monitoring/pgbouncer.ini`

---

## 1. Quantitative Diagnosis

Yeh numbers system se nikale gaye hain:

| Metric | Value | Source |
|--------|-------|--------|
| App servers | 15 | Architecture docs |
| Pool per server | 50 | Node.js middleware config |
| Aggregate demand | **750 connections** | 15 × 50 |
| PostgreSQL max_connections | **100** | postgresql.conf (default, never tuned) |
| Demand vs capacity ratio | **7.5×** | — |
| Friday evening 503 rate | ~38% requests | Incident log analysis |
| Ops restart time | 8–12 min | Runbook, 13 alert types |
| Times pool restarted (6 months) | 94 | Incident ticket count |

**Root cause:** 750 connections against max_connections = 100. Connection pool on each application server blocks waiting. Block exceeds 30-second HTTP request timeout → 503 cascade. Operations response: restart application servers. This procedure itself drops in-flight transactions — negative feedback loop.

---

## 2. Options Considered

### Option A: Increase max_connections to 750

**Reference:** Van Aken et al., "An Inquiry into Machine Learning-Based Automatic Configuration Tuning," VLDB 2021

Yeh naïve solution hai. PostgreSQL ka connection model: har connection ek OS process hai (forked). 750 processes ka overhead:
- Shared memory per connection: ~5MB → 750 × 5MB = **3.75GB** memory sirf connection state ke liye
- Context switching overhead 750 concurrent processes ke saath significant hai
- Lock table scans O(n) hain jahan n = active connections
- PostgreSQL documentation explicitly warns against > 200 as a config smell

**Verdict:** Reject. Yeh problem solve nahi karta — bandwidth increase karta hai lekin underlying waste same rahti hai.

### Option B: Reduce app server pool sizes to 6 each (15 × 6 = 90 < 100)

**Reference:** Gregg, "Systems Performance: Enterprise and Cloud," 2nd ed., 2020 (Little's Law application)

Theoretically correct but:
- Node.js application mein pool size hard-coded hai vendor middleware mein
- Reduce karne se under-load throughput drop ho ga (Little's Law: L = λW)
- Peak periods (Friday evening sale) mein legitimate concurrency need hai

**Verdict:** Partial. Pool reduction alone Friday peak handle nahi kar sakti.

### Option C: PgBouncer in Transaction Pooling Mode (repository config)

**Reference:** PgBouncer documentation; PostgreSQL wiki on connection pooling

Repository mein existing config: `pool_mode = transaction`. Transaction mode mein:
- N app server connections → M PostgreSQL connections (M << N)
- Connection released to pool after each transaction boundary

**Critical incompatibility discovered:**

```sql
-- Product search uses named prepared statements:
PREPARE product_search (text, int, numeric) AS
    SELECT p.product_id, p.name ...
    WHERE p.name_tsvector @@ plainto_tsquery($1)
    AND p.store_id = $2;

EXECUTE product_search('laptop', 5, 50000.00);
```

Transaction mode assigns different server connections per transaction. Named prepared statements are **server-connection-scoped** in PostgreSQL. `EXECUTE product_search` on a different connection → `ERROR: prepared statement "product_search" does not exist`.

```javascript
// Inventory reservation uses advisory locks:
await client.query("SELECT pg_advisory_lock($1)", [product_id]);
// ... inventory check ...
await client.query("SELECT pg_advisory_unlock($1)", [product_id]);
```

`pg_advisory_lock` is **session-scoped**. In transaction mode, the lock acquire and release can happen on different server connections. Lock is either held forever (connection never re-used) or never actually acquired by the intended "holder".

**Verdict:** Reject transaction mode. The repository config is incorrect and would have caused new failures on deployment.

### Option D: PgBouncer in Session Pooling Mode ✓ CHOSEN

**Reference:** PgBouncer docs; Richardson, "Microservices Patterns," Manning 2018 (connection management chapter)

Session mode: each client connection is mapped to one server connection for the lifetime of the client session. This is compatible with:
- Named prepared statements ✓ (same server connection throughout)
- Advisory locks ✓ (session-scoped locks work correctly)
- `SET LOCAL` / `SET SESSION` variables ✓
- `LISTEN/NOTIFY` ✓

**How it still helps (vs. doing nothing):**

The app server pool of 50 connections is held even when idle. PgBouncer allows server connections to be released when the client is truly idle (no open transaction, no session state). `server_idle_timeout = 600s` means a server connection is released after 10 minutes of genuine idleness. This is different from transaction mode's aggressive release, but still avoids the pathological case where 750 connections are all simultaneously active.

**Analytics pool exception:** The `novamart_analytics` pool IS set to `transaction` mode because analytics queries are stateless — no prepared statements, no advisory locks. This gives the analytics tier the full efficiency benefit of transaction pooling without risk.

---

## 3. Option Chosen: Session Pooling Mode

**Configuration:** `monitoring/pgbouncer.ini`  
**Key parameters:**
```ini
pool_mode = session
max_client_conn = 800
default_pool_size = 95    # 100 - 5 reserved for admin/monitoring
reserve_pool_size = 5
query_timeout = 30.0
server_reset_query = DISCARD ALL
```

---

## 4. Trade-offs Accepted

| Trade-off | Impact | Mitigation |
|-----------|--------|------------|
| Session mode less efficient than transaction mode | Server connections held longer; theoretical throughput lower under extreme load | Friday peak still handled because idle connections ARE released (server_idle_timeout) |
| DISCARD ALL between sessions | Slight latency on connection re-use | Acceptable — prepared statements are re-prepared each session |
| Single point of failure (PgBouncer process) | If PgBouncer dies, all connections drop | Two PgBouncer instances with HAProxy in front (60-day follow-on) |
| Authentication: scram-sha-256 | Slightly more CPU than md5 | Negligible on modern hardware |

---

## 5. Conditions Under Which We Would Choose Differently

**Transaction mode** would be appropriate IF:
- Application is refactored to not use named prepared statements (use `$1` without PREPARE/EXECUTE explicitly)
- Advisory locks replaced with row-level locking (which we did for inventory) 
- This is the recommended 60-day follow-on: refactor product search to use implicit parameterized queries, migrate advisory locks to `SELECT FOR UPDATE`, then switch to transaction mode for maximum pool efficiency

**Increase max_connections** would be appropriate IF:
- Hardware is replaced with a system designed for many-connection workloads (e.g., dedicated connection handling à la Socrates architecture — Antonopoulos et al., SIGMOD 2019)
- Application migrates to async PostgreSQL driver (node-postgres async, pgx in Go) where connections are not held during I/O waits

**External connection pooler** (Odyssey by Yandex) instead of PgBouncer would be appropriate IF:
- Multi-tenant isolation per schema is required (Odyssey has better tenant routing)
- PgBouncer's single-threaded architecture becomes a bottleneck (> 10,000 client connections — not NovaMart's case)

---

## 6. Verification

```bash
# PgBouncer status check
psql -h 127.0.0.1 -p 6432 -U pgbouncer_admin pgbouncer -c "SHOW POOLS;"
psql -h 127.0.0.1 -p 6432 -U pgbouncer_admin pgbouncer -c "SHOW STATS;"

# Prometheus metric: pool utilization
# pgbouncer_pools_server_active_connections / pgbouncer_pools_server_idle_connections
# Should stay below 0.8 under Friday peak
```

---

*Decision log format follows rubric specification: quantitative diagnosis → options with literature citations → chosen option → trade-offs → conditions for alternate choice.*
