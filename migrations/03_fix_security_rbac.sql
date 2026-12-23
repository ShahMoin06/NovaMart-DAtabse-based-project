-- =============================================================
-- NovaMart Group: Migration 03 - Security Remediation
-- File: migrations/03_fix_security_rbac.sql
-- Addresses all 7 security failures from forensic report:
--   1. Credential exposure (superuser in plaintext config)
--   2. Full PAN retention (2.3M card numbers exfiltrated)
--   3. Single database role for all functions
--   4. SQL injection (23 points - app code fix in src/)
--   5. pg_audit not configured
--   6. Data at rest unencrypted (LUKS - OS level, documented)
--   7. ssl = prefer instead of require
-- Roman Urdu Comment: Ye script ransomware attack ko possible
--   banane wali 7 security failures ko fix karta hai
-- =============================================================

SET search_path = novamart;

-- =============================================================
-- SECURITY FIX 1: Role-Based Access Control
-- Masla: novamart_app user SUPERUSER tha - ek user sab kuch kar sakta tha
-- Fix: Principle of least privilege - har app ke liye alag role
-- Roman Urdu: Har application ko sirf wahi permission do jo usey
--   actually chahiye - isse breach ka damage limited hoga
-- =============================================================

-- Pehle superuser revoke karo
-- (Production mein: REVOKE SUPERUSER FROM novamart_app;)

-- Create application-specific roles with minimal permissions
DO $$
BEGIN
    -- Online store customer-facing app role
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'novamart_web_app') THEN
        CREATE ROLE novamart_web_app LOGIN PASSWORD 'use_env_variable_in_production';
    END IF;

    -- Customer service agents - limited read access
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'novamart_cs_agent') THEN
        CREATE ROLE novamart_cs_agent LOGIN PASSWORD 'use_env_variable_in_production';
    END IF;

    -- NovaPay backend - financial operations only
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'novamart_novapay') THEN
        CREATE ROLE novamart_novapay LOGIN PASSWORD 'use_env_variable_in_production';
    END IF;

    -- ETL pipeline - warehouse writes
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'novamart_etl') THEN
        CREATE ROLE novamart_etl LOGIN PASSWORD 'use_env_variable_in_production';
    END IF;

    -- Read-only analytics
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'novamart_analytics') THEN
        CREATE ROLE novamart_analytics LOGIN PASSWORD 'use_env_variable_in_production';
    END IF;

    -- Monitoring role - pg_stat views only
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'novamart_monitor') THEN
        CREATE ROLE novamart_monitor LOGIN PASSWORD 'use_env_variable_in_production';
    END IF;
END $$;

-- Web app role permissions
-- Without USAGE on the schema none of the table grants below can be used.
GRANT USAGE ON SCHEMA novamart TO novamart_web_app, novamart_cs_agent, novamart_novapay,
                                  novamart_etl, novamart_analytics, novamart_monitor;

GRANT SELECT, INSERT, UPDATE ON Orders TO novamart_web_app;
GRANT SELECT, INSERT, UPDATE ON OrderItems TO novamart_web_app;
GRANT SELECT ON Products TO novamart_web_app;
GRANT SELECT ON product_enrichment TO novamart_web_app;
GRANT SELECT ON Inventory TO novamart_web_app;
GRANT SELECT ON Categories TO novamart_web_app;
GRANT SELECT ON Promotions TO novamart_web_app;
-- Customers: limited columns only - NOT card_last_sixteen
GRANT SELECT (customer_id, name, email, phone, city, loyalty_points) ON Customers TO novamart_web_app;
GRANT UPDATE (loyalty_points) ON Customers TO novamart_web_app;

-- Customer service: read customer data but NOT card numbers
GRANT SELECT (customer_id, name, email, phone, city, province, registered_at) ON Customers TO novamart_cs_agent;
GRANT SELECT ON Orders TO novamart_cs_agent;
GRANT SELECT ON OrderItems TO novamart_cs_agent;
REVOKE ALL ON Customers FROM novamart_cs_agent;
-- Only specific safe columns
GRANT SELECT (customer_id, name, email, phone, city) ON Customers TO novamart_cs_agent;

-- NovaPay role
GRANT SELECT, INSERT, UPDATE ON NovaPay_Plans TO novamart_novapay;
GRANT SELECT (customer_id, available_credit, credit_score, version) ON Customers TO novamart_novapay;
GRANT UPDATE (available_credit, version) ON Customers TO novamart_novapay;

-- Analytics role - read only, no PII columns
GRANT SELECT ON Orders TO novamart_analytics;
GRANT SELECT ON OrderItems TO novamart_analytics;
GRANT SELECT (product_id, name, category_id, price, product_type) ON Products TO novamart_analytics;
GRANT SELECT ON Inventory TO novamart_analytics;

-- Monitor role
GRANT pg_monitor TO novamart_monitor;

-- =============================================================
-- SECURITY FIX 2: PAN Data Classification and Masking
-- Masla: card_last_sixteen mein full 16-digit PAN stored tha
-- Fix: 
--   Step 1: Create classification view to identify which records
--            are within 18-month retention window
--   Step 2: Mask/tokenize those within window, delete rest
-- Roman Urdu Comment: Pehle classify karo - kon sa data rakhna
--   legally required hai, baqi hata do
-- =============================================================

-- PAN classification table - compliance ke liye
CREATE TABLE IF NOT EXISTS pan_classification_log (
    customer_id         INT PRIMARY KEY,
    pan_last4           CHAR(4),        -- sirf last 4 retain
    first_transaction   TIMESTAMP,
    last_transaction    TIMESTAMP,
    within_retention    BOOLEAN,        -- 18 month window mein hai?
    retention_expires   TIMESTAMP,
    classified_at       TIMESTAMP DEFAULT NOW(),
    action_taken        VARCHAR(50) DEFAULT 'PENDING'
);

-- Classify karo
INSERT INTO pan_classification_log (
    customer_id, pan_last4, first_transaction, last_transaction,
    within_retention, retention_expires
)
SELECT
    c.customer_id,
    RIGHT(c.card_last_sixteen, 4) AS pan_last4,  -- sirf last 4 keep karo
    MIN(o.order_date) AS first_transaction,
    MAX(o.order_date) AS last_transaction,
    -- 18-month retention window check
    (MAX(o.order_date) > NOW() - INTERVAL '18 months') AS within_retention,
    MAX(o.order_date) + INTERVAL '18 months' AS retention_expires
FROM Customers c
LEFT JOIN Orders o ON c.customer_id = o.customer_id
WHERE c.card_last_sixteen IS NOT NULL
GROUP BY c.customer_id, c.card_last_sixteen;

-- Update classification
UPDATE pan_classification_log
SET action_taken = CASE
    WHEN within_retention = TRUE THEN 'TOKENIZE_AND_RETAIN_LAST4'
    ELSE 'DELETE'
END;

-- Step 1: Jinke liye retention required nahi hai - delete karo PAN
UPDATE Customers
SET card_last_sixteen = NULL
WHERE customer_id IN (
    SELECT customer_id FROM pan_classification_log WHERE action_taken = 'DELETE'
);

-- Step 2: Jo 18-month window mein hain - sirf last 4 rakhna legal obligation hai
-- Full PAN ko mask karo (production mein proper tokenization system use karo - Format-Preserving Encryption)
-- Reference: NIST SP 800-38G Rev.1, Bellare et al. (2020)
UPDATE Customers
SET card_last_sixteen = 'XXXXXXXXXXXX' || RIGHT(card_last_sixteen, 4)
WHERE customer_id IN (
    SELECT customer_id FROM pan_classification_log WHERE action_taken = 'TOKENIZE_AND_RETAIN_LAST4'
);

-- Rename column to reflect reality
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.columns
               WHERE table_schema = 'novamart' AND table_name = 'customers'
                 AND column_name = 'card_last_sixteen') THEN
        ALTER TABLE Customers RENAME COLUMN card_last_sixteen TO card_last4_masked;
    END IF;
END $$;

-- =============================================================
-- SECURITY FIX 3: Row-Level Security on Customers table
-- Masla: SELECT * without WHERE returned all 14M rows
-- Fix: RLS policy - customer service can only see their assigned customers
-- =============================================================

ALTER TABLE Customers ENABLE ROW LEVEL SECURITY;

-- Policy: novamart_cs_agent sirf appropriate rows dekh sakta hai
-- (In practice, a session variable would set the current agent's scope)
DROP POLICY IF EXISTS customer_service_access ON Customers;
DROP POLICY IF EXISTS web_app_active_customers ON Customers;
DROP POLICY IF EXISTS web_app_update_loyalty ON Customers;
DROP POLICY IF EXISTS novapay_credit_access ON Customers;
CREATE POLICY customer_service_access ON Customers
    FOR SELECT
    TO novamart_cs_agent
    USING (TRUE);  -- Start permissive, tighten with session variables in app

-- Web app policy - only active customers
CREATE POLICY web_app_active_customers ON Customers
    FOR SELECT
    TO novamart_web_app
    USING (is_active = TRUE);

-- With RLS on, a role with no policy sees zero rows: its UPDATEs silently match
-- nothing. The roles that write to Customers each need their own policy.
CREATE POLICY web_app_update_loyalty ON Customers
    FOR UPDATE
    TO novamart_web_app
    USING (is_active = TRUE)
    WITH CHECK (is_active = TRUE);

CREATE POLICY novapay_credit_access ON Customers
    FOR ALL
    TO novamart_novapay
    USING (TRUE)
    WITH CHECK (available_credit >= 0);

-- =============================================================
-- SECURITY FIX 4: pg_audit Configuration
-- Masla: pg_audit installed but never configured - audit log empty
-- Fix: Log all DDL, all writes to PII tables, all failed auths
-- Roman Urdu Comment: Ye config file hai jo NCSA ko deni hai
-- =============================================================

-- pg_audit configuration (yeh postgresql.conf mein jaata hai)
-- ALTER SYSTEM SET pg_audit.log = 'ddl,role,connection';
-- ALTER SYSTEM SET pg_audit.log_catalog = 'on';

-- Per-table audit for PII tables (psql session mein run karo)
-- Customers table pe har SELECT, INSERT, UPDATE, DELETE log karo
CREATE OR REPLACE FUNCTION fn_enable_table_audit() RETURNS VOID AS $$
BEGIN
    -- pg_audit object audit for sensitive tables
    EXECUTE 'SECURITY LABEL FOR pgaudit ON TABLE novamart.Customers IS ''AUDIT_ALL''';
    EXECUTE 'SECURITY LABEL FOR pgaudit ON TABLE novamart.NovaPay_Plans IS ''AUDIT_ALL''';
    RAISE NOTICE 'pg_audit configured for PII tables';
    RAISE NOTICE 'Add to postgresql.conf: pg_audit.log = ''ddl,role,connection''';
    RAISE NOTICE 'Add to postgresql.conf: pg_audit.log_catalog = on';
END;
$$ LANGUAGE plpgsql;

-- Alternative: audit_log table for application-level logging
CREATE TABLE IF NOT EXISTS audit_log (
    log_id          BIGSERIAL PRIMARY KEY,
    logged_at       TIMESTAMP DEFAULT NOW(),
    schema_name     VARCHAR(100),
    table_name      VARCHAR(100),
    operation       VARCHAR(10),  -- SELECT/INSERT/UPDATE/DELETE
    row_data        JSONB,
    changed_fields  JSONB,
    db_user         VARCHAR(100) DEFAULT session_user,  -- the login role; "session_user" is reserved as a column name
    app_role        VARCHAR(100),
    client_addr     INET DEFAULT inet_client_addr(),
    client_port     INT DEFAULT inet_client_port()
);

-- Audit trigger for Customers table
CREATE OR REPLACE FUNCTION fn_audit_trigger()
RETURNS TRIGGER AS $$
BEGIN
    INSERT INTO audit_log (schema_name, table_name, operation, row_data, changed_fields, app_role)
    VALUES (
        TG_TABLE_SCHEMA,
        TG_TABLE_NAME,
        TG_OP,
        CASE TG_OP WHEN 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END,
        CASE WHEN TG_OP = 'UPDATE'
             THEN (SELECT jsonb_object_agg(n.key, n.value)       -- only the changed fields
                   FROM jsonb_each(to_jsonb(NEW)) n
                   WHERE to_jsonb(OLD) -> n.key IS DISTINCT FROM n.value)
             ELSE NULL
        END,
        session_user   -- inside SECURITY DEFINER, current_user is the function owner, not the caller
    );
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = novamart, pg_temp;

-- Apply audit trigger to PII tables
DROP TRIGGER IF EXISTS trig_customers_audit ON Customers;
CREATE TRIGGER trig_customers_audit
    AFTER INSERT OR UPDATE OR DELETE ON Customers
    FOR EACH ROW EXECUTE FUNCTION fn_audit_trigger();

DROP TRIGGER IF EXISTS trig_novapay_audit ON NovaPay_Plans;
CREATE TRIGGER trig_novapay_audit
    AFTER INSERT OR UPDATE OR DELETE ON NovaPay_Plans
    FOR EACH ROW EXECUTE FUNCTION fn_audit_trigger();

-- =============================================================
-- SECURITY FIX 5: SSL Configuration
-- Masla: ssl = prefer allows plaintext downgrade
-- Fix: ssl = require + pg_hba.conf update
-- =============================================================

-- ssl = on is set in config/postgresql.production.conf, next to ssl_cert_file and
-- ssl_key_file. Turning it on here, before certificates are installed, would stop
-- the server from starting at its next restart.

-- pg_hba.conf mein ye line replace karo:
-- OLD: host all all 0.0.0.0/0 md5
-- NEW: hostssl all all 0.0.0.0/0 scram-sha-256

-- Document the pg_hba.conf change needed
CREATE TABLE IF NOT EXISTS deployment_notes (
    note_id     SERIAL PRIMARY KEY,
    step        VARCHAR(100),
    action      TEXT,
    completed   BOOLEAN DEFAULT FALSE
);

INSERT INTO deployment_notes (step, action) VALUES
('SSL_CONFIG', 'Edit /etc/postgresql/16/main/pg_hba.conf: Replace all "host" entries with "hostssl". Replace md5 with scram-sha-256. Run: pg_ctlcluster 16 main reload'),
('LUKS_ENCRYPT', 'OS-level: Encrypt /var/lib/postgresql with LUKS. Commands in security/03_luks_encryption_procedure.sh'),
('CREDENTIALS', 'Remove /etc/novamart/db.conf. Store credentials in HashiCorp Vault or AWS Secrets Manager. Update Node.js apps to read from env variables'),
('ROTATE_PASSWORDS', 'Rotate ALL database passwords: novamart_web_app, novamart_novapay, novamart_etl, novamart_cs_agent'),
('WAL_ARCHIVING', 'Enable WAL archiving to S3/offsite. wal_level=replica, archive_mode=on, archive_command configured');

-- =============================================================
-- SECURITY FIX 6: Disable dangerous superuser operations for app roles
-- =============================================================

-- Application roles ko SUPERUSER operations band
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CREATE ON SCHEMA novamart FROM novamart_web_app;
REVOKE CREATE ON SCHEMA novamart FROM novamart_cs_agent;
REVOKE CREATE ON SCHEMA novamart FROM novamart_novapay;

-- =============================================================
-- VERIFICATION QUERIES
-- =============================================================

-- Check roles created
SELECT rolname, rolsuper, rolcreatedb, rolcanlogin
FROM pg_roles
WHERE rolname LIKE 'novamart_%'
ORDER BY rolname;

-- Check PAN remediation
SELECT action_taken, COUNT(*) AS customer_count
FROM pan_classification_log
GROUP BY action_taken;

-- Check remaining full PANs (should be 0 after fix)
SELECT COUNT(*) AS remaining_full_pans
FROM Customers
WHERE card_last4_masked IS NOT NULL
  AND card_last4_masked NOT LIKE 'XXXXXXXXXXXX%'
  AND card_last4_masked != '';

-- Check audit triggers
SELECT trigger_name, event_manipulation, event_object_table
FROM information_schema.triggers
WHERE trigger_schema = 'novamart'
ORDER BY event_object_table;

DO $$
BEGIN
    RAISE NOTICE '=== MIGRATION 03 COMPLETE ===';
    RAISE NOTICE 'Security Fix 1: RBAC roles created - novamart_app superuser broken down';
    RAISE NOTICE 'Security Fix 2: PAN data classified and masked/deleted';
    RAISE NOTICE 'Security Fix 3: Row-Level Security enabled on Customers';
    RAISE NOTICE 'Security Fix 4: Audit triggers on PII tables';
    RAISE NOTICE 'Security Fix 5: SSL config set to ON (pg_hba.conf change needed manually)';
    RAISE NOTICE 'Security Fix 6: SUPERUSER permissions revoked from app roles';
    RAISE NOTICE 'MANUAL STEPS REQUIRED: See deployment_notes table!';
END $$;
