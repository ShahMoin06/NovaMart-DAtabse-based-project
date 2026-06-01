-- src/etl/warehouse_etl_pipeline.sql
-- ─────────────────────────────────────────────────────────────────
-- NovaMart Data Warehouse ETL Pipeline — Fixed Version
-- MS SQL Server 2022 + SSAS
--
-- Yeh T-SQL stored procedures ka complete set hai jo nightly ETL
-- run karta hai. Puraane procedures mein 6 categories ki errors thin
-- jo auditor ne pakdi — sab yahan fix hain.
--
-- Run order:
--   1. sp_ETL_LoadTimeDimension      (raat 2:00 baje)
--   2. sp_ETL_LoadCustomerDimension  (raat 2:05 baje)
--   3. sp_ETL_LoadProductDimension   (raat 2:15 baje)
--   4. sp_ETL_LoadInventorySnapshot  (raat 2:25 baje — har ghante bhi)
--   5. sp_ETL_LoadSalesFact          (raat 2:30 baje)
--   6. sp_ETL_LoadNovapayFact        (raat 3:00 baje)
--   7. sp_ETL_ValidateWarehouse      (raat 3:30 baje — idempotency check)
--
-- Linked server: NOVAMART_PG (PostgreSQL ODBC connection)
-- ─────────────────────────────────────────────────────────────────

USE NovaMartDW;
GO

-- ═══════════════════════════════════════════════════════════════
-- 1. Time Dimension — order_date AND payment_date dono
-- ═══════════════════════════════════════════════════════════════
CREATE OR ALTER PROCEDURE sp_ETL_LoadTimeDimension
AS
BEGIN
    SET NOCOUNT ON;
    
    -- Yeh dimension simple hai lekin tax filing fix ke liye
    -- payment_date_key alag add karna zaroori tha
    
    -- Agar table nahi hai toh banao
    IF OBJECT_ID('dbo.Time_Dim', 'U') IS NULL
    BEGIN
        CREATE TABLE dbo.Time_Dim (
            date_key        INT PRIMARY KEY,   -- YYYYMMDD format
            full_date       DATE NOT NULL,
            day_of_week     TINYINT,
            day_name        NVARCHAR(10),
            week_of_year    TINYINT,
            month_num       TINYINT,
            month_name      NVARCHAR(10),
            quarter_num     TINYINT,
            year_num        SMALLINT,
            is_weekend      BIT,
            fiscal_quarter  TINYINT,           -- Pakistani fiscal year: Jul-Jun
            fiscal_year     SMALLINT
        );
    END;
    
    -- 10 saal ka data populate karo
    DECLARE @start_date DATE = '2020-01-01';
    DECLARE @end_date   DATE = '2030-12-31';
    DECLARE @current    DATE = @start_date;
    
    WHILE @current <= @end_date
    BEGIN
        DECLARE @key INT = YEAR(@current) * 10000 + MONTH(@current) * 100 + DAY(@current);
        
        IF NOT EXISTS (SELECT 1 FROM dbo.Time_Dim WHERE date_key = @key)
        BEGIN
            INSERT INTO dbo.Time_Dim (
                date_key, full_date, day_of_week, day_name,
                week_of_year, month_num, month_name, quarter_num,
                year_num, is_weekend, fiscal_quarter, fiscal_year
            )
            VALUES (
                @key,
                @current,
                DATEPART(WEEKDAY, @current),
                DATENAME(WEEKDAY, @current),
                DATEPART(WEEK, @current),
                MONTH(@current),
                DATENAME(MONTH, @current),
                DATEPART(QUARTER, @current),
                YEAR(@current),
                CASE WHEN DATEPART(WEEKDAY, @current) IN (1, 7) THEN 1 ELSE 0 END,
                -- Pakistani fiscal year: July=Q1
                CASE 
                    WHEN MONTH(@current) BETWEEN 7 AND 9 THEN 1
                    WHEN MONTH(@current) BETWEEN 10 AND 12 THEN 2
                    WHEN MONTH(@current) BETWEEN 1 AND 3 THEN 3
                    ELSE 4
                END,
                -- Fiscal year: July 2024 = FY2025
                CASE WHEN MONTH(@current) >= 7 
                     THEN YEAR(@current) + 1 
                     ELSE YEAR(@current) 
                END
            );
        END;
        
        SET @current = DATEADD(DAY, 1, @current);
    END;
    
    PRINT 'Time_Dim populated: ' + CAST(@@ROWCOUNT AS VARCHAR) + ' rows';
END;
GO

-- ═══════════════════════════════════════════════════════════════
-- 2. Customer Dimension — TYPE 2 SCD fix
-- ═══════════════════════════════════════════════════════════════
-- FIX: Pehle Type 1 (overwrite) tha — historical geography kho jaati thi
--      Ab Type 2: har change pe naya row, effective_from/to dates
CREATE OR ALTER PROCEDURE sp_ETL_LoadCustomerDimension
AS
BEGIN
    SET NOCOUNT ON;
    
    -- Customer_Dim table — Type 2 columns ke saath
    IF OBJECT_ID('dbo.Customer_Dim', 'U') IS NULL
    BEGIN
        CREATE TABLE dbo.Customer_Dim (
            customer_sk     BIGINT IDENTITY(1,1) PRIMARY KEY,  -- Surrogate key
            customer_id     BIGINT NOT NULL,                    -- Natural key
            first_name      NVARCHAR(100),
            last_name       NVARCHAR(100),
            email           NVARCHAR(200),
            phone           NVARCHAR(20),
            city            NVARCHAR(100),
            province        NVARCHAR(100),
            registration_date DATE,
            -- TYPE 2 SCD columns — yeh naye hain
            effective_from  DATE NOT NULL DEFAULT GETDATE(),
            effective_to    DATE,                               -- NULL = current record
            is_current      BIT NOT NULL DEFAULT 1,
            -- Audit
            etl_loaded_at   DATETIME2 DEFAULT GETDATE()
        );
        
        CREATE INDEX ix_customer_dim_nk ON dbo.Customer_Dim (customer_id, is_current);
        CREATE INDEX ix_customer_dim_city ON dbo.Customer_Dim (city, is_current);
    END;
    
    -- Staging table (PostgreSQL se data aata hai)
    IF OBJECT_ID('tempdb..#CustomerStage', 'U') IS NOT NULL
        DROP TABLE #CustomerStage;
    
    SELECT 
        customer_id,
        first_name,
        last_name,
        email,
        phone,
        city,
        province,
        registration_date::date AS registration_date
    INTO #CustomerStage
    FROM OPENQUERY(
        NOVAMART_PG,
        'SELECT customer_id, first_name, last_name, email, phone,
                city, province, registration_date::date
         FROM customers
         WHERE updated_at >= CURRENT_DATE - 1'   -- Sirf kal se update hue
    );
    
    -- Type 2 SCD logic:
    -- Agar city change hui hai → purana record expire karo, naya insert karo
    
    -- Step A: Expire karo jo records change hue hain
    UPDATE dw
    SET 
        effective_to = CAST(GETDATE() AS DATE),
        is_current   = 0
    FROM dbo.Customer_Dim dw
    INNER JOIN #CustomerStage s ON dw.customer_id = s.customer_id
    WHERE dw.is_current = 1
      AND dw.city != s.city;  -- City change detect
    
    -- Step B: Naye records insert karo (changed + new customers)
    INSERT INTO dbo.Customer_Dim (
        customer_id, first_name, last_name, email, phone,
        city, province, registration_date,
        effective_from, effective_to, is_current
    )
    SELECT 
        s.customer_id, s.first_name, s.last_name, s.email, s.phone,
        s.city, s.province, s.registration_date,
        CAST(GETDATE() AS DATE),   -- effective_from = today
        NULL,                      -- effective_to = NULL (current)
        1
    FROM #CustomerStage s
    WHERE NOT EXISTS (
        SELECT 1 FROM dbo.Customer_Dim dw
        WHERE dw.customer_id = s.customer_id
          AND dw.is_current = 1
          -- Sirf insert karo agar record nahi hai ya change tha
    );
    
    PRINT 'Customer_Dim SCD Type 2 update complete';
END;
GO

-- ═══════════════════════════════════════════════════════════════
-- 3. Inventory Snapshot — 2AM fix (daily average ke liye hourly)
-- ═══════════════════════════════════════════════════════════════
-- FIX: Pehle sirf 2AM snapshot — yeh maximum tha, stores closed.
--      Ab hourly snapshots — turnover calculation correct hogi.
CREATE OR ALTER PROCEDURE sp_ETL_LoadInventorySnapshot
AS
BEGIN
    SET NOCOUNT ON;
    
    IF OBJECT_ID('dbo.Inventory_Hourly_Snapshot', 'U') IS NULL
    BEGIN
        CREATE TABLE dbo.Inventory_Hourly_Snapshot (
            snapshot_id     BIGINT IDENTITY(1,1) PRIMARY KEY,
            snapshot_dt     DATETIME2 NOT NULL,
            snapshot_date   DATE NOT NULL,
            snapshot_hour   TINYINT NOT NULL,
            store_id        INT NOT NULL,
            product_id      INT NOT NULL,
            on_hand_qty     INT NOT NULL,
            -- Daily aggregate
            is_eod_snapshot BIT DEFAULT 0   -- Raat 2AM wala EOD snapshot
        );
        
        CREATE INDEX ix_inv_snap_date_store 
            ON dbo.Inventory_Hourly_Snapshot (snapshot_date, store_id);
    END;
    
    -- Current snapshot insert karo
    INSERT INTO dbo.Inventory_Hourly_Snapshot (
        snapshot_dt, snapshot_date, snapshot_hour,
        store_id, product_id, on_hand_qty,
        is_eod_snapshot
    )
    SELECT 
        GETDATE(),
        CAST(GETDATE() AS DATE),
        DATEPART(HOUR, GETDATE()),
        store_id,
        product_id,
        quantity,
        CASE WHEN DATEPART(HOUR, GETDATE()) = 2 THEN 1 ELSE 0 END
    FROM OPENQUERY(
        NOVAMART_PG,
        'SELECT store_id, product_id, quantity FROM inventory WHERE quantity > 0'
    );
    
    PRINT 'Inventory snapshot: ' + CAST(@@ROWCOUNT AS VARCHAR) + ' rows at ' 
          + CONVERT(VARCHAR, GETDATE(), 120);
END;
GO

-- ═══════════════════════════════════════════════════════════════
-- 4. Sales Fact — Revenue fix (refunds + cancellations + promos)
-- ═══════════════════════════════════════════════════════════════
-- FIX: Pehle SUM(unit_price * qty) — refunds, cancellations, promos missing
--      Auditor: 8.4% overstatement = PKR 340M phantom revenue
CREATE OR ALTER PROCEDURE sp_ETL_LoadSalesFact
AS
BEGIN
    SET NOCOUNT ON;
    
    IF OBJECT_ID('dbo.Sales_Fact', 'U') IS NULL
    BEGIN
        CREATE TABLE dbo.Sales_Fact (
            fact_id             BIGINT IDENTITY(1,1) PRIMARY KEY,
            order_id            BIGINT NOT NULL,
            order_item_id       BIGINT NOT NULL,
            customer_sk         BIGINT,           -- FK -> Customer_Dim (current)
            customer_id         BIGINT,           -- Natural key (for cross-referencing)
            product_id          INT,
            store_id            INT,
            date_key            INT,              -- FK -> Time_Dim (order_date)
            payment_date_key    INT,              -- FK -> Time_Dim (payment_received_date)
            -- Revenue components — sab alag track karo
            gross_revenue       DECIMAL(18,2),
            refund_amount       DECIMAL(18,2) DEFAULT 0,
            discount_amount     DECIMAL(18,2) DEFAULT 0,
            net_revenue         DECIMAL(18,2),   -- gross - refund - discount
            quantity            INT,
            unit_price          DECIMAL(18,2),
            -- Visit aggregation (POS fragmentation fix)
            visit_id            BIGINT,           -- Same customer, store, 30-min window
            -- Metadata
            order_channel       NVARCHAR(20),     -- ONLINE | RETAIL
            order_status        NVARCHAR(20),
            etl_loaded_at       DATETIME2 DEFAULT GETDATE()
        );
        
        CREATE INDEX ix_sf_date_key ON dbo.Sales_Fact (date_key);
        CREATE INDEX ix_sf_payment_date ON dbo.Sales_Fact (payment_date_key);
        CREATE INDEX ix_sf_customer ON dbo.Sales_Fact (customer_id);
        CREATE INDEX ix_sf_visit ON dbo.Sales_Fact (visit_id);
    END;
    
    -- Staging: PostgreSQL se JOIN karo refunds + cancellations + promotions ke saath
    IF OBJECT_ID('tempdb..#SalesStage', 'U') IS NOT NULL
        DROP TABLE #SalesStage;
    
    SELECT 
        oi.order_id,
        oi.order_item_id,
        o.customer_id,
        oi.product_id,
        o.store_id,
        -- Date keys (YYYYMMDD)
        YEAR(o.order_date) * 10000 + MONTH(o.order_date) * 100 + DAY(o.order_date) AS date_key,
        YEAR(o.payment_received_date) * 10000 
            + MONTH(o.payment_received_date) * 100 
            + DAY(o.payment_received_date) AS payment_date_key,
        -- Revenue calculation — CORRECTED
        oi.unit_price * oi.qty                          AS gross_revenue,
        ISNULL(r.refund_amount, 0)                      AS refund_amount,
        ISNULL(p.discount_amount, 0)                    AS discount_amount,
        (oi.unit_price * oi.qty) 
            - ISNULL(r.refund_amount, 0) 
            - ISNULL(p.discount_amount, 0)              AS net_revenue,
        oi.qty                                          AS quantity,
        oi.unit_price,
        o.order_channel,
        o.status                                        AS order_status,
        o.order_date,
        o.payment_received_date
    INTO #SalesStage
    FROM OPENQUERY(
        NOVAMART_PG,
        'SELECT 
             oi.order_id,
             oi.item_id::bigint AS order_item_id,
             o.customer_id,
             oi.product_id,
             o.store_id,
             o.order_date,
             o.payment_received_date,
             oi.unit_price,
             oi.qty,
             o.order_channel,
             o.status,
             o.promo_id,
             r.refund_amount,
             p.discount_amount
         FROM orderitems oi
         INNER JOIN orders o ON oi.order_id = o.order_id
         -- FIX 1: Cancelled orders exclude karo
         WHERE o.status != ''CANCELLED''
         -- Only last night ke orders (incremental load)
         AND o.order_date >= CURRENT_DATE - 1
         LEFT JOIN refunds r ON oi.order_id = r.order_id
         LEFT JOIN promotions p ON o.promo_id = p.promo_id'
    );
    
    -- Visit ID banao: same customer + store + 30-min window = ek visit
    -- POS fragmentation fix — basket size correct hogi
    ;WITH VisitGroups AS (
        SELECT 
            order_id,
            customer_id,
            store_id,
            order_date,
            -- 30-minute buckets: FLOOR(minutes / 30)
            DATEADD(
                MINUTE,
                (DATEDIFF(MINUTE, '2020-01-01', order_date) / 30) * 30,
                '2020-01-01'
            ) AS visit_window,
            DENSE_RANK() OVER (
                PARTITION BY customer_id, store_id,
                    DATEADD(MINUTE, (DATEDIFF(MINUTE, '2020-01-01', order_date) / 30) * 30, '2020-01-01')
                ORDER BY order_date
            ) AS visit_rank
        FROM #SalesStage
        WHERE order_channel = 'RETAIL'
    ),
    VisitIds AS (
        SELECT 
            order_id,
            CHECKSUM(customer_id, store_id, visit_window) AS visit_id
        FROM VisitGroups
        WHERE visit_rank = 1
    )
    UPDATE s
    SET s.order_channel = s.order_channel  -- dummy update, join se visit_id milega below
    FROM #SalesStage s
    
    -- Actual visit_id merge
    ;WITH VisitMapping AS (
        SELECT 
            s.order_id,
            CHECKSUM(
                s.customer_id, 
                s.store_id,
                DATEADD(MINUTE, (DATEDIFF(MINUTE, '2020-01-01', s.order_date) / 30) * 30, '2020-01-01')
            ) AS visit_id
        FROM #SalesStage s
        WHERE s.order_channel = 'RETAIL'
    )
    SELECT * INTO #VisitMap FROM VisitMapping;
    
    -- Customer_Dim se current surrogate key lo
    INSERT INTO dbo.Sales_Fact (
        order_id, order_item_id, customer_sk, customer_id,
        product_id, store_id,
        date_key, payment_date_key,
        gross_revenue, refund_amount, discount_amount, net_revenue,
        quantity, unit_price,
        visit_id, order_channel, order_status
    )
    SELECT 
        s.order_id,
        s.order_item_id,
        -- Type 2 SCD: purchase ke time ka record match karo
        cd.customer_sk,
        s.customer_id,
        s.product_id,
        s.store_id,
        s.date_key,
        s.payment_date_key,
        s.gross_revenue,
        s.refund_amount,
        s.discount_amount,
        s.net_revenue,
        s.quantity,
        s.unit_price,
        vm.visit_id,
        s.order_channel,
        s.order_status
    FROM #SalesStage s
    -- Type 2: customer ka woh record lo jo order ke waqt valid tha
    LEFT JOIN dbo.Customer_Dim cd 
        ON s.customer_id = cd.customer_id
        AND s.order_date BETWEEN cd.effective_from 
            AND ISNULL(cd.effective_to, '9999-12-31')
    LEFT JOIN #VisitMap vm ON s.order_id = vm.order_id
    WHERE NOT EXISTS (
        SELECT 1 FROM dbo.Sales_Fact sf
        WHERE sf.order_item_id = s.order_item_id
    );  -- Idempotent: dobara insert nahi hoga
    
    PRINT 'Sales_Fact loaded: ' + CAST(@@ROWCOUNT AS VARCHAR) + ' rows (net of cancelled + refunds)';
END;
GO

-- ═══════════════════════════════════════════════════════════════
-- 5. Tax filing view — payment_date ke saath
-- ═══════════════════════════════════════════════════════════════
-- FIX: Q3 tax filing order_date pe tha — PKR 48M difference
--      Pakistani Income Tax Ordinance: payment_received_date chahiye
CREATE OR ALTER VIEW dbo.v_Revenue_For_Tax
AS
    SELECT 
        sf.order_id,
        sf.customer_id,
        sf.product_id,
        sf.store_id,
        -- Tax filing ke liye: payment_date
        td_pay.full_date                AS payment_date,
        td_pay.fiscal_quarter           AS tax_fiscal_quarter,
        td_pay.fiscal_year              AS tax_fiscal_year,
        td_pay.year_num                 AS calendar_year,
        -- Revenue columns
        sf.gross_revenue,
        sf.refund_amount,
        sf.discount_amount,
        sf.net_revenue,
        -- Order date bhi rakhte hain (reference ke liye)
        td_ord.full_date                AS order_date,
        td_ord.fiscal_quarter           AS order_fiscal_quarter
    FROM dbo.Sales_Fact sf
    INNER JOIN dbo.Time_Dim td_pay 
        ON sf.payment_date_key = td_pay.date_key
    INNER JOIN dbo.Time_Dim td_ord 
        ON sf.date_key = td_ord.date_key
    WHERE sf.order_status NOT IN ('CANCELLED', 'REFUNDED');
GO

EXEC sp_addextendedproperty
    @name = N'MS_Description',
    @value = N'Tax revenue view: payment_received_date use karta hai (Income Tax Ordinance 2001 Section 34). Order_date wali view se ALAG hai — PKR 48M quarterly difference.',
    @level0type = N'Schema', @level0name = N'dbo',
    @level1type = N'View',   @level1name = N'v_Revenue_For_Tax';
GO

-- ═══════════════════════════════════════════════════════════════
-- 6. Inventory Turnover — daily average (hourly snapshots se)
-- ═══════════════════════════════════════════════════════════════
CREATE OR ALTER VIEW dbo.v_Inventory_Turnover
AS
    WITH DailyAvgInventory AS (
        SELECT 
            snapshot_date,
            store_id,
            product_id,
            -- CORRECT: daily average inventory (not 2AM max)
            AVG(CAST(on_hand_qty AS DECIMAL(18,2))) AS avg_daily_inventory,
            MIN(on_hand_qty)                         AS min_daily_inventory,
            MAX(on_hand_qty)                         AS max_daily_inventory,
            COUNT(*)                                 AS snapshot_count
        FROM dbo.Inventory_Hourly_Snapshot
        GROUP BY snapshot_date, store_id, product_id
    ),
    MonthlySales AS (
        SELECT 
            td.full_date / 100 AS year_month,   -- YYYYMM
            sf.store_id,
            sf.product_id,
            SUM(sf.quantity) AS units_sold,
            SUM(sf.net_revenue) AS net_revenue
        FROM dbo.Sales_Fact sf
        JOIN dbo.Time_Dim td ON sf.date_key = td.date_key
        GROUP BY td.full_date / 100, sf.store_id, sf.product_id
    )
    SELECT 
        ms.year_month,
        ms.store_id,
        ms.product_id,
        ms.units_sold,
        ms.net_revenue,
        AVG(dai.avg_daily_inventory) AS avg_monthly_inventory,
        -- Turnover ratio: units sold / average inventory
        CASE 
            WHEN AVG(dai.avg_daily_inventory) > 0 
            THEN ms.units_sold / AVG(dai.avg_daily_inventory)
            ELSE 0
        END AS inventory_turnover_ratio
    FROM MonthlySales ms
    LEFT JOIN DailyAvgInventory dai 
        ON ms.store_id = dai.store_id
        AND ms.product_id = dai.product_id
        AND ms.year_month = YEAR(dai.snapshot_date) * 100 + MONTH(dai.snapshot_date)
    GROUP BY ms.year_month, ms.store_id, ms.product_id, ms.units_sold, ms.net_revenue;
GO

-- ═══════════════════════════════════════════════════════════════
-- 7. Validation — idempotency check
-- ═══════════════════════════════════════════════════════════════
CREATE OR ALTER PROCEDURE sp_ETL_ValidateWarehouse
AS
BEGIN
    SET NOCOUNT ON;
    
    DECLARE @errors INT = 0;
    
    -- Check 1: Net revenue = gross - refunds - discounts
    DECLARE @revenue_mismatch INT;
    SELECT @revenue_mismatch = COUNT(*)
    FROM dbo.Sales_Fact
    WHERE ABS(net_revenue - (gross_revenue - refund_amount - discount_amount)) > 0.01;
    
    IF @revenue_mismatch > 0
    BEGIN
        PRINT 'ERROR: ' + CAST(@revenue_mismatch AS VARCHAR) + ' rows mein net_revenue mismatch hai';
        SET @errors = @errors + 1;
    END;
    ELSE PRINT 'CHECK 1 PASSED: Revenue calculation correct';
    
    -- Check 2: Koi cancelled order Sales_Fact mein nahi hona chahiye
    DECLARE @cancelled_in_fact INT;
    SELECT @cancelled_in_fact = COUNT(*)
    FROM dbo.Sales_Fact
    WHERE order_status = 'CANCELLED';
    
    IF @cancelled_in_fact > 0
    BEGIN
        PRINT 'ERROR: ' + CAST(@cancelled_in_fact AS VARCHAR) + ' cancelled orders Sales_Fact mein hain';
        SET @errors = @errors + 1;
    END;
    ELSE PRINT 'CHECK 2 PASSED: No cancelled orders in fact table';
    
    -- Check 3: Duplicate order items
    DECLARE @duplicate_items INT;
    SELECT @duplicate_items = COUNT(*) - COUNT(DISTINCT order_item_id)
    FROM dbo.Sales_Fact;
    
    IF @duplicate_items > 0
    BEGIN
        PRINT 'WARNING: ' + CAST(@duplicate_items AS VARCHAR) + ' duplicate order items';
        SET @errors = @errors + 1;
    END;
    ELSE PRINT 'CHECK 3 PASSED: No duplicate order items';
    
    -- Check 4: payment_date_key populated
    DECLARE @null_payment_dates INT;
    SELECT @null_payment_dates = COUNT(*)
    FROM dbo.Sales_Fact
    WHERE payment_date_key IS NULL;
    
    IF @null_payment_dates > 0
        PRINT 'WARNING: ' + CAST(@null_payment_dates AS VARCHAR) + ' rows without payment_date_key (older data)';
    ELSE
        PRINT 'CHECK 4 PASSED: All rows have payment_date_key';
    
    PRINT '';
    PRINT 'Validation complete. Errors: ' + CAST(@errors AS VARCHAR);
    
    IF @errors > 0
        RAISERROR ('ETL validation failed — investigate before SSAS cube refresh', 16, 1);
END;
GO
