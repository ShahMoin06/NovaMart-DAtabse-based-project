-- =============================================================
-- NovaMart Group: Broken State Setup Script
-- File: setup/01_broken_state_schema.sql
-- Purpose: Recreate the exact broken schema so evaluator can
--          verify what was wrong before our fixes were applied.
-- Roman Urdu Comment: Ye script purani broken state banati hai
--   taake evaluator dekh sake ke humne kia diagnose kia tha
-- =============================================================

-- agar pehle se kuch hai toh saaf karo
DROP SCHEMA IF EXISTS novamart CASCADE;
CREATE SCHEMA novamart;
SET search_path = novamart;

-- =============================================================
-- BROKEN TABLE 1: Products
-- Masla: 47 columns, 39 nullable, 4 alag entity types ek table mein
-- Autovacuum band hai is table par
-- Statistics 6 mahine purani hain
-- =============================================================
CREATE TABLE Products (
    product_id          SERIAL PRIMARY KEY,
    sku                 VARCHAR(100),
    product_type        VARCHAR(20), -- 'PHYSICAL','DIGITAL','FINANCIAL','LOGISTICS'
    name                VARCHAR(500),
    description         VARCHAR(2000), -- MASLA: 3 alag formats - text, key-value, JSON string
    price               NUMERIC(12,2),
    weight_kg           NUMERIC(8,3),   -- digital products ke liye null hona chahiye tha
    category_id         INT,
    supplier_id         INT,
    brand               VARCHAR(200),
    color               VARCHAR(100),
    size                VARCHAR(50),
    material            VARCHAR(200),
    warranty_months     INT,
    is_fragile          BOOLEAN,
    -- digital goods columns
    license_key         VARCHAR(500),
    download_url        VARCHAR(1000),
    expiry_date         DATE,
    platform_support    VARCHAR(200),
    -- financial product columns
    interest_rate       NUMERIC(5,2),
    tenure_months       INT,
    min_amount          NUMERIC(12,2),
    max_amount          NUMERIC(12,2),
    credit_score_req    INT,
    -- logistics columns
    service_zone        VARCHAR(200),
    sla_hours           INT,
    vehicle_type        VARCHAR(100),
    -- shared but mostly null
    tax_category        VARCHAR(50),
    hsn_code            VARCHAR(20),
    customs_duty_pct    NUMERIC(5,2),
    created_at          TIMESTAMP DEFAULT NOW(),
    updated_at          TIMESTAMP DEFAULT NOW(),
    is_active           BOOLEAN DEFAULT TRUE,
    store_visibility    JSONB,
    tags                TEXT[],
    search_vector       TSVECTOR,
    -- 12 more nullable columns added during migration
    col_spare_1         VARCHAR(200),
    col_spare_2         VARCHAR(200),
    col_spare_3         VARCHAR(200),
    col_spare_4         NUMERIC(12,2),
    col_spare_5         NUMERIC(12,2),
    col_spare_6         INT,
    col_spare_7         BOOLEAN,
    col_spare_8         DATE,
    col_spare_9         TEXT,
    col_spare_10        VARCHAR(500),
    col_spare_11        TEXT,
    col_spare_12        JSONB
);

-- BROKEN: Default GIN index with wrong operator class for containment queries
-- 72% queries use @> but jsonb_path_ops nahi lagai
CREATE TABLE product_enrichment (
    enrichment_id   SERIAL PRIMARY KEY,
    product_id      INT REFERENCES Products(product_id),
    attributes      JSONB  -- MASLA: 4 teams ne alag alag structure mein data dala
);
-- Yahan BROKEN index hai - jsonb_ops hai, jsonb_path_ops nahi
CREATE INDEX idx_product_enrichment_gin_BROKEN
    ON product_enrichment USING GIN (attributes);

-- =============================================================
-- BROKEN TABLE 2: Customers
-- Masla 1: profile_data VARCHAR hai, JSONB nahi
-- Masla 2: card_last_sixteen mein full PAN stored hai (security breach!)
-- Masla 3: 23% rows mein malformed JSON hai
-- =============================================================
CREATE TABLE Customers (
    customer_id         SERIAL PRIMARY KEY,
    name                VARCHAR(200),
    email               VARCHAR(200),
    phone               VARCHAR(20),
    cnic                VARCHAR(15),
    city                VARCHAR(100),
    province            VARCHAR(100),
    registered_at       TIMESTAMP DEFAULT NOW(),
    -- MASLA: VARCHAR hai, JSONB nahi; truncation se malformed JSON
    profile_data        VARCHAR(8000),
    -- BARI GALTI: full 16-digit PAN store hai naam misleading hai
    card_last_sixteen   VARCHAR(16),
    loyalty_points      INT DEFAULT 0,
    credit_score        INT,
    available_credit    NUMERIC(12,2) DEFAULT 0,
    is_active           BOOLEAN DEFAULT TRUE
);

-- No index on city, phone - cross-node queries slow honge
-- MASLA: Alphabetical fragmentation A-M / N-Z is meaningless

-- =============================================================
-- BROKEN TABLE 3: Employees
-- Masla: manager_id par koi index nahi
-- Recursive CTE puri 180k rows scan karta hai har baar
-- =============================================================
CREATE TABLE Employees (
    employee_id     SERIAL PRIMARY KEY,
    name            VARCHAR(200),
    role            VARCHAR(100),
    -- MASLA: No index yahan - har recursive query 180k rows scan kare
    manager_id      INT REFERENCES Employees(employee_id),
    store_id        INT,
    department      VARCHAR(100),
    salary          NUMERIC(10,2),
    hire_date       DATE,
    is_active       BOOLEAN DEFAULT TRUE
);
-- Index banaya nahi tha - yahi problem thi
-- CREATE INDEX idx_employees_manager_id ON Employees(manager_id);  <-- missing!

-- =============================================================
-- BROKEN TABLE 4: Inventory
-- Masla: 134 UNION ALL views hain, native partitioning nahi
-- Planner inhe partition nahi samajhta, full scan karta hai
-- =============================================================
CREATE TABLE Inventory_Base (
    inventory_id    SERIAL PRIMARY KEY,
    product_id      INT REFERENCES Products(product_id),
    store_id        INT,
    quantity        INT DEFAULT 0,
    reserved_qty    INT DEFAULT 0,
    last_updated    TIMESTAMP DEFAULT NOW()
);

-- BROKEN: 134 alag views - ek ek store ke liye
-- Hum sirf 3 example mein dikhate hain, asal mein 134 thi
CREATE OR REPLACE VIEW Inventory_Store_1 AS
    SELECT * FROM Inventory_Base WHERE store_id = 1;
CREATE OR REPLACE VIEW Inventory_Store_2 AS
    SELECT * FROM Inventory_Base WHERE store_id = 2;
CREATE OR REPLACE VIEW Inventory_Store_3 AS
    SELECT * FROM Inventory_Base WHERE store_id = 3;
-- ... 131 aur views is pattern ke saath

-- Ye UNION ALL view planner ko confuse karta tha
CREATE OR REPLACE VIEW Inventory AS
    SELECT * FROM Inventory_Store_1
    UNION ALL
    SELECT * FROM Inventory_Store_2
    UNION ALL
    SELECT * FROM Inventory_Store_3;

-- =============================================================
-- BROKEN TABLE 5: Orders aur OrderItems
-- Masla: No isolation, last-writer-wins, autovacuum off
-- =============================================================
CREATE TABLE Orders (
    order_id        SERIAL PRIMARY KEY,
    customer_id     INT REFERENCES Customers(customer_id),
    order_date      TIMESTAMP DEFAULT NOW(),
    ship_date       TIMESTAMP,
    payment_date    TIMESTAMP,
    status          VARCHAR(30) DEFAULT 'PENDING',
    total_amount    NUMERIC(12,2),
    channel         VARCHAR(20), -- 'ONLINE' or 'RETAIL'
    store_id        INT,
    promo_id        INT
);

CREATE TABLE OrderItems (
    item_id         SERIAL PRIMARY KEY,
    order_id        INT REFERENCES Orders(order_id),
    product_id      INT REFERENCES Products(product_id),
    qty             INT,
    unit_price      NUMERIC(10,2),
    discount        NUMERIC(10,2) DEFAULT 0
);

-- =============================================================
-- BROKEN TABLE 6: NovaPay_Plans
-- Masla: 11 foreign keys disabled, orphan records, silent failures
-- =============================================================
CREATE TABLE NovaPay_Plans (
    plan_id         SERIAL PRIMARY KEY,
    customer_id     INT,   -- FK disabled! orphan records hongay
    order_id        INT,   -- FK disabled!
    product_id      INT,   -- FK disabled!
    plan_amount     NUMERIC(12,2),
    monthly_payment NUMERIC(10,2),
    tenure_months   INT,
    interest_rate   NUMERIC(5,2),
    status          VARCHAR(30) DEFAULT 'ACTIVE',
    created_at      TIMESTAMP DEFAULT NOW(),
    -- 20 aur foreign key columns - sab disabled
    fk_col_1 INT, fk_col_2 INT, fk_col_3 INT, fk_col_4 INT,
    fk_col_5 INT, fk_col_6 INT, fk_col_7 INT, fk_col_8 INT
    -- Note: FK constraints intentionally NOT added here to show broken state
);

-- =============================================================
-- BROKEN: Refunds table - ETL isko join nahi karta tha
-- =============================================================
CREATE TABLE Refunds (
    refund_id       SERIAL PRIMARY KEY,
    order_id        INT REFERENCES Orders(order_id),
    refund_amount   NUMERIC(12,2),
    refund_date     TIMESTAMP DEFAULT NOW(),
    reason          VARCHAR(500)
);

-- Reviews: migration 01 pre-aggregates these into mv_product_avg_rating
CREATE TABLE Reviews (
    review_id       SERIAL PRIMARY KEY,
    product_id      INT REFERENCES Products(product_id),
    customer_id     INT,
    rating          SMALLINT CHECK (rating BETWEEN 1 AND 5),
    created_at      TIMESTAMP DEFAULT NOW()
);

CREATE TABLE Promotions (
    promo_id        SERIAL PRIMARY KEY,
    code            VARCHAR(50),
    discount_amount NUMERIC(10,2),
    discount_pct    NUMERIC(5,2),
    valid_from      DATE,
    valid_to        DATE
);

CREATE TABLE Suppliers (
    supplier_id     SERIAL PRIMARY KEY,
    name            VARCHAR(200),
    city            VARCHAR(100)
);

CREATE TABLE Categories (
    category_id     SERIAL PRIMARY KEY,
    name            VARCHAR(200),
    parent_id       INT REFERENCES Categories(category_id)
);

-- =============================================================
-- BROKEN PostgreSQL Config simulation comments
-- Ye actual postgresql.conf values hain jo galat thi
-- =============================================================
-- shared_buffers = 128MB          (128GB RAM wale server par! hona chahiye tha 32GB)
-- effective_cache_size = 4GB      (hona chahiye tha 96GB)
-- work_mem = 4MB                  (hash join 2.4GB disk par spill karta tha)
-- max_connections = 100           (750 connections demand tha - pool exhaustion)
-- wal_level = minimal             (PITR impossible tha, replication bhi nahi)
-- checkpoint_completion_target = 0.5  (0.9 hona chahiye tha)
-- checkpoint_timeout = 30min
-- autovacuum = ON globally BUT disabled on 4 biggest tables manually

-- Autovacuum ko 4 main tables par band kiya gaya tha:
-- ALTER TABLE Products SET (autovacuum_enabled = false);    -- BROKEN
-- ALTER TABLE Orders SET (autovacuum_enabled = false);      -- BROKEN
-- ALTER TABLE OrderItems SET (autovacuum_enabled = false);  -- BROKEN
-- ALTER TABLE Customers SET (autovacuum_enabled = false);   -- BROKEN

ALTER TABLE Products SET (autovacuum_enabled = false);
ALTER TABLE Orders SET (autovacuum_enabled = false);
ALTER TABLE OrderItems SET (autovacuum_enabled = false);
ALTER TABLE Customers SET (autovacuum_enabled = false);

-- Security failures simulation:
-- /etc/novamart/db.conf mein plaintext password tha
-- novamart_app user SUPERUSER tha
-- ssl = prefer (require nahi)
-- pg_audit installed but never configured
-- card_last_sixteen mein full PAN stored

COMMENT ON TABLE Products IS 'BROKEN_STATE: autovacuum=off, stale stats, 4 entity types mixed, 134 UNION ALL views';
COMMENT ON TABLE Customers IS 'BROKEN_STATE: VARCHAR profile_data with malformed JSON, full PAN in card_last_sixteen';
COMMENT ON TABLE Employees IS 'BROKEN_STATE: No index on manager_id - recursive CTE scans 180k rows 8 levels deep';
COMMENT ON TABLE NovaPay_Plans IS 'BROKEN_STATE: 11 FK constraints disabled, ~340k orphan rows';
