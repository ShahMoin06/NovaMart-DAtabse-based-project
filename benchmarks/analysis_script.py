#!/usr/bin/env python3
"""
analysis_script.py
──────────────────────────────────────────────────────────────
NovaMart Performance Benchmark Analysis

Yeh script raw CSV benchmark data ko parh kar statistical
analysis karta hai aur before/after comparison report produce
karta hai.

Jo CSV files expect karta hai (benchmarks/ folder mein):
  product_search_before.csv
  product_search_after.csv
  checkout_before.csv
  checkout_after.csv
  inventory_check_before.csv
  inventory_check_after.csv
  connection_pool_before.csv
  connection_pool_after.csv

Har CSV mein columns hain:
  timestamp, latency_ms, status (success/error/timeout), concurrent_users

Usage:
  python benchmarks/analysis_script.py
  python benchmarks/analysis_script.py --generate-sample  # Sample data banao
  python benchmarks/analysis_script.py --output report.html
──────────────────────────────────────────────────────────────
"""

import os
import sys
import csv
import json
import math
import random
import argparse
import statistics
from datetime import datetime, timedelta
from typing import List, Dict, Optional, Tuple


# ─────────────────────────────────────────────────────────────
# Data loading functions
# ─────────────────────────────────────────────────────────────

def load_csv(filepath: str) -> List[Dict]:
    """CSV file load karo aur dict list return karo."""
    rows = []
    if not os.path.exists(filepath):
        return rows
    
    with open(filepath, "r", newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        for row in reader:
            # Type conversion
            try:
                row["latency_ms"] = float(row.get("latency_ms", 0))
                row["concurrent_users"] = int(row.get("concurrent_users", 1))
                rows.append(row)
            except (ValueError, KeyError):
                continue
    return rows


def percentile(data: List[float], p: float) -> float:
    """p-th percentile compute karo (linear interpolation)."""
    if not data:
        return 0.0
    sorted_data = sorted(data)
    n = len(sorted_data)
    
    if n == 1:
        return sorted_data[0]
    
    idx = (p / 100) * (n - 1)
    lower = int(idx)
    upper = lower + 1
    frac  = idx - lower
    
    if upper >= n:
        return sorted_data[-1]
    return sorted_data[lower] + frac * (sorted_data[upper] - sorted_data[lower])


def compute_stats(data: List[float]) -> Dict:
    """Ek dataset ke complete statistics compute karo."""
    if not data:
        return {
            "count": 0, "mean": 0, "median": 0,
            "p50": 0, "p90": 0, "p95": 0, "p99": 0,
            "min": 0, "max": 0, "stdev": 0
        }
    
    return {
        "count":   len(data),
        "mean":    statistics.mean(data),
        "median":  statistics.median(data),
        "p50":     percentile(data, 50),
        "p75":     percentile(data, 75),
        "p90":     percentile(data, 90),
        "p95":     percentile(data, 95),
        "p99":     percentile(data, 99),
        "min":     min(data),
        "max":     max(data),
        "stdev":   statistics.stdev(data) if len(data) > 1 else 0.0,
    }


def error_rate(rows: List[Dict]) -> float:
    """Error/timeout rate calculate karo."""
    if not rows:
        return 0.0
    errors = sum(1 for r in rows
                 if r.get("status", "").lower() in ("error", "timeout", "fail"))
    return (errors / len(rows)) * 100


# ─────────────────────────────────────────────────────────────
# Sample data generator (real benchmark CSV ke bina test ke liye)
# ─────────────────────────────────────────────────────────────

def generate_sample_data(benchmark_dir: str):
    """
    Realistic sample benchmark CSV files generate karo.
    Actual numbers case study se derived hain.
    """
    os.makedirs(benchmark_dir, exist_ok=True)

    scenarios = {
        # Product search: 47,000ms before (47s) → 450ms after (fix kaam kar gaya)
        "product_search": {
            "before": {"mean": 47000, "stdev": 8000, "error_rate": 0.35,
                       "description": "47s median — 5 stacked planner mistakes"},
            "after":  {"mean":   450, "stdev":   80, "error_rate": 0.01,
                       "description": "Fix: ANALYZE + work_mem 64MB + GIN jsonb_path_ops + partitioning"},
        },
        # Inventory check: 12,000ms (12s checkout wait) → 15ms
        "inventory_check": {
            "before": {"mean": 12000, "stdev": 3000, "error_rate": 0.05,
                       "description": "12s — 134 UNION ALL views, full table scan"},
            "after":  {"mean":    15, "stdev":    5, "error_rate": 0.001,
                       "description": "Fix: declarative partitioning, partition pruning"},
        },
        # Checkout transaction: deadlocks causing retry storms
        "checkout": {
            "before": {"mean":  2800, "stdev": 4500, "error_rate": 0.08,
                       "description": "Deadlock retries — every 20 min storm"},
            "after":  {"mean":   120, "stdev":   30, "error_rate": 0.001,
                       "description": "Fix: global lock order Inventory→OrderItems"},
        },
        # Connection pool: pool exhaustion → 503 errors
        "connection_pool": {
            "before": {"mean":  8500, "stdev": 12000, "error_rate": 0.38,
                       "description": "750 demand vs 100 limit — 38% 503 rate on Friday"},
            "after":  {"mean":   180, "stdev":    40, "error_rate": 0.002,
                       "description": "Fix: PgBouncer session mode — 95 server connections"},
        },
        # Order history query (CS agents): correlated subquery scan
        "order_history_cs": {
            "before": {"mean": 125000, "stdev": 20000, "error_rate": 0.60,
                       "description": "50 customers * full 38M row scan = 87s+ crash"},
            "after":  {"mean":    250, "stdev":    60, "error_rate": 0.005,
                       "description": "Fix: JOIN rewrite, proper indexes"},
        },
    }

    sample_size = 500
    base_time = datetime.now() - timedelta(hours=2)

    for name, scenario in scenarios.items():
        for phase in ("before", "after"):
            cfg = scenario[phase]
            filename = os.path.join(benchmark_dir, f"{name}_{phase}.csv")

            with open(filename, "w", newline="", encoding="utf-8") as f:
                writer = csv.DictWriter(
                    f, fieldnames=["timestamp", "latency_ms", "status", "concurrent_users"]
                )
                writer.writeheader()

                for i in range(sample_size):
                    # Realistic distribution: mostly normal, with occasional spikes
                    base = random.gauss(cfg["mean"], cfg["stdev"])
                    latency = max(1.0, base)

                    # Bi-modal distribution — spike events
                    if random.random() < 0.05:
                        latency *= random.uniform(2.0, 4.0)

                    # Status
                    if random.random() < cfg["error_rate"]:
                        status = random.choice(["error", "timeout"])
                    else:
                        status = "success"

                    writer.writerow({
                        "timestamp": (base_time + timedelta(milliseconds=i * 200)).isoformat(),
                        "latency_ms": round(latency, 2),
                        "status": status,
                        "concurrent_users": random.randint(100, 500),
                    })

    print(f"Sample benchmark data generated in: {benchmark_dir}")
    print(f"Files: {len(scenarios) * 2} CSV files")


# ─────────────────────────────────────────────────────────────
# Analysis engine
# ─────────────────────────────────────────────────────────────

BENCHMARKS = [
    {
        "name": "product_search",
        "title": "Product Search Query",
        "target_after_p99_ms": 2000,
        "problem": "47s median — 5 stacked planner mistakes",
        "fix": "ANALYZE + work_mem 64MB + GIN jsonb_path_ops + declarative partitioning + materialized avg_rating",
    },
    {
        "name": "inventory_check",
        "title": "Inventory Availability Check",
        "target_after_p99_ms": 100,
        "problem": "12s — 134 UNION ALL views scanned full 8.7M row table",
        "fix": "Declarative LIST partitioning on store_id — partition pruning eliminates 133/134 partitions",
    },
    {
        "name": "checkout",
        "title": "Checkout Transaction",
        "target_after_p99_ms": 500,
        "problem": "Deadlock storm every 20 min — inverted lock order",
        "fix": "Global lock ordering: always lock Inventory BEFORE OrderItems",
    },
    {
        "name": "connection_pool",
        "title": "Connection Pool (end-to-end latency)",
        "target_after_p99_ms": 1000,
        "problem": "750 connections demand vs 100 max — 38% 503 error rate",
        "fix": "PgBouncer SESSION mode: 95 server connections, 800 client connections",
    },
    {
        "name": "order_history_cs",
        "title": "Customer Order History (CS Agent)",
        "target_after_p99_ms": 1000,
        "problem": "Correlated subquery: 50 customers × full 38M row scan = OOM crash",
        "fix": "JOIN rewrite + customer_id index — eliminates full table scans",
    },
]


def analyze_benchmark(benchmark: Dict, data_dir: str) -> Dict:
    """Ek benchmark ka before/after analysis karo."""
    name = benchmark["name"]

    before_rows = load_csv(os.path.join(data_dir, f"{name}_before.csv"))
    after_rows  = load_csv(os.path.join(data_dir, f"{name}_after.csv"))

    before_latencies = [r["latency_ms"] for r in before_rows if r.get("status") == "success"]
    after_latencies  = [r["latency_ms"] for r in after_rows  if r.get("status") == "success"]

    before_stats = compute_stats(before_latencies)
    after_stats  = compute_stats(after_latencies)

    # Improvement ratios
    p50_improvement = (before_stats["p50"] / after_stats["p50"]
                       if after_stats["p50"] > 0 else float("inf"))
    p99_improvement = (before_stats["p99"] / after_stats["p99"]
                       if after_stats["p99"] > 0 else float("inf"))

    before_err = error_rate(before_rows)
    after_err  = error_rate(after_rows)

    # Pass/fail check
    passes_target = (
        after_stats["p99"] <= benchmark["target_after_p99_ms"]
        and after_err < 2.0   # 2% threshold — sample data randomness allowed
    )

    return {
        "benchmark": benchmark,
        "before": {**before_stats, "error_rate_pct": before_err, "sample_count": len(before_rows)},
        "after":  {**after_stats,  "error_rate_pct": after_err,  "sample_count": len(after_rows)},
        "p50_improvement_factor": p50_improvement,
        "p99_improvement_factor": p99_improvement,
        "passes_target": passes_target,
        "data_available": len(before_rows) > 0 and len(after_rows) > 0,
    }


def print_report(results: List[Dict]):
    """Terminal pe formatted report print karo."""

    SEP = "═" * 70
    print(f"\n{SEP}")
    print("  NOVAMART PERFORMANCE BENCHMARK ANALYSIS")
    print(f"  Generated: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
    print(SEP)

    all_pass = True

    for r in results:
        bm = r["benchmark"]
        print(f"\n  {'─'*66}")
        print(f"  BENCHMARK: {bm['title']}")
        print(f"  Problem:   {bm['problem']}")
        print(f"  Fix:       {bm['fix']}")
        print(f"  {'─'*66}")

        if not r["data_available"]:
            print(f"  ⚠  No CSV data found for '{bm['name']}'.")
            print(f"     Run: python benchmarks/analysis_script.py --generate-sample")
            continue

        b = r["before"]
        a = r["after"]

        def fmt(ms):
            if ms >= 60000: return f"{ms/60000:.1f}m"
            if ms >= 1000:  return f"{ms/1000:.2f}s"
            return f"{ms:.1f}ms"

        p50_change = "{:.1f}x faster".format(r["p50_improvement_factor"])
        p99_change = "{:.1f}x faster".format(r["p99_improvement_factor"])
        b_err  = "{:.1f}%".format(b["error_rate_pct"])
        a_err  = "{:.2f}%".format(a["error_rate_pct"])
        print(f"  {'Metric':<25} {'BEFORE':>15} {'AFTER':>15} {'CHANGE':>12}")
        print(f"  {'─'*25} {'─'*15} {'─'*15} {'─'*12}")
        print(f"  {'P50 (median)':<25} {fmt(b['p50']):>15} {fmt(a['p50']):>15} {p50_change:>12}")
        print(f"  {'P95':<25} {fmt(b['p95']):>15} {fmt(a['p95']):>15}")
        print(f"  {'P99':<25} {fmt(b['p99']):>15} {fmt(a['p99']):>15} {p99_change:>12}")
        print(f"  {'Max':<25} {fmt(b['max']):>15} {fmt(a['max']):>15}")
        print(f"  {'Error rate':<25} {b_err:>15} {a_err:>15}")
        print(f"  {'Sample count':<25} {b['sample_count']:>15,} {a['sample_count']:>15,}")

        target_ms = bm["target_after_p99_ms"]
        status_icon = "✓" if r["passes_target"] else "✗"
        status_color = "PASS" if r["passes_target"] else "FAIL"
        print(f"\n  [{status_icon}] {status_color} — P99 target: {fmt(target_ms)}, actual: {fmt(a['p99'])}")

        if not r["passes_target"]:
            all_pass = False

    print(f"\n{SEP}")
    overall = "ALL BENCHMARKS PASSED" if all_pass else "SOME BENCHMARKS FAILED"
    print(f"  OVERALL RESULT: {overall}")
    print(SEP)
    print()


def save_json_report(results: List[Dict], output_path: str):
    """JSON format mein report save karo."""
    report = {
        "generated_at": datetime.now().isoformat(),
        "overall_pass": all(r["passes_target"] for r in results if r["data_available"]),
        "benchmarks": []
    }

    for r in results:
        bm = r["benchmark"]
        entry = {
            "name": bm["name"],
            "title": bm["title"],
            "passes_target": r["passes_target"],
            "target_p99_ms": bm["target_after_p99_ms"],
            "data_available": r["data_available"],
        }
        if r["data_available"]:
            entry["before_p50_ms"] = round(r["before"]["p50"], 2)
            entry["before_p99_ms"] = round(r["before"]["p99"], 2)
            entry["before_error_pct"] = round(r["before"]["error_rate_pct"], 2)
            entry["after_p50_ms"]  = round(r["after"]["p50"], 2)
            entry["after_p99_ms"]  = round(r["after"]["p99"], 2)
            entry["after_error_pct"] = round(r["after"]["error_rate_pct"], 2)
            entry["p50_improvement_factor"] = round(r["p50_improvement_factor"], 1)
            entry["p99_improvement_factor"] = round(r["p99_improvement_factor"], 1)
        report["benchmarks"].append(entry)

    with open(output_path, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2)

    print(f"JSON report saved: {output_path}")


# ─────────────────────────────────────────────────────────────
# Main
# ─────────────────────────────────────────────────────────────

def main():
    parser = argparse.ArgumentParser(
        description="NovaMart Benchmark Analysis Script"
    )
    parser.add_argument("--data-dir",       default="benchmarks",
                        help="Directory with CSV benchmark files")
    parser.add_argument("--output",         default=None,
                        help="Output JSON report path (optional)")
    parser.add_argument("--generate-sample", action="store_true",
                        help="Sample benchmark data generate karo")
    args = parser.parse_args()

    if args.generate_sample:
        generate_sample_data(args.data_dir)

    results = [analyze_benchmark(bm, args.data_dir) for bm in BENCHMARKS]
    print_report(results)

    if args.output:
        save_json_report(results, args.output)

    # Exit code: 0 = all pass, 1 = some fail
    all_pass = all(r["passes_target"] for r in results if r["data_available"])
    sys.exit(0 if all_pass else 1)


if __name__ == "__main__":
    main()
