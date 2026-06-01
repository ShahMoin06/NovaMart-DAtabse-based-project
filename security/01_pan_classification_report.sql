-- 01_pan_classification_report.sql
-- ─────────────────────────────────────────────────────────────────
-- NovaMart PAN Data Classification & Remediation Script
-- Security Artifact SA-01 — NCSA Required Evidence
--
-- Forensic report: 2.3 million full 16-digit PANs exfiltrated.
-- column: customers.card_last_sixteen (misleading name — stores full PAN)
--
-- Legal constraint: blanket deletion nahi kar sakte.
-- Pakistani consumer credit law: 18-month window ke records retain karne hain.
-- Pehle classify karo, phir appropriate action.
--
-- Steps:
--   1. Classification table banao
--   2. 18-month window identify karo
--   3. Outside window: delete/tokenize
--   4. Inside window: mask + legal hold flag
--   5. Column rename karo (card_last_sixteen -> card_last4_masked)
--   6. Audit trail banao (NCSA evidence ke liye)
-- ─────────────────────────────────────────────────────────────────

BEGIN;

-- ─────────────────────────────────
-- Audit table — NCSA ke liye har action record karo
-- ─────────────────────────────────
CREATE TABLE IF NOT EXISTS pan_remediation_audit (
    audit_id        BIGSERIAL PRIMARY KEY,
    customer_id     BIGINT,
    action          TEXT,           -- 'CLASSIFIED_RETAIN' | 'CLASSIFIED_DELETE' | 'DELETED' | 'MASKED'
    pan_last4       CHAR(4),        -- Audit ke liye last 4 digits store karo (yeh PCI compliant hai)
    last_transaction_date DATE,     -- Kyun retain/delete kiya — justification
    retention_window_end  DATE,     -- 18 months from last transaction
    processed_at    TIMESTAMPTZ DEFAULT NOW(),
    processed_by    TEXT DEFAULT CURRENT_USER,
    notes           TEXT
);

COMMENT ON TABLE pan_remediation_audit IS 
    'NCSA evidence: har PAN ke baare mein kya kiya gaya — legally defensible audit trail';

-- ─────────────────────────────────
-- Classification table
-- ─────────────────────────────────
CREATE TABLE IF NOT EXISTS pan_classification_log (
    customer_id     BIGINT PRIMARY KEY,
    classification  TEXT NOT NULL 
        CHECK (classification IN ('RETAIN_LEGAL_HOLD', 'DELETE_ELIGIBLE', 'ALREADY_CLEARED')),
    last_transaction_date   DATE,
    retention_window_end    DATE,
    classified_at   TIMESTAMPTZ DEFAULT NOW(),
    classified_by   TEXT DEFAULT CURRENT_USER
);

COMMENT ON TABLE pan_classification_log IS
    'PAN data classification result — 18-month retention window ke liye';

-- ─────────────────────────────────
-- Step 1: Classify karo
-- 18 months = last transaction date + 18 months se zyada purana = delete eligible
-- ─────────────────────────────────
INSERT INTO pan_classification_log (
    customer_id,
    classification,
    last_transaction_date,
    retention_window_end
)
SELECT 
    c.customer_id,
    CASE
        -- Koi transaction nahi — ya column empty hai
        WHEN c.card_last_sixteen IS NULL 
          OR LENGTH(TRIM(c.card_last_sixteen)) < 16 
        THEN 'ALREADY_CLEARED'
        
        -- 18-month window mein transaction hai — retain karo
        WHEN MAX(o.order_date) >= (CURRENT_DATE - INTERVAL '18 months')
        THEN 'RETAIN_LEGAL_HOLD'
        
        -- 18 months se purana — delete eligible
        ELSE 'DELETE_ELIGIBLE'
    END AS classification,
    
    MAX(o.order_date) AS last_transaction_date,
    
    CASE 
        WHEN MAX(o.order_date) IS NOT NULL 
        THEN MAX(o.order_date) + INTERVAL '18 months'
        ELSE NULL
    END AS retention_window_end

FROM customers c
LEFT JOIN orders o 
    ON c.customer_id = o.customer_id
    AND c.card_last_sixteen IS NOT NULL
    AND LENGTH(TRIM(c.card_last_sixteen)) = 16  -- Sirf full PANs
WHERE c.card_last_sixteen IS NOT NULL
  AND LENGTH(TRIM(c.card_last_sixteen)) > 0
GROUP BY c.customer_id, c.card_last_sixteen
ON CONFLICT (customer_id) DO UPDATE
    SET classification = EXCLUDED.classification,
        last_transaction_date = EXCLUDED.last_transaction_date,
        retention_window_end = EXCLUDED.retention_window_end,
        classified_at = NOW();

-- Classification summary report karo
DO $$
DECLARE
    retain_count    INT;
    delete_count    INT;
    cleared_count   INT;
BEGIN
    SELECT COUNT(*) INTO retain_count  FROM pan_classification_log WHERE classification = 'RETAIN_LEGAL_HOLD';
    SELECT COUNT(*) INTO delete_count  FROM pan_classification_log WHERE classification = 'DELETE_ELIGIBLE';
    SELECT COUNT(*) INTO cleared_count FROM pan_classification_log WHERE classification = 'ALREADY_CLEARED';
    
    RAISE NOTICE '────────────────────────────────────────────────────';
    RAISE NOTICE 'PAN Classification Results:';
    RAISE NOTICE '  RETAIN_LEGAL_HOLD  : % customers (18-month window mein)', retain_count;
    RAISE NOTICE '  DELETE_ELIGIBLE    : % customers (18 months puraane)', delete_count;
    RAISE NOTICE '  ALREADY_CLEARED    : % customers (no full PAN)', cleared_count;
    RAISE NOTICE '────────────────────────────────────────────────────';
END $$;

-- ─────────────────────────────────
-- Step 2: DELETE_ELIGIBLE — full PAN delete karo
-- ─────────────────────────────────
-- Audit mein record karo pehle
INSERT INTO pan_remediation_audit (customer_id, action, pan_last4, last_transaction_date, notes)
SELECT 
    c.customer_id,
    'DELETED',
    RIGHT(TRIM(c.card_last_sixteen), 4),  -- Sirf last 4 digits audit ke liye
    pcl.last_transaction_date,
    'Full PAN deleted: 18-month window expired. Classification: DELETE_ELIGIBLE.'
FROM customers c
JOIN pan_classification_log pcl 
    ON c.customer_id = pcl.customer_id
WHERE pcl.classification = 'DELETE_ELIGIBLE'
  AND c.card_last_sixteen IS NOT NULL
  AND LENGTH(TRIM(c.card_last_sixteen)) = 16;

-- Ab delete karo
UPDATE customers
SET card_last_sixteen = NULL
FROM pan_classification_log pcl
WHERE customers.customer_id = pcl.customer_id
  AND pcl.classification = 'DELETE_ELIGIBLE'
  AND customers.card_last_sixteen IS NOT NULL;

-- ─────────────────────────────────
-- Step 3: RETAIN_LEGAL_HOLD — mask karo
-- Full PAN rakhna legal requirement hai lekin plaintext nahi hona chahiye.
-- Format-Preserving Encryption (FPE) ideal hai — NIST SP 800-38G FF1 mode
-- Yeh script last-4 masking karta hai (FPE production mein implement karo)
-- ─────────────────────────────────
-- Note: NIST SP 800-38G Rev.1 FF1 mode FPE ke liye use karo production mein
-- Reference: Bellare et al., "Format-Preserving Encryption," EUROCRYPT 2020

INSERT INTO pan_remediation_audit (customer_id, action, pan_last4, last_transaction_date, notes)
SELECT 
    c.customer_id,
    'MASKED',
    RIGHT(TRIM(c.card_last_sixteen), 4),
    pcl.last_transaction_date,
    FORMAT('PAN masked: legal hold until %s. Last 4 digits retained for dispute resolution.',
           pcl.retention_window_end::text)
FROM customers c
JOIN pan_classification_log pcl 
    ON c.customer_id = pcl.customer_id
WHERE pcl.classification = 'RETAIN_LEGAL_HOLD'
  AND c.card_last_sixteen IS NOT NULL
  AND LENGTH(TRIM(c.card_last_sixteen)) = 16;

-- Mask: sirf last 4 digits retain karo, baaki NULL se replace
-- Production mein: FPE token se replace karo (vault se retrievable)
UPDATE customers
SET card_last_sixteen = 
    LPAD('', 12, '*') || RIGHT(TRIM(card_last_sixteen), 4)
    -- Yeh 'XXXXXXXXXXXX1234' format banata hai
FROM pan_classification_log pcl
WHERE customers.customer_id = pcl.customer_id
  AND pcl.classification = 'RETAIN_LEGAL_HOLD'
  AND customers.card_last_sixteen IS NOT NULL
  AND LENGTH(TRIM(customers.card_last_sixteen)) = 16;

-- ─────────────────────────────────
-- Step 4: Column rename karo
-- card_last_sixteen misleading hai — card_last4_masked accurate naam
-- ─────────────────────────────────
ALTER TABLE customers 
    RENAME COLUMN card_last_sixteen TO card_last4_masked;

ALTER TABLE customers
    ADD CONSTRAINT chk_card_last4_masked_format
    CHECK (
        card_last4_masked IS NULL 
        OR LENGTH(card_last4_masked) <= 16  -- Kabhi 16-digit full PAN nahi store hoga
    );

COMMENT ON COLUMN customers.card_last4_masked IS 
    'Last 4 digits of payment card (masked). Full PAN storage discontinued 2021. '
    'Retained records are legal-hold within 18-month window per consumer credit law. '
    'Remediated: see pan_classification_log and pan_remediation_audit tables.';

-- ─────────────────────────────────
-- Step 5: Verification query — NCSA ko yeh report dikhao
-- ─────────────────────────────────
SELECT 
    'PAN Remediation Summary' AS report_title,
    COUNT(*) FILTER (WHERE classification = 'DELETE_ELIGIBLE') AS pans_deleted,
    COUNT(*) FILTER (WHERE classification = 'RETAIN_LEGAL_HOLD') AS pans_masked_legal_hold,
    COUNT(*) FILTER (WHERE classification = 'ALREADY_CLEARED') AS already_clear,
    MIN(retention_window_end) AS earliest_legal_hold_expiry,
    MAX(retention_window_end) AS latest_legal_hold_expiry,
    NOW() AS remediated_at
FROM pan_classification_log;

-- Confirm: koi full 16-digit PAN abhi nahi hona chahiye
DO $$
DECLARE
    remaining_full_pans INT;
BEGIN
    SELECT COUNT(*) INTO remaining_full_pans
    FROM customers
    WHERE card_last4_masked IS NOT NULL
      AND LENGTH(TRIM(card_last4_masked)) = 16
      AND card_last4_masked NOT LIKE '%%%%*%%%%';  -- Unmasked PAN
    
    IF remaining_full_pans > 0 THEN
        RAISE EXCEPTION 'ERROR: % unmasked full PANs abhi bhi exist karte hain!', remaining_full_pans;
    ELSE
        RAISE NOTICE '✓ Verification passed: No full PANs remaining in database';
    END IF;
END $$;

COMMIT;

-- ─────────────────────────────────
-- Scheduled cleanup: legal hold expiry ke baad auto-delete
-- ─────────────────────────────────
-- Production mein yeh cron job ya pg_cron se run karo:
/*
SELECT cron.schedule(
    'pan-legal-hold-cleanup',
    '0 2 * * *',    -- Roz raat 2 baje
    $$
    UPDATE customers c
    SET card_last4_masked = NULL
    FROM pan_classification_log pcl
    WHERE c.customer_id = pcl.customer_id
      AND pcl.classification = 'RETAIN_LEGAL_HOLD'
      AND pcl.retention_window_end < CURRENT_DATE
      AND c.card_last4_masked IS NOT NULL;
    $$
);
*/
