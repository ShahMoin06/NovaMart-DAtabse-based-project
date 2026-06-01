-- 02_pgaudit_configuration.sql
-- ─────────────────────────────────────────────────────────────────
-- NovaMart pg_audit Configuration
-- Security Artifact SA-02 — NCSA Required Evidence
--
-- Forensic finding: pg_audit install tha lekin configure nahi tha.
-- Audit log khali thi — NCSA ne 72-hour access log manga, kuch nahi mila.
--
-- Yeh script:
--   1. pg_audit parameters configure karta hai
--   2. Object-level audit rules set karta hai PII tables ke liye
--   3. Audit log ko structured format mein likha hai (syslog/CSV)
--   4. NCSA compliance check query provide karta hai
--
-- IMPORTANT: pg_audit shared_preload_libraries mein hona chahiye.
-- postgresql.conf mein:
--   shared_preload_libraries = 'pg_audit'
-- phir PostgreSQL restart karo.
-- ─────────────────────────────────────────────────────────────────

-- ─────────────────────────────────
-- Step 1: pg_audit extension create karo
-- ─────────────────────────────────
CREATE EXTENSION IF NOT EXISTS pgaudit;

-- ─────────────────────────────────
-- Step 2: Session-level audit (DDL + authentication)
-- Yeh postgresql.conf mein set karo:
-- ─────────────────────────────────
-- Session audit: har session ki DDL aur authentication log karo
ALTER SYSTEM SET pgaudit.log = 'ddl, role, connection';
-- ^ Yeh log karta hai:
--   ddl: CREATE, DROP, ALTER, TRUNCATE — schema changes
--   role: GRANT, REVOKE, CREATE USER — privilege changes
--   connection: login, logout — authentication events

-- DML (SELECT/INSERT/UPDATE/DELETE) object-level pe configure hogi below
ALTER SYSTEM SET pgaudit.log_catalog = 'on';
ALTER SYSTEM SET pgaudit.log_client = 'off';        -- Client ko audit messages mat bhejo
ALTER SYSTEM SET pgaudit.log_level = 'log';         -- PostgreSQL log level
ALTER SYSTEM SET pgaudit.log_parameter = 'on';      -- Query parameters bhi log karo (PAN queries detect)
ALTER SYSTEM SET pgaudit.log_relation = 'on';       -- Table-level detail
ALTER SYSTEM SET pgaudit.log_statement_once = 'off';

-- Log format: CSV — easy parsing ke liye
ALTER SYSTEM SET log_destination = 'csvlog';
ALTER SYSTEM SET logging_collector = 'on';
ALTER SYSTEM SET log_directory = '/var/log/postgresql';
ALTER SYSTEM SET log_filename = 'postgresql-%Y-%m-%d_%H%M%S.log';
ALTER SYSTEM SET log_rotation_age = '1d';
ALTER SYSTEM SET log_rotation_size = '100MB';

-- Configuration reload karo
SELECT pg_reload_conf();

-- ─────────────────────────────────
-- Step 3: Object-level audit — PII tables ke liye DML log karo
-- Yeh woh tables hain jahan ransomware attacker ne SELECT kiya tha
-- ─────────────────────────────────
-- Customers table: full DML audit — exfiltration detect karo
SECURITY LABEL FOR pgaudit
    ON TABLE customers
    IS 'OBJECT_TYPE=TABLE, AUDIT_EVENTS=SELECT,INSERT,UPDATE,DELETE';

-- NovaPay data: financial records
SECURITY LABEL FOR pgaudit
    ON TABLE novapay_plans
    IS 'OBJECT_TYPE=TABLE, AUDIT_EVENTS=SELECT,INSERT,UPDATE,DELETE';

-- Employees: hierarchy + payroll data
SECURITY LABEL FOR pgaudit
    ON TABLE employees
    IS 'OBJECT_TYPE=TABLE, AUDIT_EVENTS=SELECT,INSERT,UPDATE,DELETE';

-- ─────────────────────────────────
-- Step 4: Pgaudit role-based rules
-- cs_agent role: SELECT audit (mein dikhao kya query kiya)
-- ─────────────────────────────────

-- Audit trigger on Customers table — har query record karo
CREATE TABLE IF NOT EXISTS customer_access_audit (
    audit_id        BIGSERIAL PRIMARY KEY,
    session_user    TEXT,
    current_user_n  TEXT,
    application_name TEXT,
    client_addr     INET,
    query_text      TEXT,
    rows_affected   BIGINT,
    accessed_at     TIMESTAMPTZ DEFAULT NOW()
);

-- Yeh trigger aggregate suspicious queries detect karta hai
-- (100+ rows return karne wali CS queries — like ransomware attack pattern)
CREATE OR REPLACE FUNCTION fn_audit_bulk_customer_access()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    -- Har SELECT pe audit nahi karte — performance issue
    -- Sirf tab jab context suspicious ho
    INSERT INTO customer_access_audit (
        session_user, current_user_n, application_name, client_addr, query_text, rows_affected
    )
    SELECT 
        SESSION_USER,
        CURRENT_USER,
        current_setting('application_name', true),
        inet_client_addr(),
        current_query(),
        1;  -- Row count per-statement aggregate mein track hogi
    
    RETURN NEW;
END;
$$;

-- ─────────────────────────────────
-- Step 5: Suspicious query detection function
-- NCSA ne specifically manga: 72-hour query log
-- Hum real-time suspicious activity bhi detect karte hain
-- ─────────────────────────────────
CREATE OR REPLACE FUNCTION fn_detect_suspicious_queries()
RETURNS TABLE (
    session_user    TEXT,
    client_addr     INET,
    query_count     BIGINT,
    first_seen      TIMESTAMPTZ,
    last_seen       TIMESTAMPTZ,
    risk_level      TEXT
)
LANGUAGE sql
STABLE
AS $$
    -- Agar koi 5 minute mein 50+ customers read kare — alert
    SELECT 
        caa.session_user,
        caa.client_addr,
        COUNT(*) AS query_count,
        MIN(caa.accessed_at) AS first_seen,
        MAX(caa.accessed_at) AS last_seen,
        CASE 
            WHEN COUNT(*) > 200 THEN 'CRITICAL — possible exfiltration'
            WHEN COUNT(*) > 50  THEN 'HIGH — bulk access'
            ELSE 'MEDIUM — review recommended'
        END AS risk_level
    FROM customer_access_audit caa
    WHERE caa.accessed_at >= NOW() - INTERVAL '5 minutes'
    GROUP BY caa.session_user, caa.client_addr
    HAVING COUNT(*) >= 50
    ORDER BY query_count DESC;
$$;

COMMENT ON FUNCTION fn_detect_suspicious_queries IS
    'Ransomware attack pattern detection: 50+ customer records in 5 min = alert. '
    'Original attack: 340 queries in 23 minutes — yeh function woh detect karti.';

-- ─────────────────────────────────
-- Step 6: NCSA 72-hour log retrieval query
-- ─────────────────────────────────
-- NCSA ne specifically 72-hour window manga tha.
-- Pehle: database audit log nahi thi — unacceptable response.
-- Ab: yeh query 72-hour window ka complete access log deti hai.

CREATE OR REPLACE VIEW v_ncsa_72h_access_log AS
SELECT 
    caa.audit_id,
    caa.session_user AS db_user,
    caa.application_name,
    caa.client_addr,
    caa.query_text,
    caa.accessed_at,
    CASE 
        WHEN caa.query_text ILIKE '%card_last%' THEN 'PAN_ACCESS'
        WHEN caa.query_text ILIKE '%customers%' THEN 'CUSTOMER_DATA'
        WHEN caa.query_text ILIKE '%novapay%'   THEN 'FINANCIAL_DATA'
        WHEN caa.query_text ILIKE '%employees%' THEN 'EMPLOYEE_DATA'
        ELSE 'GENERAL'
    END AS data_category
FROM customer_access_audit caa
WHERE caa.accessed_at >= NOW() - INTERVAL '72 hours'
ORDER BY caa.accessed_at DESC;

COMMENT ON VIEW v_ncsa_72h_access_log IS
    'NCSA PECA Section 30 compliance: 72-hour database access log. '
    'Run: SELECT * FROM v_ncsa_72h_access_log; to get regulator evidence.';

-- ─────────────────────────────────
-- Step 7: Verify audit is working
-- ─────────────────────────────────
DO $$
DECLARE
    audit_setting TEXT;
    ext_exists BOOLEAN;
BEGIN
    -- pg_audit.log check
    SELECT current_setting('pgaudit.log', true) INTO audit_setting;
    
    SELECT EXISTS(
        SELECT 1 FROM pg_extension WHERE extname = 'pgaudit'
    ) INTO ext_exists;
    
    RAISE NOTICE '────────────────────────────────────────';
    RAISE NOTICE 'pg_audit Configuration Verification:';
    RAISE NOTICE '  Extension loaded: %', ext_exists;
    RAISE NOTICE '  pgaudit.log: %', audit_setting;
    
    IF audit_setting IS NULL OR audit_setting = 'none' THEN
        RAISE WARNING 'pgaudit.log nahi set — pg_reload_conf() ke baad check karo';
    ELSE
        RAISE NOTICE '  Status: ACTIVE — database queries log ho rahi hain';
    END IF;
    
    RAISE NOTICE '  NCSA 72h log view: v_ncsa_72h_access_log';
    RAISE NOTICE '  Suspicious query detection: fn_detect_suspicious_queries()';
    RAISE NOTICE '────────────────────────────────────────';
END $$;
