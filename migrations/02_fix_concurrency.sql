-- =============================================================
-- NovaMart Group: Migration 02 - Fix Concurrency Issues
-- File: migrations/02_fix_concurrency.sql
-- Addresses:
--   1. Deadlocks (every 20 min during business hours)
--   2. Phantom inventory (847 incidents last quarter)
--   3. NovaPay lost updates (2,847 accounts, 14 hrs/week manual work)
-- Decision: Pessimistic Row-Level Locking + Global Lock Ordering
-- Reference: Bernstein et al. (2020), Cahill et al. (2009)
-- Roman Urdu Comment: Ye script concurrency ki sari problems fix
--   karta hai - deadlocks, phantom inventory, aur NovaPay race conditions
-- =============================================================

SET search_path = novamart;

-- =============================================================
-- PART 1: Lock Ordering Convention
-- Masla: Order placement locks Inventory first, then OrderItems
--        Order cancellation locks OrderItems first, then Inventory
--        => Deadly embrace (deadlock) jab dono concurrent hon
-- Fix: Har jagah ek hi order enforce karo:
--      ALWAYS lock Inventory BEFORE OrderItems
-- Roman Urdu: Ye SQL-level constraint nahi hai - application
--   code mein fix karna hoga (Node.js scripts mein)
-- =============================================================

-- Document the lock ordering convention
COMMENT ON TABLE Inventory IS
'LOCK ORDER RULE: Always lock Inventory rows BEFORE OrderItems rows in any transaction.
Never reverse this order. This prevents the deadlock between order placement and cancellation flows.
Application code must enforce this - see src/middleware/checkout_service.js';

COMMENT ON TABLE OrderItems IS
'LOCK ORDER RULE: Lock Inventory FIRST, then OrderItems. Never the reverse.
Third-party logistics vendor lock order violation was root cause of deadlock storm.
Vendor code workaround: wrap vendor calls in our own serialized lock acquisition wrapper.
See src/middleware/vendor_lock_wrapper.js';

-- =============================================================
-- PART 2: Add version column for optimistic lock fallback
-- Ye NovaPay available_credit ke liye hai
-- Masla: concurrent updates - last writer wins, earlier write lost
-- Fix: Version check before update - detect conflict
-- Roman Urdu Comment: Ye version number batata hai ke data
--   kab se nahi badla - conflict pe retry karo
-- =============================================================

-- NovaPay available_credit ke liye version column
ALTER TABLE Customers ADD COLUMN IF NOT EXISTS version INT DEFAULT 1 NOT NULL;
ALTER TABLE Customers ADD COLUMN IF NOT EXISTS last_credit_update TIMESTAMP DEFAULT NOW();

-- Version bump trigger - har update pe version badhao
CREATE OR REPLACE FUNCTION fn_bump_customer_version()
RETURNS TRIGGER AS $$
BEGIN
    NEW.version := OLD.version + 1;
    NEW.last_credit_update := NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql
SET search_path = novamart, pg_temp;  -- callers need not set search_path

DROP TRIGGER IF EXISTS trig_customer_version_bump ON Customers;
CREATE TRIGGER trig_customer_version_bump
    BEFORE UPDATE OF available_credit ON Customers
    FOR EACH ROW EXECUTE FUNCTION fn_bump_customer_version();

-- =============================================================
-- PART 3: Inventory Reservation - Safe Checkout Procedure
-- Masla: Read-decide-write without isolation = phantom inventory
-- Fix: SELECT ... FOR UPDATE + constraint check in one atomic tx
-- Roman Urdu Comment: Ye stored procedure safe checkout karta
--   hai - dono items atomically reserve karta hai ya rollback
-- =============================================================

CREATE OR REPLACE FUNCTION fn_safe_inventory_checkout(
    p_product_id    INT,
    p_store_id      INT,
    p_quantity      INT,
    p_order_id      INT
)
RETURNS TABLE(
    success         BOOLEAN,
    message         VARCHAR(200),
    remaining_qty   INT
) AS $$
DECLARE
    v_current_qty   INT;
    v_reserved_qty  INT;
    v_available     INT;
BEGIN
    -- LOCK ORDER RULE: Inventory pehle lock karo
    -- FOR UPDATE ensures exclusive lock - dusra transaction wait karega
    SELECT quantity, reserved_qty
    INTO v_current_qty, v_reserved_qty
    FROM Inventory
    WHERE product_id = p_product_id
      AND store_id = p_store_id
    FOR UPDATE;  -- Row-level lock yahan

    -- Agar row nahi mila
    IF NOT FOUND THEN
        RETURN QUERY SELECT FALSE, 'Product not found in this store'::VARCHAR(200), 0;
        RETURN;
    END IF;

    v_available := v_current_qty - v_reserved_qty;

    -- Check karo ke enough stock hai
    IF v_available < p_quantity THEN
        RETURN QUERY SELECT
            FALSE,
            ('Insufficient stock. Available: ' || v_available || ', Requested: ' || p_quantity)::VARCHAR(200),
            v_available;
        RETURN;
    END IF;

    -- Stock decrement karo (safely - within the same lock)
    UPDATE Inventory
    SET quantity = quantity - p_quantity,
        last_updated = NOW()
    WHERE product_id = p_product_id
      AND store_id = p_store_id;

    -- Ab OrderItems insert karo (LOCK ORDER: Inventory pehle tha, OrderItems baad mein)
    -- Caller transaction mein yeh hoga - function sirf inventory handle karta hai

    RETURN QUERY SELECT
        TRUE,
        ('Successfully reserved ' || p_quantity || ' units')::VARCHAR(200),
        (v_current_qty - p_quantity);
END;
$$ LANGUAGE plpgsql
SET search_path = novamart, pg_temp;  -- callers need not set search_path

-- =============================================================
-- PART 4: Safe NovaPay Credit Update (Optimistic Concurrency)
-- Masla: Multiple concurrent updates to available_credit
-- Fix: Read version, compute update, write with version check,
--      retry on version conflict (application handles retry)
-- Roman Urdu Comment: Version check lagaya hai - agar koi aur
--   update kar chuka ho toh error deta hai aur retry hoti hai
-- =============================================================

CREATE OR REPLACE FUNCTION fn_safe_credit_update(
    p_customer_id       INT,
    p_expected_version  INT,
    p_credit_delta      NUMERIC(12,2),
    p_operation         VARCHAR(50)  -- 'PAYMENT_RECEIVED', 'PLAN_CREATED', etc.
)
RETURNS TABLE(
    success         BOOLEAN,
    message         VARCHAR(200),
    new_version     INT,
    new_balance     NUMERIC(12,2)
) AS $$
DECLARE
    v_rows_updated  INT;
    v_new_version   INT;
    v_new_balance   NUMERIC(12,2);
BEGIN
    -- Conditional update - sirf tabhi update karo jab version match kare
    UPDATE Customers
    SET available_credit = available_credit + p_credit_delta,
        version = version + 1
    WHERE customer_id = p_customer_id
      AND version = p_expected_version
      AND (available_credit + p_credit_delta) >= 0  -- Credit negative nahi ho sakta
    RETURNING version, available_credit
    INTO v_new_version, v_new_balance;

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;

    IF v_rows_updated = 0 THEN
        -- Version mismatch - concurrent update tha, caller retry karega
        RETURN QUERY SELECT
            FALSE,
            ('Version conflict on customer ' || p_customer_id || '. Retry required.')::VARCHAR(200),
            NULL::INT,
            NULL::NUMERIC(12,2);
        RETURN;
    END IF;

    RETURN QUERY SELECT TRUE, ('Credit updated: ' || p_operation)::VARCHAR(200), v_new_version, v_new_balance;
END;
$$ LANGUAGE plpgsql
SET search_path = novamart, pg_temp;  -- callers need not set search_path

-- =============================================================
-- PART 5: Deadlock Monitoring View
-- Ops team ke liye - deadlock frequency track karo
-- Roman Urdu Comment: Ye view dikhata hai kitne deadlocks ho
--   rahe hain - taake ops team monitor kar sake
-- =============================================================

CREATE OR REPLACE VIEW v_lock_monitoring AS
SELECT
    pg_stat_activity.pid,
    pg_stat_activity.query_start,
    EXTRACT(EPOCH FROM (NOW() - pg_stat_activity.query_start))::INT AS wait_seconds,
    pg_stat_activity.state,
    pg_stat_activity.wait_event_type,
    pg_stat_activity.wait_event,
    SUBSTRING(pg_stat_activity.query, 1, 100) AS query_snippet,
    pg_class.relname AS locked_table
FROM pg_stat_activity
LEFT JOIN pg_locks ON pg_locks.pid = pg_stat_activity.pid
LEFT JOIN pg_class ON pg_class.oid = pg_locks.relation
WHERE pg_stat_activity.state != 'idle'
  AND pg_stat_activity.wait_event_type = 'Lock'
ORDER BY wait_seconds DESC;

COMMENT ON VIEW v_lock_monitoring IS
'Real-time view of currently blocked queries. Check this during deadlock storms.
If rows > 5, it means deadlock-retry amplification is happening - restart connection pool.';

-- =============================================================
-- PART 6: Transaction isolation for Inventory reads
-- ALTER default for specific tables where phantom reads matter
-- =============================================================

-- Note: PostgreSQL mein table-level isolation change nahi hoti
-- Application code mein BEGIN ISOLATION LEVEL READ COMMITTED use karo
-- (Default hai, but explicit hona better hai)

-- Advisory lock convention for multi-row operations
-- Product + Store combination ke liye consistent lock key
CREATE OR REPLACE FUNCTION fn_inventory_advisory_lock(
    p_product_id INT,
    p_store_id INT
)
RETURNS BIGINT AS $$
BEGIN
    -- Deterministic lock key from product + store
    -- (product_id * 100000 + store_id) ensures unique key
    RETURN (p_product_id::BIGINT * 100000 + p_store_id::BIGINT);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- =============================================================
-- VERIFICATION
-- =============================================================

-- Check version column added
SELECT column_name, data_type, column_default
FROM information_schema.columns
WHERE table_name = 'customers'
AND column_name IN ('version', 'last_credit_update');

-- Test safe inventory checkout function exists
SELECT routine_name, routine_type
FROM information_schema.routines
WHERE routine_name IN ('fn_safe_inventory_checkout', 'fn_safe_credit_update', 'fn_inventory_advisory_lock')
AND routine_schema = 'novamart';

DO $$
BEGIN
    RAISE NOTICE '=== MIGRATION 02 COMPLETE ===';
    RAISE NOTICE 'Concurrency Fix 1: version column added to Customers for OCC on credit updates';
    RAISE NOTICE 'Concurrency Fix 2: fn_safe_inventory_checkout enforces lock ordering';
    RAISE NOTICE 'Concurrency Fix 3: fn_safe_credit_update prevents lost updates in NovaPay';
    RAISE NOTICE 'Concurrency Fix 4: Lock order documented in table comments';
    RAISE NOTICE 'REMINDER: Node.js middleware must also be updated - see src/middleware/';
END $$;
