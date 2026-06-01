-- =============================================================
-- NovaMart Group: Migration 05 - PgBouncer Session Mode Fix
-- File: migrations/05_fix_pgbouncer_session_mode.sql
-- Addresses: Connection pool exhaustion (750 demand vs 100 max)
-- CRITICAL INSIGHT: Repo had PgBouncer in TRANSACTION mode which
--   is INCOMPATIBLE with:
--   1. Named prepared statements (used in product search)
--   2. PostgreSQL advisory locks (used in inventory reservation)
-- Fix: SESSION mode (not transaction mode!)
-- Roman Urdu Comment: PgBouncer configured tha transaction mode
--   mein jo prepared statements aur advisory locks toRTa hai -
--   session mode mein lagao
-- =============================================================

-- =============================================================
-- This SQL file documents the PgBouncer configuration.
-- Actual pgbouncer.ini is in monitoring/pgbouncer.ini
-- This script validates the setup from the database side.
-- =============================================================

SET search_path = novamart;

-- =============================================================
-- STEP 1: Document why transaction mode FAILS here
-- =============================================================

CREATE TABLE IF NOT EXISTS technical_decisions (
    decision_id     SERIAL PRIMARY KEY,
    component       VARCHAR(100),
    broken_choice   TEXT,
    correct_choice  TEXT,
    reason          TEXT,
    reference       TEXT
);

INSERT INTO technical_decisions (component, broken_choice, correct_choice, reason, reference) VALUES
(
    'PgBouncer Pool Mode',
    'pool_mode = transaction',
    'pool_mode = session',
    'Named prepared statements (PREPARE / EXECUTE) require the same backend connection for their lifetime. Transaction mode does NOT guarantee this - it returns the connection to pool after each transaction. This breaks PREPARE statements. Advisory locks (pg_advisory_lock) also require persistent connection in session mode - they are released when the connection closes, not when the transaction ends. Both features are used by NovaMart application code.',
    'PgBouncer docs: "Transaction pooling mode: Named prepared statements and advisory locks not supported"'
),
(
    'Connection Pool Size per App Server',
    '50 connections x 15 servers = 750 total',
    '10 connections x 15 servers = 150, PgBouncer manages actual DB connections',
    'PgBouncer sits between app servers and PostgreSQL. App servers connect to PgBouncer (up to 10 each = 150 total to pgbouncer). PgBouncer maintains a smaller pool to actual PostgreSQL (e.g., 50 real DB connections). This multiplexes 150 app connections through 50 DB connections.',
    'PgBouncer docs: Connection pooling architecture'
);

-- =============================================================
-- STEP 2: Create a monitoring view for connection health
-- =============================================================

CREATE OR REPLACE VIEW v_connection_health AS
SELECT
    count(*) FILTER (WHERE state = 'active') AS active_connections,
    count(*) FILTER (WHERE state = 'idle') AS idle_connections,
    count(*) FILTER (WHERE state = 'idle in transaction') AS idle_in_transaction,
    count(*) FILTER (WHERE state = 'idle in transaction (aborted)') AS aborted_tx,
    count(*) AS total_connections,
    current_setting('max_connections')::INT AS max_connections,
    ROUND(count(*)::NUMERIC / current_setting('max_connections')::INT * 100, 1) AS utilization_pct
FROM pg_stat_activity
WHERE datname = current_database();

-- Long-running idle-in-transaction (leak detection)
CREATE OR REPLACE VIEW v_idle_tx_alert AS
SELECT
    pid,
    usename,
    application_name,
    state,
    EXTRACT(EPOCH FROM (NOW() - xact_start))::INT AS tx_age_seconds,
    SUBSTRING(query, 1, 100) AS query_snippet
FROM pg_stat_activity
WHERE state = 'idle in transaction'
  AND xact_start < NOW() - INTERVAL '60 seconds'
ORDER BY tx_age_seconds DESC;

COMMENT ON VIEW v_idle_tx_alert IS
'Alert when this view returns rows. Idle-in-transaction connections hold locks and
waste connections. PgBouncer session mode will help but app-level timeouts also needed.
If count > 10, run: SELECT pg_terminate_backend(pid) FROM v_idle_tx_alert;';

-- =============================================================
-- STEP 3: Statement timeout to prevent runaway queries from
--         exhausting connections
-- =============================================================

-- Global statement timeout - koi bhi query 30 seconds se zyada nahi chalegi
ALTER SYSTEM SET statement_timeout = '30s';

-- Lock wait timeout - deadlock ke bajaye fast-fail
ALTER SYSTEM SET lock_timeout = '5s';

-- Idle transaction timeout - app bugs se idle-in-tx prevent karo
ALTER SYSTEM SET idle_in_transaction_session_timeout = '60s';

SELECT pg_reload_conf();

-- =============================================================
-- STEP 4: Verify connection stats
-- =============================================================

SELECT * FROM v_connection_health;

DO $$
BEGIN
    RAISE NOTICE '=== MIGRATION 05 COMPLETE ===';
    RAISE NOTICE 'PgBouncer configuration: Use SESSION mode (not transaction)';
    RAISE NOTICE 'Actual pgbouncer.ini file is in monitoring/ directory';
    RAISE NOTICE 'statement_timeout=30s, lock_timeout=5s, idle_in_transaction_timeout=60s set';
    RAISE NOTICE 'Run: docker-compose up pgbouncer (see monitoring/docker-compose.yml)';
END $$;
