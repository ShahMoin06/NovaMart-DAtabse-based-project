# Benchmarks

There are two kinds of numbers in this repository. Keep them apart.

## Modeled: the CSV files in this folder

`*_before.csv` / `*_after.csv` and `benchmark_report.json` model the production incident at
NovaMart scale (47 s product search, 12 s checkout waits). They are **generated**, not
measured: `analysis_script.py --generate-sample` draws latencies from distributions whose
means come from the case study. Use them to discuss the scenario, not as evidence.

```bash
python benchmarks/analysis_script.py              # summarise the modeled CSVs
```

## Measured: `reports/lab_report.md`

`scripts/lab.py` builds the broken database on a real PostgreSQL 16 server, adds about
385k rows, times four queries with `EXPLAIN ANALYZE`, applies the migrations and times
them again. Those numbers are real, from the machine that ran the lab, and CI regenerates
them on every push.
