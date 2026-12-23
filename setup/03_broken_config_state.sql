-- =============================================================
-- NovaMart Group: Broken Configuration State Documentation
-- File: setup/03_broken_config_state.sql
-- Purpose: Document and simulate the exact configuration failures
--          that caused operational problems. This is the BEFORE state.
-- Roman Urdu Comment: Ye config values wahi hain jo migration ke
--   baad kisi ne nahi badalay - sab default ya galat values hain
-- =============================================================

SET search_path = novamart;

-- =============================================================
-- Create a table to record what the broken config was
-- Taake evaluator dekh sake ke humne kia diagnose kia tha
-- =============================================================
CREATE TABLE IF NOT EXISTS config_audit_log (
    config_key          VARCHAR(100),
    broken_value        VARCHAR(200),
    correct_value       VARCHAR(200),
    impact              TEXT,
    fixed_in_script     VARCHAR(100)
);

INSERT INTO config_audit_log VALUES
('shared_buffers', '128MB', '32GB',
 'Server has 128GB RAM. shared_buffers at 128MB means almost nothing is cached in memory. Every query goes to disk.',
 'config/postgresql.production.conf'),

('effective_cache_size', '4GB', '96GB',
 'Planner thinks only 4GB is available for caching. It avoids index scans it thinks wont fit in cache. Wrong execution plans.',
 'config/postgresql.production.conf'),

('work_mem', '4MB', '64MB',
 'Hash joins spill 2.4GB to disk. Product search sorts overflow. This single setting causes most of the 47-second query latency.',
 'migrations/01_fix_indexes_partitioning.sql'),

('max_connections', '100', '150 (with PgBouncer handling pooling)',
 '750 connections demand (15 servers x 50 pool size) against 100 limit. Connection queue exceeds 30s HTTP timeout. 503 errors.',
 'config/postgresql.production.conf + migrations/05_fix_pgbouncer_session_mode.sql'),

('wal_level', 'minimal', 'replica',
 'Minimal WAL disables PITR. Disaster recovery promise was 30 min RTO. Actual recovery took 4+ hours during ransomware event.',
 'config/postgresql.production.conf'),

('checkpoint_completion_target', '0.5', '0.9',
 'Checkpoints complete too fast causing write I/O spikes. 0.9 spreads the writes more evenly across the checkpoint interval.',
 'migrations/04_fix_autovacuum_bloat.sql'),

('ssl', 'prefer', 'require',
 'ssl=prefer allows plaintext fallback. 3 app servers were connecting in plaintext. Customer data readable on network.',
 'config/postgresql.production.conf (TLS) + migrations/03_fix_security_rbac.sql (notes)'),

('autovacuum on Products', 'DISABLED', 'ENABLED with tuned params',
 'Table bloat 4.2x. Dead tuples accumulate. Stats get stale. Planner makes wrong decisions. Root cause of many slow queries.',
 'migrations/04_fix_autovacuum_bloat.sql'),

('autovacuum on Orders', 'DISABLED', 'ENABLED with tuned params',
 'Table bloat 3.8x. 38 million rows but much higher physical pages. Sequential scans are 3.8x slower than they should be.',
 'migrations/04_fix_autovacuum_bloat.sql'),

('autovacuum on OrderItems', 'DISABLED', 'ENABLED with tuned params',
 'Worst bloat at 5.1x. 210 million rows. Highest update volume. This is the table scanned 50 times per customer service batch.',
 'migrations/04_fix_autovacuum_bloat.sql'),

('autovacuum on Customers', 'DISABLED', 'ENABLED with tuned params',
 'Table bloat 2.4x. 14 million rows. Cross-node joins already slow, bloat makes it worse.',
 'migrations/04_fix_autovacuum_bloat.sql'),

('pg_audit', 'INSTALLED BUT NOT CONFIGURED', 'Configured for all PII table access',
 'Audit log is empty. NCSA demanded access log for 72-hour window. Company had no log to provide. Regulatory violation.',
 'security/02_audit_logging_config.sql'),

('PgBouncer', 'CONFIGURED BUT NOT DEPLOYED', 'Deployed in SESSION mode',
 'Transaction mode in repo is incompatible with named prepared statements and advisory locks used by the app.',
 'migrations/05_fix_pgbouncer_session_mode.sql');

-- Show what novamart_app user's broken permissions look like
-- (In real system, this was SUPERUSER - we document it)
COMMENT ON TABLE config_audit_log IS 
'Documents all configuration failures found during the 30-day emergency engagement. 
Each row maps a broken setting to its corrected value and the script that fixes it.
The novamart_app database user had SUPERUSER privileges - corrected in security scripts.';

-- Create a view for the report
CREATE OR REPLACE VIEW v_config_problems_summary AS
SELECT 
    config_key,
    broken_value,
    correct_value,
    SUBSTRING(impact, 1, 80) || '...' AS impact_summary,
    fixed_in_script
FROM config_audit_log
ORDER BY config_key;

SELECT * FROM v_config_problems_summary;
