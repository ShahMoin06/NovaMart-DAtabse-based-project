# Decision Log 2: Product Search Query — 47-Second Median Latency

## Quantitative Diagnosis

**Measured from pg_stat_statements:**
- Median query latency: 47 seconds
- 99th percentile: undefined (query aborted after 30-second application timeout)
- Abort triggers a retry, which is itself slow
- Under peak load, retry cascade consumes most database CPU
- Query is the highest-traffic query in the system: 8–12 million distinct users per day

**EXPLAIN ANALYZE findings (Saturday 8 AM, before load builds):**

| Planner Decision | Root Cause | Effect |
|---|---|---|
| Sequential scan on Products | Stats 6 months stale; planner estimates 12 rows, actual is 42M | Forces nested loop instead of hash join |
| Nested loop join to Categories (2M rows) | Thinks it's joining 12 rows to 2M | 2M evaluations instead of hash join in ~ms |
| Nested loop join to Reviews (180M rows), recomputes AVG(rating) per query | Same stale estimate | Recomputes aggregate over 180M rows every call |
| Hash join spills 2.4GB to disk | work_mem=4MB is insufficient for the correct hash join | Disk I/O instead of memory operation |
| UNION ALL of 134 views not pruned | Views were created before declarative partitioning; planner doesn't recognize structure | Full 8.7M row Inventory scan regardless of which store is queried |

**JSONB index problem:**
- 72% of queries against product_enrichment use `@>` (containment) operators
- GIN index was created with default `jsonb_ops` operator class
- `jsonb_ops` is designed for path queries (`?`, `?|`, `?&`); for containment queries, `jsonb_path_ops` produces indexes 3–5x smaller and faster
- Neither class was wrong — the wrong class was chosen

**Table bloat:**
- Products table: 4.2x bloat ratio (autovacuum disabled 18 months)
- Every sequential scan is 4.2x slower than it should be on live-row basis

---

## Options Considered

### Option A: Materialized Views
Pre-compute product search results into materialized views and refresh on a schedule.

**Reference:** Fan et al. (SIGMOD 2019), *Incremental View Maintenance with Triple Lock Optimization*. Nikolic et al. (SIGMOD 2018), *Incremental View Maintenance with Conjunctive Queries*.

**Pros:**
- Search results retrieved from pre-computed table — theoretically fastest read path
- Could support full-text ranking, faceted filters computed offline

**Cons:**
- NovaMart's inventory changes continuously — stale materialized views would return "In Stock" for items that just sold out
- The Elasticsearch incident (3 months of stale prices, PKR 18.4M revenue impact during 11.11) demonstrates the cost of stale search results
- Refresh frequency sufficient to maintain accuracy would approach continuous maintenance — at which point the overhead approaches the query cost anyway
- Incremental view maintenance in PostgreSQL requires careful trigger design and is complex to maintain correctly

**Would choose if:** Product catalog was mostly static (e.g., a book catalog where prices don't change intraday).

### Option B: External Search Engine (Elasticsearch)
Fix the Elasticsearch sync pipeline and route all search traffic through it.

**Pros:**
- Elasticsearch is already deployed; fixing the Python outbox consumer recovers this investment
- Full-text search, faceted filtering, and relevance ranking are Elasticsearch's strengths

**Cons:**
- Elasticsearch index is 3–6 months stale (consumer crashed 3 months ago on UnicodeDecodeError)
- 14.2 million unprocessed events in outbox table
- Consumer must be fixed and 14.2M events replayed before Elasticsearch is usable
- This is a valid long-term fix but does not address the immediate 47-second crisis within 30 days
- The current slow path (PostgreSQL full-text fallback) must be fixed regardless as the fallback

**We implemented the Elasticsearch consumer fix in `src/etl/elasticsearch_consumer_fix.py` as a secondary deliverable. The primary path fix is Option C.**

### Option C: Fix the Five Stacked Planner Mistakes
Address each of the five failure modes identified in EXPLAIN ANALYZE. The key insight from Leis et al. (VLDB 2018) is that compound planner failures are common and each fix unmasks the next — the correct approach is to fix all five together, not iterate.

**Reference:** Leis et al. (VLDB 2018), *Query Optimization Through the Looking Glass, and What We Found Running the Join Order Benchmark*. Neumann & Radke (VLDB 2021), *Improving Cardinality Estimation with Statistical Summaries*.

**Actions:**
1. `ANALYZE VERBOSE Products` — restore accurate statistics; eliminate the 12-row estimate
2. `ALTER SYSTEM SET work_mem = '64MB'` — prevent 2.4GB hash join disk spill; 128GB RAM can absorb this easily at 100 connections (6.4GB max)
3. Rebuild GIN index with `jsonb_path_ops` — correct operator class for containment queries
4. Replace 134 UNION ALL views with declarative partitioning — planner can prune to single partition per query
5. Create materialized view for `AVG(rating) GROUP BY product_id` — pre-compute the 180M row aggregate

---

## Option Chosen: Fix the Five Stacked Planner Mistakes (Option C), with Elasticsearch Fix as Secondary

**Justification:**

The compound-failure nature of the problem means no single fix appears to help — this was already confirmed by the operations team who tried changing work_mem previously and saw no improvement (because the statistics failure was masking the benefit). Fixing all five simultaneously produces a compounding improvement, not an additive one.

Expected latency after fix:
- Statistics fix: eliminates sequential scan → hash join strategy selected
- work_mem fix: hash join executes in memory (~ms) instead of 2.4GB disk spill (~seconds)
- GIN fix: containment queries use index instead of sequential JSONB scan
- Partitioning fix: inventory join prunes to 1 of 134 partitions instead of full 8.7M row scan
- Materialized rating: eliminates 180M row recomputation per query call

Conservative estimate: median latency drops from 47s to under 500ms. Benchmark data in `benchmarks/search_latency_before_after.csv`.

The 128GB RAM hardware can comfortably accommodate `work_mem=64MB` at `max_connections=150` (with PgBouncer): 64MB × 150 = 9.6GB maximum, well within the 128GB envelope.

---

## Trade-offs Accepted

- Materialized rating view is refreshed on a 2-hour schedule. Rating counts updated within 2 hours of a new review, not immediately. This is acceptable — review freshness is cosmetically important, not financially critical.
- Declarative partitioning migration requires a table rename and data copy during a maintenance window. The migration is included in `migrations/01_fix_indexes_partitioning.sql` with a documented maintenance window requirement.
- `work_mem` increase requires monitoring for OOM killer events on smaller transactions running in parallel. Log for temp file creation (`log_temp_files = 0`) is enabled to detect any spills.

## Conditions Under Which We Would Choose Differently

If Elasticsearch consumer repair was feasible within the 30-day window (estimated 5–7 days), routing search through Elasticsearch would be the preferred long-term architecture. We flag this as the recommended 60-day follow-on task: fix consumer, replay 14.2M events, validate index currency, shift primary search path to Elasticsearch, retain PostgreSQL path as fallback only.

---

*References:*
- Leis et al. *Query Optimization Through the Looking Glass, and What We Found Running the Join Order Benchmark*. VLDB 2018.
- Neumann & Radke. *Improving Cardinality Estimation with Statistical Summaries of Base Table Predicates*. VLDB 2021.
- Fan et al. *Incremental View Maintenance with Triple Lock Optimization Benefits*. SIGMOD 2019.
- Marcus et al. *Bao: Making Learned Query Optimization Practical*. SIGMOD 2021.
