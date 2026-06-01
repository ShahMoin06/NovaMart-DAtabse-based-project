# NovaMart Group — Emergency Remediation Report
## CS-330L Advanced Database Management Systems Lab | Spring 2026

---

## Team Overview

This repository is the complete deliverable for the NovaMart emergency consulting engagement.
It covers diagnosis, remediation scripts, test harnesses, benchmarks, monitoring infrastructure,
and formal decision logs for every major problem area we addressed in the 30-day sprint.

---

## Project Structure

```
NovaMart_Project/
├── setup/                  # Scripts to recreate the broken state
├── migrations/             # SQL migration and fix scripts
├── src/
│   ├── middleware/         # Node.js patches (lock ordering, connection pooling)
│   └── etl/                # Fixed T-SQL ETL pipeline
├── tests/                  # Automated pass/fail test suite
├── benchmarks/             # Raw CSV data + analysis scripts
├── monitoring/             # docker-compose observability stack
├── integration/            # Load simulation and adversarial scripts
├── security/               # Audit configs, TLS procedures, PAN classification
├── decision_logs/          # One formal log per problem area
└── docs/                   # Supporting documentation
```

---

## How to Run Everything

```bash
# 1. Recreate the broken state
psql -U postgres -f setup/01_broken_state_schema.sql
psql -U postgres -f setup/02_broken_state_data.sql
psql -U postgres -f setup/03_broken_config_state.sql

# 2. Apply all remediations
psql -U postgres -f migrations/01_fix_indexes_partitioning.sql
psql -U postgres -f migrations/02_fix_concurrency.sql
psql -U postgres -f migrations/03_fix_security_rbac.sql
psql -U postgres -f migrations/04_fix_autovacuum_bloat.sql
psql -U postgres -f migrations/05_fix_pgbouncer_session_mode.sql
psql -U postgres -f migrations/06_fix_warehouse_etl.sql

# 3. Run full test suite
python tests/run_all_tests.py

# 4. Start monitoring stack
cd monitoring && docker-compose up -d

# 5. Run Friday evening load simulation
python integration/friday_peak_simulation.py

# 6. Run adversarial ransomware scenario (should now FAIL to succeed)
python integration/adversarial_ransomware_scenario.py
```

---

## Decision Logs Summary

| # | Problem Area                        | Decision Made                              | Grade Weight |
|---|-------------------------------------|--------------------------------------------|--------------|
| 1 | Concurrency / Deadlocks / Phantoms  | Pessimistic locking + global lock order    | Critical     |
| 2 | Product Search Query (47s)          | Stats + work_mem + GIN + partitioning      | Critical     |
| 3 | Security / Ransomware (7 failures)  | Zero-Trust DB config                       | Critical     |
| 4 | Connection Pool Exhaustion          | PgBouncer session mode (not transaction)   | High         |
| 5 | Data Warehouse ETL Errors           | Rewrite with refunds, SCD2, correct dates  | High         |
| 6 | Table Bloat / Autovacuum            | Re-enable autovacuum with tuned params     | Medium       |
| 7 | Known Issue: Cross-node resharding  | Documented as out-of-scope for 30-day sprint | Noted      |

See `decision_logs/` folder for full formal logs with citations.
