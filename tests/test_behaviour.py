"""
Behavioural tests: run the fixes against a real PostgreSQL server and check
that they actually hold, instead of only checking that objects exist.

    NOVAMART_DB_HOST=localhost NOVAMART_DB_PASSWORD=... pytest -q tests/

Each session builds two throwaway databases with scripts/lab.py:
  novamart_pytest_broken   setup only, to show the original failure
  novamart_pytest          setup + migrations 01-05
"""

import os
import sys
import threading
from pathlib import Path

import psycopg2
import psycopg2.errors
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import lab  # noqa: E402

ROLE_PASSWORD = "pytest-only-password"


def _args(db):
    return lab.parse_args(["--db", db])


@pytest.fixture(scope="session")
def broken_db():
    args = _args("novamart_pytest_broken")
    lab.build(args, "broken")
    return args


@pytest.fixture(scope="session")
def fixed_db(broken_db):
    args = _args("novamart_pytest")
    lab.build(args, "remediated")
    with connect(args) as conn, conn.cursor() as cur:
        for role in lab.ROLES:
            cur.execute(f"ALTER ROLE {role} PASSWORD %s", (ROLE_PASSWORD,))
    return args


def connect(args, user=None, autocommit=True):
    cfg = lab.db_config(args)
    if user:
        cfg.update(user=user, password=ROLE_PASSWORD)
    conn = psycopg2.connect(**cfg)
    conn.autocommit = autocommit
    return conn


def scalar(conn, sql, params=None):
    with conn.cursor() as cur:
        cur.execute(sql, params)
        return cur.fetchone()[0]


def set_stock(args, product, store, qty):
    with connect(args) as conn, conn.cursor() as cur:
        cur.execute("UPDATE novamart.inventory SET quantity = %s, reserved_qty = 0 "
                    "WHERE product_id = %s AND store_id = %s", (qty, product, store))


# ------------------------------------------------------------------ concurrency
def test_broken_state_loses_concurrent_stock_updates(broken_db):
    """The original read-modify-write checkout: two buyers, one unit lost."""
    a, b = connect(broken_db, autocommit=False), connect(broken_db, autocommit=False)
    try:
        start = scalar(a, "SELECT quantity FROM novamart.inventory_base WHERE product_id = 2 AND store_id = 1")
        seen_by_b = scalar(b, "SELECT quantity FROM novamart.inventory_base WHERE product_id = 2 AND store_id = 1")
        for conn, seen in ((a, start), (b, seen_by_b)):
            with conn.cursor() as cur:
                cur.execute("UPDATE novamart.inventory_base SET quantity = %s WHERE product_id = 2 AND store_id = 1",
                            (seen - 1,))
            conn.commit()
        final = scalar(a, "SELECT quantity FROM novamart.inventory_base WHERE product_id = 2 AND store_id = 1")
        assert final == start - 1          # two units sold, one decrement recorded
    finally:
        a.close(); b.close()


def test_checkout_function_blocks_a_second_buyer(fixed_db):
    set_stock(fixed_db, 2, 1, 10)
    a, b = connect(fixed_db, autocommit=False), connect(fixed_db, autocommit=False)
    try:
        with a.cursor() as cur:
            cur.execute("SELECT * FROM novamart.fn_safe_inventory_checkout(2, 1, 1, 9001)")
            assert cur.fetchone()[0] is True
        with b.cursor() as cur:
            cur.execute("SET lock_timeout = '300ms'")
            with pytest.raises(psycopg2.errors.LockNotAvailable):
                cur.execute("SELECT * FROM novamart.fn_safe_inventory_checkout(2, 1, 1, 9002)")
        b.rollback()
        a.commit()
        with b.cursor() as cur:
            cur.execute("SELECT * FROM novamart.fn_safe_inventory_checkout(2, 1, 1, 9002)")
            ok, _, remaining = cur.fetchone()
        b.commit()
        assert ok and remaining == 8
    finally:
        a.close(); b.close()


def test_parallel_checkouts_never_oversell(fixed_db):
    set_stock(fixed_db, 1, 2, 5)
    results, barrier = [], threading.Barrier(12)

    def buyer(i):
        conn = connect(fixed_db)
        try:
            barrier.wait()
            with conn.cursor() as cur:
                cur.execute("SELECT success FROM novamart.fn_safe_inventory_checkout(1, 2, 1, %s)", (10000 + i,))
                results.append(cur.fetchone()[0])
        finally:
            conn.close()

    threads = [threading.Thread(target=buyer, args=(i,)) for i in range(12)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    with connect(fixed_db) as conn:
        final = scalar(conn, "SELECT quantity FROM novamart.inventory WHERE product_id = 1 AND store_id = 2")
    assert results.count(True) == 5 and final == 0


def test_credit_update_rejects_a_stale_version(fixed_db):
    with connect(fixed_db) as conn, conn.cursor() as cur:
        cur.execute("SELECT version, available_credit FROM novamart.customers WHERE customer_id = 3")
        version, credit = cur.fetchone()
        cur.execute("SELECT success, new_version FROM novamart.fn_safe_credit_update(3, %s, -100, 'PLAN_CREATED')",
                    (version,))
        ok, new_version = cur.fetchone()
        assert ok and new_version == version + 1
        cur.execute("SELECT success FROM novamart.fn_safe_credit_update(3, %s, -100, 'PLAN_CREATED')", (version,))
        assert cur.fetchone()[0] is False                     # second writer saw the old version
        assert scalar(conn, "SELECT available_credit FROM novamart.customers WHERE customer_id = 3") == credit - 100


def test_credit_cannot_go_negative(fixed_db):
    with connect(fixed_db) as conn, conn.cursor() as cur:
        cur.execute("SELECT version, available_credit FROM novamart.customers WHERE customer_id = 4")
        version, credit = cur.fetchone()
        cur.execute("SELECT success FROM novamart.fn_safe_credit_update(4, %s, %s, 'PLAN_CREATED')",
                    (version, -(credit + 1)))
        assert cur.fetchone()[0] is False


# ------------------------------------------------------------------ security
def test_novapay_role_can_update_credit_through_rls(fixed_db):
    """Needs schema USAGE, an RLS policy for the role and a working audit trigger."""
    with connect(fixed_db, "novamart_novapay") as conn, conn.cursor() as cur:
        cur.execute("SELECT version FROM novamart.customers WHERE customer_id = 1")
        version = cur.fetchone()[0]
        cur.execute("SELECT success FROM novamart.fn_safe_credit_update(1, %s, 2500, 'PAYMENT_RECEIVED')", (version,))
        assert cur.fetchone()[0] is True


def test_credit_changes_are_audited_with_the_real_role(fixed_db):
    with connect(fixed_db, "novamart_novapay") as conn, conn.cursor() as cur:
        cur.execute("SELECT version FROM novamart.customers WHERE customer_id = 2")
        cur.execute("SELECT success FROM novamart.fn_safe_credit_update(2, %s, 1000, 'PAYMENT_RECEIVED')",
                    (cur.fetchone()[0],))
    with connect(fixed_db) as conn, conn.cursor() as cur:
        cur.execute("""SELECT operation, app_role, changed_fields FROM novamart.audit_log
                       WHERE table_name = 'customers' AND row_data->>'customer_id' = '2'
                       ORDER BY log_id DESC LIMIT 1""")
        op, role, changed = cur.fetchone()
    assert op == "UPDATE" and role == "novamart_novapay"
    assert {"available_credit", "version"} <= set(changed)
    assert "name" not in changed                              # only the fields that changed


@pytest.mark.parametrize("sql", [
    "DROP TABLE novamart.customers",
    "TRUNCATE novamart.orders",
    "DELETE FROM novamart.customers",
    "SELECT card_last4_masked FROM novamart.customers",
    "SELECT available_credit FROM novamart.customers",
    "CREATE TABLE novamart.ransom_note (msg text)",
])
def test_web_app_cannot_do_the_attack_steps(fixed_db, sql):
    with connect(fixed_db, "novamart_web_app") as conn, conn.cursor() as cur:
        with pytest.raises(psycopg2.errors.InsufficientPrivilege):
            cur.execute(sql)


def test_web_app_reads_only_what_it_needs(fixed_db):
    with connect(fixed_db) as conn:
        with conn.cursor() as cur:
            cur.execute("UPDATE novamart.customers SET is_active = FALSE WHERE customer_id = 5")
        total = scalar(conn, "SELECT count(*) FROM novamart.customers")
    with connect(fixed_db, "novamart_web_app") as conn:
        visible = scalar(conn, "SELECT count(*) FROM novamart.customers")
        assert scalar(conn, "SELECT count(*) FROM novamart.products") > 0
    assert visible == total - 1                              # inactive customer hidden by RLS


def test_cs_agent_cannot_see_credit_and_analytics_cannot_see_customers(fixed_db):
    with connect(fixed_db, "novamart_cs_agent") as conn, conn.cursor() as cur:
        cur.execute("SELECT name, email FROM novamart.customers LIMIT 1")
        with pytest.raises(psycopg2.errors.InsufficientPrivilege):
            cur.execute("SELECT credit_score FROM novamart.customers")
    with connect(fixed_db, "novamart_analytics") as conn, conn.cursor() as cur:
        with pytest.raises(psycopg2.errors.InsufficientPrivilege):
            cur.execute("SELECT name FROM novamart.customers")


def test_no_full_card_numbers_remain(fixed_db):
    with connect(fixed_db) as conn:
        assert scalar(conn, r"SELECT count(*) FROM novamart.customers WHERE card_last4_masked ~ '^\d{13,19}$'") == 0
        assert scalar(conn, "SELECT count(*) FROM novamart.pan_classification_log") > 0


# ------------------------------------------------------------------ plans and data
def plan_relations(conn, sql):
    with conn.cursor() as cur:
        cur.execute("SET enable_seqscan = off")
        cur.execute("EXPLAIN (FORMAT JSON) " + sql)
        plan = cur.fetchone()[0][0]["Plan"]
        cur.execute("RESET enable_seqscan")
    found = []

    def walk(node):
        found.append((node.get("Relation Name"), node.get("Index Name")))
        for child in node.get("Plans", []):
            walk(child)
    walk(plan)
    return found


def test_inventory_queries_prune_to_one_partition(fixed_db):
    with connect(fixed_db) as conn:
        rels = {r for r, _ in plan_relations(conn, "SELECT * FROM novamart.inventory WHERE store_id = 2") if r}
    assert rels == {"inventory_store_2"}


def test_attribute_search_uses_the_path_ops_index(fixed_db):
    with connect(fixed_db) as conn:
        idx = {i for _, i in plan_relations(
            conn, """SELECT * FROM novamart.product_enrichment WHERE attributes @> '{"brand": "x"}'""") if i}
    assert "idx_product_enrichment_path_ops" in idx


def test_orphan_plans_are_kept_for_accounting(fixed_db):
    with connect(fixed_db) as conn:
        orphans = scalar(conn, """SELECT count(*) FROM novamart.novapay_plans p
                                  WHERE NOT EXISTS (SELECT 1 FROM novamart.customers c
                                                    WHERE c.customer_id = p.customer_id)""")
    assert orphans == 3


def test_bloat_view_and_autovacuum(fixed_db):
    with connect(fixed_db) as conn:
        assert scalar(conn, "SELECT count(*) FROM novamart.v_table_bloat_status") > 0
        disabled = scalar(conn, """SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                                   WHERE n.nspname = 'novamart' AND 'autovacuum_enabled=false' = ANY(c.reloptions)""")
    assert disabled == 0


def test_host_tuning_is_not_applied_by_migrations(fixed_db):
    """32GB shared_buffers from a migration would stop a small server from restarting."""
    with connect(fixed_db) as conn, conn.cursor() as cur:
        cur.execute("SELECT name FROM pg_file_settings WHERE sourcefile LIKE '%postgresql.auto.conf' "
                    "AND name IN ('shared_buffers', 'ssl', 'wal_level', 'archive_mode', 'max_connections')")
        assert cur.fetchall() == []
