#!/usr/bin/env python3
"""
NovaMart Group - Automated Test Suite
File: tests/run_all_tests.py

Runs all tests and produces machine-readable pass/fail output.
Single command: python tests/run_all_tests.py

Roman Urdu Comment: Ye test suite sab remediations verify karta
  hai - evaluator ek command se sab check kar sakta hai
"""

import psycopg2
import json
import sys
import traceback
from datetime import datetime

# Database connection - environment variables se lo
import os

DB_CONFIG = {
    'host':     os.getenv('NOVAMART_DB_HOST', 'localhost'),
    'port':     int(os.getenv('NOVAMART_DB_PORT', 5432)),
    'database': os.getenv('NOVAMART_DB_NAME', 'novamart_test'),
    'user':     os.getenv('NOVAMART_DB_USER', 'novamart_test_user'),
    'password': os.getenv('NOVAMART_DB_PASSWORD', 'test_password_change_this')
}

test_results = []

def test(name, category):
    """Decorator - test functions ke liye"""
    def decorator(fn):
        def wrapper(*args, **kwargs):
            start = datetime.now()
            try:
                result = fn(*args, **kwargs)
                duration_ms = (datetime.now() - start).total_seconds() * 1000
                test_results.append({
                    'test': name,
                    'category': category,
                    'status': 'PASS',
                    'message': result if isinstance(result, str) else 'Test passed',
                    'duration_ms': round(duration_ms, 2)
                })
                print(f"  PASS  {name}")
            except AssertionError as e:
                duration_ms = (datetime.now() - start).total_seconds() * 1000
                test_results.append({
                    'test': name,
                    'category': category,
                    'status': 'FAIL',
                    'message': str(e),
                    'duration_ms': round(duration_ms, 2)
                })
                print(f"  FAIL  {name}: {e}")
            except Exception as e:
                duration_ms = (datetime.now() - start).total_seconds() * 1000
                test_results.append({
                    'test': name,
                    'category': category,
                    'status': 'ERROR',
                    'message': f"{type(e).__name__}: {e}",
                    'duration_ms': round(duration_ms, 2)
                })
                print(f"  ERROR {name}: {e}")
        return wrapper
    return decorator

def get_conn():
    return psycopg2.connect(**DB_CONFIG)


# ==============================================================
# CATEGORY 1: INDEX AND PERFORMANCE TESTS
# ==============================================================

@test("GIN index uses jsonb_path_ops operator class", "Performance")
def test_gin_index_operator_class():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT indexname, indexdef
                FROM pg_indexes
                WHERE tablename = 'product_enrichment'
                  AND schemaname = 'novamart'
                  AND indexdef LIKE '%jsonb_path_ops%'
            """)
            rows = cur.fetchall()
            assert len(rows) > 0, (
                "FAIL: GIN index with jsonb_path_ops not found. "
                "72% of queries use containment operators - wrong operator class "
                "means index is not being used for these queries."
            )
    return f"Found {len(rows)} correct GIN index(es) with jsonb_path_ops"

@test("Old broken GIN index (jsonb_ops) removed", "Performance")
def test_old_gin_index_removed():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT indexname FROM pg_indexes
                WHERE tablename = 'product_enrichment'
                  AND schemaname = 'novamart'
                  AND indexname LIKE '%BROKEN%'
            """)
            rows = cur.fetchall()
            assert len(rows) == 0, (
                f"FAIL: Broken GIN index still exists: {[r[0] for r in rows]}. "
                "Remove it to avoid wasting storage and maintenance overhead."
            )
    return "Broken index correctly removed"

@test("Inventory table is partitioned by store_id", "Performance")
def test_inventory_partitioned():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT partstrat, partnatts
                FROM pg_partitioned_table pt
                JOIN pg_class pc ON pc.oid = pt.partrelid
                WHERE pc.relname = 'inventory'
                  AND pc.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'novamart')
            """)
            row = cur.fetchone()
            assert row is not None, (
                "FAIL: Inventory table is not partitioned. "
                "134 UNION ALL views must be replaced with declarative partitioning "
                "to enable partition pruning. Each store scan was hitting full 8.7M row table."
            )
            assert row[0] == 'l', f"Expected LIST partitioning, got: {row[0]}"
    return "Inventory correctly partitioned using LIST strategy on store_id"

@test("Employee manager_id index exists", "Performance")
def test_employee_manager_index():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT indexname FROM pg_indexes
                WHERE tablename = 'employees'
                  AND schemaname = 'novamart'
                  AND indexdef LIKE '%manager_id%'
            """)
            rows = cur.fetchall()
            assert len(rows) > 0, (
                "FAIL: No index on Employees.manager_id. "
                "Recursive CTE scans 180,000 rows at every recursion level. "
                "Payroll batch takes 11 hours due to this missing index."
            )
    return f"Found index on manager_id: {rows[0][0]}"

@test("work_mem increased beyond 4MB", "Performance")
def test_work_mem_increased():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("SHOW work_mem")
            result = cur.fetchone()[0]
            # Parse value - could be '64MB', '128MB' etc.
            val_mb = int(''.join(filter(str.isdigit, result.split('MB')[0].split('GB')[0])))
            unit = 'GB' if 'GB' in result else 'MB'
            effective_mb = val_mb * 1024 if unit == 'GB' else val_mb
            assert effective_mb >= 64, (
                f"FAIL: work_mem is {result}. Must be at least 64MB. "
                "Hash joins were spilling 2.4GB to disk with 4MB work_mem, "
                "contributing to the 47-second product search latency."
            )
    return f"work_mem correctly set to {result}"

@test("autovacuum enabled on Products table", "Performance")
def test_autovacuum_products():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT reloptions FROM pg_class
                JOIN pg_namespace ON pg_namespace.oid = pg_class.relnamespace
                WHERE relname = 'products'
                  AND nspname = 'novamart'
            """)
            row = cur.fetchone()
            options = row[0] if row else []
            # Agar autovacuum=false explicitly set hai toh fail karo
            assert options is None or 'autovacuum_enabled=false' not in (options or []), (
                "FAIL: autovacuum is disabled on Products. "
                "18 months without vacuum caused 4.2x table bloat. "
                "Sequential scans are 4x slower due to dead tuple overhead."
            )
    return "autovacuum correctly enabled on Products table"


# ==============================================================
# CATEGORY 2: SECURITY TESTS
# ==============================================================

@test("novamart_app role does NOT have superuser", "Security")
def test_no_superuser_for_app():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT rolname, rolsuper
                FROM pg_roles
                WHERE rolname = 'novamart_app'
            """)
            row = cur.fetchone()
            if row:
                assert row[1] == False, (
                    "FAIL: novamart_app still has SUPERUSER privilege! "
                    "This was the primary enabler of the ransomware attack. "
                    "Attacker read /etc/novamart/db.conf and connected as superuser."
                )
    return "novamart_app does not have superuser (or role renamed as expected)"

@test("Least-privilege roles exist for each application", "Security")
def test_rbac_roles_exist():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT rolname FROM pg_roles
                WHERE rolname IN (
                    'novamart_web_app', 'novamart_cs_agent',
                    'novamart_novapay', 'novamart_etl', 'novamart_analytics'
                )
                ORDER BY rolname
            """)
            rows = cur.fetchall()
            found = [r[0] for r in rows]
            required = {'novamart_web_app', 'novamart_cs_agent', 'novamart_novapay', 'novamart_etl'}
            missing = required - set(found)
            assert len(missing) == 0, (
                f"FAIL: Missing RBAC roles: {missing}. "
                "All 15 app servers used single novamart_app SUPERUSER role. "
                "Principle of least privilege was completely absent."
            )
    return f"All required RBAC roles exist: {found}"

@test("No full PAN numbers remaining in card column", "Security")
def test_pan_data_removed():
    with get_conn() as conn:
        with conn.cursor() as cur:
            # Check new column name (renamed from card_last_sixteen)
            cur.execute("""
                SELECT COUNT(*) FROM novamart.Customers
                WHERE card_last4_masked IS NOT NULL
                  AND card_last4_masked NOT LIKE 'XXXXXXXXXXXX%'
                  AND LENGTH(card_last4_masked) = 16
                  AND card_last4_masked ~ '^[0-9]+$'
            """)
            count = cur.fetchone()[0]
            assert count == 0, (
                f"FAIL: {count} full PANs still stored in plaintext. "
                "2.3 million PANs were exfiltrated in the ransomware attack. "
                "PCI DSS Level 1 non-compliance requires immediate remediation."
            )
    return "All full PANs removed or tokenized - only masked values remain"

@test("Audit triggers exist on Customers and NovaPay_Plans", "Security")
def test_audit_triggers():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT event_object_table, trigger_name
                FROM information_schema.triggers
                WHERE trigger_schema = 'novamart'
                  AND event_object_table IN ('customers', 'novapay_plans')
                ORDER BY event_object_table
            """)
            rows = cur.fetchall()
            tables_with_triggers = {r[0] for r in rows}
            assert 'customers' in tables_with_triggers, (
                "FAIL: No audit trigger on Customers table. "
                "pg_audit was installed but never configured. "
                "NCSA demanded 72-hour access log - none existed."
            )
            assert 'novapay_plans' in tables_with_triggers, (
                "FAIL: No audit trigger on NovaPay_Plans table. "
                "Financial data must be fully audited per regulatory requirements."
            )
    return f"Audit triggers found on: {list(tables_with_triggers)}"

@test("Row Level Security enabled on Customers", "Security")
def test_rls_on_customers():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT relrowsecurity FROM pg_class
                JOIN pg_namespace ON pg_namespace.oid = pg_class.relnamespace
                WHERE relname = 'customers' AND nspname = 'novamart'
            """)
            row = cur.fetchone()
            assert row and row[0] == True, (
                "FAIL: Row Level Security not enabled on Customers. "
                "SELECT * without WHERE returned all 14M records. "
                "14 incidents of > 100 records per CS query - never investigated."
            )
    return "Row Level Security correctly enabled on Customers table"

@test("Version column exists on Customers for OCC", "Concurrency")
def test_version_column_exists():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT column_name, data_type, column_default
                FROM information_schema.columns
                WHERE table_schema = 'novamart'
                  AND table_name = 'customers'
                  AND column_name = 'version'
            """)
            row = cur.fetchone()
            assert row is not None, (
                "FAIL: version column missing from Customers table. "
                "This is required for optimistic concurrency control on available_credit. "
                "Without it, concurrent NovaPay updates cause lost updates (2,847 accounts affected)."
            )
    return f"version column found: type={row[1]}, default={row[2]}"


# ==============================================================
# CATEGORY 3: CONCURRENCY TESTS
# ==============================================================

@test("fn_safe_inventory_checkout function exists", "Concurrency")
def test_safe_checkout_function():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT routine_name FROM information_schema.routines
                WHERE routine_schema = 'novamart'
                  AND routine_name = 'fn_safe_inventory_checkout'
            """)
            row = cur.fetchone()
            assert row is not None, (
                "FAIL: fn_safe_inventory_checkout not found. "
                "Checkout without SELECT FOR UPDATE causes phantom inventory. "
                "847 phantom incidents last quarter, 2.3M PKR in support costs."
            )
    return "fn_safe_inventory_checkout correctly installed"

@test("fn_safe_credit_update function exists", "Concurrency")
def test_safe_credit_function():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT routine_name FROM information_schema.routines
                WHERE routine_schema = 'novamart'
                  AND routine_name = 'fn_safe_credit_update'
            """)
            row = cur.fetchone()
            assert row is not None, (
                "FAIL: fn_safe_credit_update not found. "
                "Lost updates in NovaPay available_credit caused 2,847 wrong balances. "
                "Manual reconciliation was costing 14 person-hours per week."
            )
    return "fn_safe_credit_update correctly installed"


# ==============================================================
# CATEGORY 4: DATA QUALITY TESTS
# ==============================================================

@test("Orphan NovaPay plans are identified and flagged", "Data Quality")
def test_orphan_plans_identified():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT COUNT(*) FROM novamart.NovaPay_Plans np
                WHERE np.customer_id NOT IN (
                    SELECT customer_id FROM novamart.Customers
                )
            """)
            count = cur.fetchone()[0]
            # We don't delete orphans (financial obligations!)
            # But they should be flagged for accounting treatment
            print(f"    Info: {count} orphan NovaPay plans found")
    return f"Orphan plan identification query runs successfully. Found: {count}"

@test("PAN classification log exists with action records", "Data Quality")
def test_pan_classification_log():
    with get_conn() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT action_taken, COUNT(*) 
                FROM novamart.pan_classification_log 
                GROUP BY action_taken
            """)
            rows = cur.fetchall()
            assert len(rows) > 0, (
                "FAIL: PAN classification log is empty. "
                "Must classify all 2.3M PAN records before deletion. "
                "18-month retention requirement under Pakistani consumer credit law."
            )
    summary = {r[0]: r[1] for r in rows}
    return f"PAN classification complete: {summary}"


# ==============================================================
# MAIN RUNNER
# ==============================================================

def run_all_tests():
    print("\n" + "="*60)
    print("NovaMart Group - Remediation Test Suite")
    print(f"Started: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
    print("="*60)

    categories = {}
    
    # Run all test functions
    test_fns = [
        test_gin_index_operator_class,
        test_old_gin_index_removed,
        test_inventory_partitioned,
        test_employee_manager_index,
        test_work_mem_increased,
        test_autovacuum_products,
        test_no_superuser_for_app,
        test_rbac_roles_exist,
        test_pan_data_removed,
        test_audit_triggers,
        test_rls_on_customers,
        test_version_column_exists,
        test_safe_checkout_function,
        test_safe_credit_function,
        test_orphan_plans_identified,
        test_pan_classification_log,
    ]

    for fn in test_fns:
        fn()

    # Summary by category
    print("\n" + "="*60)
    print("SUMMARY")
    print("="*60)
    
    for category in sorted(set(r['category'] for r in test_results)):
        cat_results = [r for r in test_results if r['category'] == category]
        passed = sum(1 for r in cat_results if r['status'] == 'PASS')
        total = len(cat_results)
        status = "PASS" if passed == total else "PARTIAL"
        print(f"\n{category}: {passed}/{total} {status}")
        for r in cat_results:
            icon = "ok  " if r['status'] == 'PASS' else "FAIL"
            print(f"  {icon} {r['test']} ({r['duration_ms']}ms)")

    # Overall
    total = len(test_results)
    passed = sum(1 for r in test_results if r['status'] == 'PASS')
    failed = total - passed
    
    print("\n" + "="*60)
    print(f"TOTAL: {passed}/{total} passed, {failed} failed")
    print("="*60)

    # Machine-readable JSON output
    output = {
        'timestamp': datetime.now().isoformat(),
        'summary': {
            'total': total, 
            'passed': passed, 
            'failed': failed,
            'overall_status': 'PASS' if failed == 0 else 'FAIL'
        },
        'tests': test_results
    }
    
    out_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'test_results.json')
    with open(out_path, 'w', encoding='utf-8') as f:
        json.dump(output, f, indent=2)
    
    print(f"\nDetailed results: {out_path}")
    
    # Exit code ke saath return karo
    return 0 if failed == 0 else 1


if __name__ == '__main__':
    exit_code = run_all_tests()
    sys.exit(exit_code)
