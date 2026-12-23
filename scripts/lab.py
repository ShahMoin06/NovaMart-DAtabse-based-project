#!/usr/bin/env python3
"""
NovaMart remediation lab: rebuild the broken database, measure it, apply the
fixes, and measure again. One command, one report.

    python scripts/lab.py                       # uses NOVAMART_DB_* env vars
    python scripts/lab.py --scale 2 --runs 7

Steps
  1. drop and create the lab database
  2. setup/01-03 (broken state) + setup/04 (scale data)
  3. VACUUM ANALYZE, then time the benchmark queries and run tests/run_all_tests.py
  4. migrations/01-05 with ON_ERROR_STOP, so any broken migration fails the run
  5. VACUUM ANALYZE, then time the same queries and run the checks again
  6. write reports/lab_report.md and reports/lab_report.json

Both phases are freshly vacuumed and analyzed, so the timing difference comes
from the structural fixes (indexes, partitioning), not from stale statistics or
an unflushed GIN pending list.

Run it against a throwaway PostgreSQL 16 server (see docker-compose.yml): the
migrations use ALTER SYSTEM, which changes settings for the whole cluster.
migrations/06 is T-SQL for the SQL Server warehouse and is not applied here.
"""

import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import psycopg2

ROOT = Path(__file__).resolve().parents[1]
SETUP = ["setup/01_broken_state_schema.sql", "setup/02_broken_state_data.sql",
         "setup/03_broken_config_state.sql"]
SCALE = "setup/04_scale_data.sql"
MIGRATIONS = ["migrations/01_fix_indexes_partitioning.sql", "migrations/02_fix_concurrency.sql",
              "migrations/03_fix_security_rbac.sql", "migrations/04_fix_autovacuum_bloat.sql",
              "migrations/05_fix_pgbouncer_session_mode.sql"]
# Cluster settings the migrations change with ALTER SYSTEM; reset so each run starts broken.
SYSTEM_SETTINGS = ["work_mem", "checkpoint_completion_target", "random_page_cost", "seq_page_cost",
                   "log_min_duration_statement", "log_checkpoints", "log_lock_waits", "log_temp_files",
                   "deadlock_timeout", "log_autovacuum_min_duration", "statement_timeout", "lock_timeout",
                   "idle_in_transaction_session_timeout"]
ROLES = ["novamart_web_app", "novamart_cs_agent", "novamart_novapay", "novamart_etl",
         "novamart_analytics", "novamart_monitor"]

# The same SQL runs before and after: the fixes change the objects behind the names.
BENCHMARKS = [
    {"key": "inventory_lookup", "title": "Stock check for one product in one store",
     "fix": "UNION ALL views replaced by LIST partitions with a (store_id, product_id) key",
     "sql": "SELECT quantity FROM novamart.inventory WHERE store_id = 2 AND product_id = 7777"},
    {"key": "payroll_hierarchy", "title": "Everyone reporting to one manager (recursive CTE)",
     "fix": "Index on Employees.manager_id",
     "sql": """WITH RECURSIVE team AS (
                   SELECT employee_id FROM novamart.employees WHERE employee_id = 1073
                   UNION ALL
                   SELECT e.employee_id FROM novamart.employees e JOIN team t ON e.manager_id = t.employee_id)
               SELECT count(*) FROM team"""},
    {"key": "order_history", "title": "Last 10 orders with items for one customer",
     "fix": "Indexes on Orders(customer_id, order_date) and OrderItems(order_id)",
     "sql": """SELECT o.order_id, o.order_date, o.status, oi.product_id, oi.qty
               FROM novamart.orders o JOIN novamart.orderitems oi ON oi.order_id = o.order_id
               WHERE o.customer_id = 1234 ORDER BY o.order_date DESC LIMIT 10"""},
    {"key": "attribute_search", "title": "Product attribute search (JSONB containment)",
     "fix": "GIN index rebuilt with jsonb_path_ops",
     "sql": """SELECT count(*) FROM novamart.product_enrichment
               WHERE attributes @> '{"brand": "brand_17", "color": "red"}'"""},
]


def db_config(args, dbname=None) -> dict:
    return {"host": args.host, "port": args.port, "user": args.user,
            "password": args.password, "dbname": dbname or args.db}


def psql_path() -> str:
    path = os.environ.get("PSQL") or shutil.which("psql")
    if not path:
        sys.exit("psql not found. Install the PostgreSQL client or set PSQL=/path/to/psql.")
    return path


def run_sql_file(args, path: str, variables: dict | None = None) -> None:
    cmd = [psql_path(), "-X", "-q", "-v", "ON_ERROR_STOP=1", "-h", args.host, "-p", str(args.port),
           "-U", args.user, "-d", args.db, "-f", str(ROOT / path)]
    for k, v in (variables or {}).items():
        cmd[1:1] = ["-v", f"{k}={v}"]
    env = {**os.environ, "PGPASSWORD": args.password or "", "PGCLIENTMIN_MESSAGES": "warning"}
    res = subprocess.run(cmd, capture_output=True, text=True, env=env)
    if res.returncode != 0:
        raise RuntimeError(f"{path} failed:\n{res.stderr.strip()}")


def recreate_database(args) -> None:
    conn = psycopg2.connect(**db_config(args, "postgres"))
    conn.autocommit = True
    with conn.cursor() as cur:
        cur.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = %s AND pid <> pg_backend_pid()",
                    (args.db,))
        cur.execute(f'DROP DATABASE IF EXISTS "{args.db}"')
        # Roles are cluster-wide; drop leftovers so migration 03 starts from scratch.
        # A role that still holds grants in another database is kept and reused.
        for role in ROLES:
            try:
                cur.execute(f'DROP ROLE IF EXISTS "{role}"')
            except psycopg2.Error:
                pass
        for setting in SYSTEM_SETTINGS:
            cur.execute(f"ALTER SYSTEM RESET {setting}")
        cur.execute("SELECT pg_reload_conf()")
        cur.execute(f'CREATE DATABASE "{args.db}"')
    conn.close()


def build(args, stage: str, scale: int = 0) -> None:
    """stage = 'broken' (setup only) or 'remediated' (setup + migrations)."""
    recreate_database(args)
    for f in SETUP:
        run_sql_file(args, f)
    if scale:
        run_sql_file(args, SCALE, {"scale": scale})
    if stage == "remediated":
        for f in MIGRATIONS:
            run_sql_file(args, f)


def analyze(args) -> None:
    conn = psycopg2.connect(**db_config(args))
    conn.autocommit = True
    with conn.cursor() as cur:
        cur.execute("VACUUM ANALYZE")        # also flushes GIN pending lists
    conn.close()


def measure(args) -> dict:
    """Median execution time (EXPLAIN ANALYZE) over --runs runs, after one warm-up."""
    conn = psycopg2.connect(**db_config(args))
    conn.autocommit = True
    out = {}
    with conn.cursor() as cur:
        for bm in BENCHMARKS:
            times, plan = [], None
            for i in range(args.runs + 1):
                cur.execute("EXPLAIN (ANALYZE, FORMAT JSON) " + bm["sql"])
                result = cur.fetchone()[0][0]
                if i:                                   # skip the warm-up run
                    times.append(result["Execution Time"])
                plan = result["Plan"]
            out[bm["key"]] = {"median_ms": round(statistics.median(times), 3),
                              "scans": sorted(set(_scans(plan)))}
    conn.close()
    return out


def _scans(node: dict):
    if node.get("Node Type") == "Bitmap Index Scan":
        yield f'bitmap index {node["Index Name"]}'
    elif node.get("Node Type", "").endswith("Scan") and "Relation Name" in node:
        label = node["Node Type"].replace(" Scan", "").lower()
        yield f'{label} on {node["Relation Name"]}' + (f' ({node["Index Name"]})' if node.get("Index Name") else "")
    for child in node.get("Plans", []):
        yield from _scans(child)


def run_checks(args) -> dict:
    env = {**os.environ, "NOVAMART_DB_HOST": args.host, "NOVAMART_DB_PORT": str(args.port),
           "NOVAMART_DB_NAME": args.db, "NOVAMART_DB_USER": args.user,
           "NOVAMART_DB_PASSWORD": args.password or "", "PYTHONIOENCODING": "utf-8"}
    subprocess.run([sys.executable, str(ROOT / "tests" / "run_all_tests.py")], env=env,
                   capture_output=True, text=True)
    data = json.loads((ROOT / "tests" / "test_results.json").read_text(encoding="utf-8"))
    return {"passed": data["summary"]["passed"], "total": data["summary"]["total"],
            "tests": [{"test": t["test"], "status": t["status"]} for t in data["tests"]]}


def server_version(args) -> str:
    conn = psycopg2.connect(**db_config(args))
    with conn.cursor() as cur:
        cur.execute("SHOW server_version")
        v = cur.fetchone()[0]
    conn.close()
    return v


def write_report(report: dict) -> None:
    out_dir = ROOT / "reports"
    out_dir.mkdir(exist_ok=True)
    (out_dir / "lab_report.json").write_text(json.dumps(report, indent=2), encoding="utf-8")

    lines = [
        "# NovaMart remediation lab report", "",
        f"Generated {report['generated_at']} on PostgreSQL {report['postgres']}, scale {report['scale']} "
        f"({report['rows']:,} rows). Median of {report['runs']} runs after one warm-up; both phases freshly vacuumed and analyzed, so the gains come from the structural fixes alone.",
        "", "![Median query time before and after](lab_chart.svg)", "", "## Measured query times", "",
        "| Query | Fix | Before (ms) | After (ms) | Speed-up |",
        "|---|---|---:|---:|---:|",
    ]
    for bm in BENCHMARKS:
        b, a = report["before"]["benchmarks"][bm["key"]], report["after"]["benchmarks"][bm["key"]]
        speed = b["median_ms"] / a["median_ms"] if a["median_ms"] else float("inf")
        lines.append(f"| {bm['title']} | {bm['fix']} | {b['median_ms']:.2f} | {a['median_ms']:.2f} | {speed:.1f}x |")
    lines += ["", "## Plans", ""]
    for bm in BENCHMARKS:
        b, a = report["before"]["benchmarks"][bm["key"]], report["after"]["benchmarks"][bm["key"]]
        lines += [f"**{bm['title']}**", "",
                  f"- before: {'; '.join(b['scans']) or 'no table scans'}",
                  f"- after: {'; '.join(a['scans']) or 'no table scans'}", ""]
    lines += ["## Remediation checks (tests/run_all_tests.py)", "",
              f"- broken state: {report['before']['checks']['passed']}/{report['before']['checks']['total']} pass",
              f"- after migrations 01-05: {report['after']['checks']['passed']}/{report['after']['checks']['total']} pass", "",
              "| Check | Broken | Fixed |", "|---|---|---|"]
    after = {t["test"]: t["status"] for t in report["after"]["checks"]["tests"]}
    for t in report["before"]["checks"]["tests"]:
        lines.append(f"| {t['test']} | {t['status']} | {after.get(t['test'], '-')} |")
    (out_dir / "lab_report.md").write_text("\n".join(lines) + "\n", encoding="utf-8")
    write_chart(report, out_dir / "lab_chart.svg")


def write_chart(report: dict, path: Path) -> None:
    """Static SVG: paired horizontal bars, log scale, before (orange) vs after (blue)."""
    import math
    rows = [(bm["title"], report["before"]["benchmarks"][bm["key"]]["median_ms"],
             report["after"]["benchmarks"][bm["key"]]["median_ms"]) for bm in BENCHMARKS]
    lo = 10 ** math.floor(math.log10(min(min(b, a) for _, b, a in rows)))
    hi = 10 ** math.ceil(math.log10(max(max(b, a) for _, b, a in rows)))
    W, left, right, top = 960, 340, 170, 74
    bar, gap, group = 12, 2, 58
    H = top + group * len(rows) + 40
    span = math.log10(hi) - math.log10(lo)
    x = lambda v: left + (math.log10(max(v, lo)) - math.log10(lo)) / span * (W - left - right)
    ink, ink2, grid = "#191919", "#666666", "#e6e6e6"
    colors = {"before": "#f47230", "after": "#257de0"}
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
           f'font-family="system-ui, -apple-system, Segoe UI, sans-serif" role="img" '
           f'aria-label="Median query time before and after the fixes, log scale">',
           f'<rect width="{W}" height="{H}" fill="#ffffff"/>',
           f'<text x="24" y="30" font-size="16" font-weight="600" fill="{ink}">Median query time, before and after the fixes (ms, log scale)</text>']
    lx = 24
    for name, label in (("before", "Broken state"), ("after", "After migrations")):
        out.append(f'<rect x="{lx}" y="44" width="12" height="12" rx="2" fill="{colors[name]}"/>')
        out.append(f'<text x="{lx + 18}" y="54" font-size="13" fill="{ink2}">{label}</text>')
        lx += 150
    decade = lo
    while decade <= hi * 1.0001:
        gx = x(decade)
        out.append(f'<line x1="{gx:.1f}" y1="{top - 6}" x2="{gx:.1f}" y2="{H - 34}" stroke="{grid}" stroke-width="1"/>')
        label = f"{decade:g}"
        out.append(f'<text x="{gx:.1f}" y="{H - 16}" font-size="12" fill="{ink2}" text-anchor="middle">{label}</text>')
        decade *= 10
    for i, (title, before, after) in enumerate(rows):
        y0 = top + i * group
        out.append(f'<text x="{left - 14}" y="{y0 + bar + 5}" font-size="13" fill="{ink}" text-anchor="end">{xml_escape(title)}</text>')
        for j, (name, value) in enumerate((("before", before), ("after", after))):
            y = y0 + j * (bar + gap)
            w = max(x(value) - left, 3)
            # square at the baseline, 4px rounded at the data end
            out.append(f'<path d="M{left},{y} h{w - 4:.1f} a4,4 0 0 1 4,4 v{bar - 8} a4,4 0 0 1 -4,4 h{-(w - 4):.1f} z" '
                       f'fill="{colors[name]}"/>')
            out.append(f'<text x="{left + w + 6:.1f}" y="{y + bar - 2}" font-size="12" fill="{ink2}">{value:.3g} ms</text>')
        speed = before / after if after else 0
        out.append(f'<text x="{W - 20}" y="{y0 + bar + 5}" font-size="13" font-weight="600" fill="{ink}" text-anchor="end">{speed:,.0f}x faster</text>')
    out.append(f'<line x1="{left}" y1="{top - 6}" x2="{left}" y2="{H - 34}" stroke="{ink2}" stroke-width="1"/>')
    out.append("</svg>")
    path.write_text("\n".join(out) + "\n", encoding="utf-8")


def xml_escape(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def row_count(args) -> int:
    conn = psycopg2.connect(**db_config(args))
    with conn.cursor() as cur:
        cur.execute("SELECT sum(n_live_tup)::bigint FROM pg_stat_user_tables WHERE schemaname = 'novamart'")
        n = cur.fetchone()[0] or 0
    conn.close()
    return int(n)


def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--host", default=os.getenv("NOVAMART_DB_HOST", "localhost"))
    p.add_argument("--port", type=int, default=int(os.getenv("NOVAMART_DB_PORT", "5432")))
    p.add_argument("--user", default=os.getenv("NOVAMART_DB_USER", "postgres"))
    p.add_argument("--password", default=os.getenv("NOVAMART_DB_PASSWORD", ""))
    p.add_argument("--db", default=os.getenv("NOVAMART_LAB_DB", "novamart_lab"))
    p.add_argument("--scale", type=int, default=1, help="1 = about 280k rows")
    p.add_argument("--runs", type=int, default=5)
    return p.parse_args(argv)


def main(argv=None) -> int:
    args = parse_args(argv)
    print(f"Building broken state in {args.db} (scale {args.scale}) ...")
    build(args, "broken", args.scale)
    analyze(args)
    before = {"benchmarks": measure(args), "checks": run_checks(args)}
    print(f"  checks: {before['checks']['passed']}/{before['checks']['total']} pass")

    print("Applying migrations 01-05 ...")
    for f in MIGRATIONS:
        run_sql_file(args, f)
        print(f"  ok  {f}")
    analyze(args)
    after = {"benchmarks": measure(args), "checks": run_checks(args)}
    print(f"  checks: {after['checks']['passed']}/{after['checks']['total']} pass")

    report = {"generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
              "postgres": server_version(args), "scale": args.scale, "runs": args.runs,
              "rows": row_count(args), "before": before, "after": after}
    write_report(report)
    for bm in BENCHMARKS:
        b, a = before["benchmarks"][bm["key"]]["median_ms"], after["benchmarks"][bm["key"]]["median_ms"]
        print(f"  {bm['key']:<18} {b:>9.2f} ms -> {a:>8.2f} ms")
    print("Report: reports/lab_report.md")
    return 0 if after["checks"]["passed"] == after["checks"]["total"] else 1


if __name__ == "__main__":
    sys.exit(main())
