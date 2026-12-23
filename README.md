# NovaMart: PostgreSQL emergency remediation

CS-330L Advanced Database Management Systems Lab, Spring 2026.

NovaMart is a fictional retailer whose PostgreSQL 16 estate failed in several ways at once: deadlock storms and phantom inventory at checkout, a 47-second product search, lost updates on customer credit, a ransomware breach with 2.3M card numbers stored in plaintext, connection-pool exhaustion and a data warehouse reporting wrong revenue. This repository rebuilds that broken database, fixes it in six migrations, and **proves the fixes on a real server with one command**.

```bash
docker compose up -d          # throwaway PostgreSQL 16
pip install -r requirements.txt
python scripts/lab.py         # broken state -> measure -> migrate -> measure -> report
pytest -q tests/              # 21 behavioural tests against the remediated database
```

![Median query time before and after](reports/lab_chart.svg)

## Measured results

From [`reports/lab_report.md`](reports/lab_report.md): PostgreSQL 16, about 385k rows, median of 5 runs. Both phases are vacuumed and analyzed first, so each gain comes from the structural fix alone, not from fresher statistics.

| Query | Fix | Before | After |
|---|---|---:|---:|
| Stock check for one product in one store | `UNION ALL` views replaced by `LIST` partitions | 84.1 ms | 0.03 ms |
| Last 10 orders with items for a customer | Covering indexes on `Orders` and `OrderItems` | 40.9 ms | 0.104 ms |
| Everyone under one manager (recursive CTE) | Index on `Employees.manager_id` | 27.4 ms | 0.343 ms |
| Product attribute search (`@>`) | GIN rebuilt with `jsonb_path_ops` | 0.829 ms | 0.225 ms |

Remediation checks: **3/16 pass on the broken state, 16/16 after the migrations.** CI repeats the whole lab and the behavioural tests on every push.

## What the behavioural tests prove

The checks in `tests/run_all_tests.py` confirm that objects exist: an index, a role, a trigger. `tests/test_behaviour.py` goes further and exercises each fix:

- **Concurrency.** The original read-modify-write checkout really does lose a sale under two buyers. `fn_safe_inventory_checkout` blocks the second buyer on the row lock, and with 12 parallel buyers for 5 units, exactly 5 succeed and stock ends at 0. A stale `version` is rejected by the optimistic credit update, and credit can't go negative.
- **Security.** The web-app role cannot run any step of the ransomware chain (`DROP`, `TRUNCATE`, bulk `DELETE`, `CREATE`, reading card or credit columns). Row-level security hides inactive customers, customer service can't see credit data, and analytics can't read customers at all. The NovaPay role can still update credit through RLS, and the audit log records the real login role and only the fields that changed.
- **Plans.** A store filter prunes to one partition, and containment search uses the `jsonb_path_ops` index.
- **Safety.** No full card numbers remain, orphan NovaPay plans are kept for accounting, and no host-sized setting is written by a migration.

## Bugs found by running it

Running the scripts against a real server for the first time turned up problems that existence checks could not see. All of them are fixed in this version:

| Where | Problem | Effect |
|---|---|---|
| 03 security | No `GRANT USAGE ON SCHEMA novamart` | Every table grant to every app role was unusable |
| 03 security | Audit trigger used `jsonb - jsonb` | No such operator: **every UPDATE on Customers failed** |
| 03 security | Audit column named `session_user` | Reserved word, so the audit table was never created |
| 03 security | RLS enabled with no policy for NovaPay | Credit updates silently matched zero rows |
| 03 security | Audit trigger recorded `current_user` | Inside `SECURITY DEFINER` that is the owner, not the caller |
| 02 concurrency | Functions relied on the caller's `search_path` | "relation inventory does not exist" from a normal connection |
| 01 indexes | `CREATE INDEX CONCURRENTLY` on a partitioned table | Not supported, so the migration stopped |
| 01 indexes | Materialized view over a `Reviews` table | The table was missing from the setup scripts |
| 04 autovacuum | Ambiguous `relname` in the bloat view | The view and the before/after bloat snapshots were never created |
| 01, 03, 04 | `ALTER SYSTEM` for 32GB `shared_buffers`, `ssl = on`, WAL archiving to `/mnt` | A smaller server, or one without certificates, would not start again after a restart |
| tests | `pg_class.rowsecurity` (should be `relrowsecurity`), Unicode output | The RLS check errored, and the runner crashed on Windows consoles |

The host-sized settings now live in [`config/postgresql.production.conf`](config/postgresql.production.conf), applied by the DBA with a restart on the 128 GB production server. The migrations keep only settings that are safe anywhere (for example `work_mem`, planner costs, timeouts and logging).

## Problem areas and decisions

| # | Problem | Decision | Where |
|---|---|---|---|
| 1 | Deadlocks, phantom inventory, NovaPay lost updates | Pessimistic row locks with a global lock order for stock; optimistic versioning for credit | `migrations/02`, `src/middleware/`, `decision_logs/DL1` |
| 2 | 47 s product search | Fresh statistics, `work_mem`, `jsonb_path_ops` GIN, declarative partitioning | `migrations/01`, `DL2` |
| 3 | Ransomware and PCI exposure | Least-privilege roles, RLS, PAN classification and masking, audit trail, TLS | `migrations/03`, `security/`, `config/`, `DL3` |
| 4 | Connection-pool exhaustion | PgBouncer in **session** mode (prepared statements), server timeouts | `migrations/05`, `monitoring/pgbouncer.ini`, `DL4` |
| 5 | Warehouse revenue overstated 8.4% | Refunds included, SCD2 customers, payment-date tax, hourly snapshots | `migrations/06` (T-SQL), `src/etl/`, `DL5` |
| 6 | 4.2x table bloat | Autovacuum re-enabled with per-table thresholds | `migrations/04` |
| 7 | Cross-node resharding | Out of scope for the 30-day sprint; noted as a known issue | this README |

## Repository layout

```
setup/          01-03 recreate the broken state; 04 adds scale data for benchmarks
migrations/     01-05 PostgreSQL fixes; 06 is T-SQL for the SQL Server warehouse
config/         production postgresql.conf tuning (applied by the DBA, needs a restart)
scripts/lab.py  one-command lab: build, measure, migrate, measure, report
tests/          run_all_tests.py (grader checks) + test_behaviour.py (pytest)
reports/        measured lab report and chart
benchmarks/     modeled incident-scale latencies + analysis script (see benchmarks/README.md)
src/            Node.js middleware patches, warehouse ETL procedures
integration/    Friday-peak load simulation, ransomware replay
monitoring/     Prometheus, Grafana, Alertmanager, exporters, PgBouncer
security/       PAN report, pgaudit config, LUKS procedure, SQL-injection fixes
decision_logs/  one formal log per problem area
```

## Running pieces by hand

```bash
export PGHOST=localhost PGUSER=postgres PGPASSWORD=novamart_lab
createdb novamart
for f in setup/0[1-3]*.sql migrations/0[1-5]*.sql; do psql -v ON_ERROR_STOP=1 -d novamart -f "$f"; done
NOVAMART_DB_NAME=novamart NOVAMART_DB_USER=postgres NOVAMART_DB_PASSWORD=novamart_lab python tests/run_all_tests.py
```

- **Warehouse:** `migrations/06_fix_warehouse_etl.sql` and `src/etl/` are T-SQL. Run them with `sqlcmd` against SQL Server 2022, not `psql`.
- **Monitoring:** copy `.env.example` to `.env`, set `GRAFANA_ADMIN_PASSWORD`, then run `cd monitoring && docker compose up -d`.
- **Integration scripts:** `friday_peak_simulation.py` reads the `NOVAMART_DB_*` variables; `adversarial_ransomware_scenario.py` takes `--host --port --dbname --user --password`.

## Scope and honesty notes

- The lab data is synthetic and far smaller than production. The speed-ups show what each structural fix does to the query plan, not production latencies.
- The CSVs in `benchmarks/` are modeled from the case study, not measured; `benchmarks/README.md` explains the difference.
- Verified by the lab and CI: `setup/`, `migrations/01-05` and both test suites. Not executed here: the T-SQL warehouse migration, the monitoring stack, the LUKS procedure and the Node.js middleware.
