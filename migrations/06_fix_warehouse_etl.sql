-- =============================================================
-- NovaMart Group: Migration 06 - Data Warehouse ETL Fix
-- File: migrations/06_fix_warehouse_etl.sql
-- Platform: MS SQL Server 2022 (T-SQL)
-- Addresses 6 warehouse errors identified by external auditor:
--   1. Revenue overstated 8.4% (refunds/cancellations excluded)
--   2. Geographic attribution wrong (Type 1 SCD overwrites history)
--   3. Tax filing uses order_date not payment_received_date
--   4. Basket size understated 34% (fragmented POS transactions)
--   5. Inventory turnover understated 40% (2AM max snapshot)
--   6. NovaPay default rate wrong (7.8% reported vs 3.2% actual)
-- Roman Urdu Comment: Warehouse mein 6 galat calculations thi
--   board ghalat numbers pe decisions le raha tha - ye fix karo
-- =============================================================

USE NovaMartDW;
GO

-- =============================================================
-- FIX 1: Revenue Calculation - Include Refunds, Cancellations,
--         and Promotional Discounts
-- Masla: ETL sirf OrderItems.unit_price * qty sum karta tha
--        Refunds table ko join nahi karta tha
--        Cancelled orders counted as revenue (1-3 day lag)
--        Promotions table se discounts apply nahi hoti thi
-- Roman Urdu Comment: Revenue 8.4% zyada dikha raha tha -
--   board ne ghalat numbers pe 3 nayi stores approve ki thi
-- =============================================================

-- Drop old incorrect procedure
IF OBJECT_ID('dbo.usp_LoadSalesFact_BROKEN', 'P') IS NOT NULL
    DROP PROCEDURE dbo.usp_LoadSalesFact_BROKEN;
GO

-- New correct ETL procedure
CREATE OR ALTER PROCEDURE dbo.usp_LoadSalesFact
    @load_date DATE = NULL  -- NULL means load yesterday
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @target_date DATE = ISNULL(@load_date, CAST(GETDATE()-1 AS DATE));

    BEGIN TRANSACTION;

    -- Pehle agar pehle se loaded hai toh delete karo (idempotent)
    DELETE FROM dbo.Sales_Fact
    WHERE order_date_key = CONVERT(INT, CONVERT(VARCHAR, @target_date, 112));

    -- Correct revenue calculation with all adjustments
    INSERT INTO dbo.Sales_Fact (
        order_id,
        order_date_key,         -- order_date pe join
        ship_date_key,
        payment_date_key,       -- tax filing ke liye - payment_received_date!
        customer_key,
        product_key,
        store_key,
        channel,
        qty,
        unit_price,
        gross_revenue,
        refund_amount,
        promotional_discount,
        cancellation_flag,
        net_revenue             -- Yahi actual revenue hai
    )
    SELECT
        oi.order_id,
        -- Date dimension keys
        CONVERT(INT, CONVERT(VARCHAR, CAST(o.order_date AS DATE), 112))     AS order_date_key,
        ISNULL(CONVERT(INT, CONVERT(VARCHAR, CAST(o.ship_date AS DATE), 112)), 0) AS ship_date_key,
        -- MASLA FIXED: Tax ke liye payment_received_date use karo
        ISNULL(CONVERT(INT, CONVERT(VARCHAR, CAST(o.payment_date AS DATE), 112)), 0) AS payment_date_key,

        c.customer_key,
        p.product_key,
        ISNULL(s.store_key, 0) AS store_key,
        o.channel,
        oi.qty,
        oi.unit_price,
        -- Gross revenue
        (oi.unit_price * oi.qty)                                            AS gross_revenue,
        -- Refund amount (LEFT JOIN - agar refund nahi hai toh 0)
        ISNULL(r.refund_amount, 0)                                          AS refund_amount,
        -- Promotional discount
        ISNULL(
            CASE
                WHEN promo.discount_pct IS NOT NULL
                THEN (oi.unit_price * oi.qty) * (promo.discount_pct / 100.0)
                ELSE promo.discount_amount
            END, 0
        )                                                                    AS promotional_discount,
        -- Cancellation flag - MASLA FIXED: cancelled orders mark karo
        CASE WHEN o.status = 'CANCELLED' THEN 1 ELSE 0 END                 AS cancellation_flag,
        -- Net revenue = gross - refunds - discounts, cancelled = 0
        CASE
            WHEN o.status = 'CANCELLED' THEN 0
            ELSE (oi.unit_price * oi.qty)
                 - ISNULL(r.refund_amount, 0)
                 - ISNULL(
                     CASE
                         WHEN promo.discount_pct IS NOT NULL
                         THEN (oi.unit_price * oi.qty) * (promo.discount_pct / 100.0)
                         ELSE promo.discount_amount
                     END, 0)
        END                                                                  AS net_revenue

    FROM OLTP.novamart.OrderItems oi
    INNER JOIN OLTP.novamart.Orders o ON oi.order_id = o.order_id
    INNER JOIN dbo.Customer_Dim c ON o.customer_id = c.source_customer_id
                                  AND c.is_current = 1  -- SCD2: current record
    INNER JOIN dbo.Product_Dim p ON oi.product_id = p.source_product_id
    LEFT JOIN dbo.Store_Dim s ON o.store_id = s.source_store_id
    -- MASLA FIXED: Refunds join karo
    LEFT JOIN OLTP.novamart.Refunds r ON oi.order_id = r.order_id
    -- MASLA FIXED: Promotions join karo
    LEFT JOIN OLTP.novamart.Promotions promo ON o.promo_id = promo.promo_id

    WHERE CAST(o.order_date AS DATE) = @target_date;

    COMMIT TRANSACTION;

    -- Log karo ke kitna load hua
    INSERT INTO dbo.ETL_Run_Log (run_date, procedure_name, rows_inserted, load_status)
    VALUES (@target_date, 'usp_LoadSalesFact', @@ROWCOUNT, 'SUCCESS');
END;
GO

-- =============================================================
-- FIX 2: Customer_Dim - Type 1 se Type 2 SCD mein convert karo
-- Masla: Type 1 SCD history overwrite karta tha
--        Karachi ka revenue 14% overstated, Peshawar 19% understated
--        Expansion team ne ghalat cities mein stores khole
-- Fix: Type 2 SCD - naya record banao address change pe,
--      effective_from/to dates ke saath
-- Roman Urdu Comment: SCD Type 2 history preserve karta hai
-- =============================================================

-- Customer_Dim mein SCD2 columns add karo
ALTER TABLE dbo.Customer_Dim ADD
    effective_from  DATE,
    effective_to    DATE DEFAULT '9999-12-31',
    is_current      BIT DEFAULT 1;
GO

-- Existing records ke liye defaults set karo
UPDATE dbo.Customer_Dim
SET effective_from = '2023-01-01',  -- migration date
    effective_to = '9999-12-31',
    is_current = 1;
GO

-- SCD2 merge procedure
CREATE OR ALTER PROCEDURE dbo.usp_UpdateCustomerDim
AS
BEGIN
    SET NOCOUNT ON;

    MERGE dbo.Customer_Dim AS target
    USING (
        SELECT
            customer_id     AS source_customer_id,
            name,
            city,
            province,
            credit_score
        FROM OLTP.novamart.Customers
        WHERE is_active = 1
    ) AS source
    ON target.source_customer_id = source.source_customer_id
    AND target.is_current = 1

    -- Address changed - expire old, insert new
    WHEN MATCHED AND (
        target.city != source.city OR
        target.province != source.province
    )
    THEN UPDATE SET
        target.is_current = 0,
        target.effective_to = CAST(GETDATE() AS DATE)

    -- New customers
    WHEN NOT MATCHED THEN
    INSERT (source_customer_id, name, city, province, credit_score, effective_from, effective_to, is_current)
    VALUES (source.source_customer_id, source.name, source.city, source.province, source.credit_score,
            CAST(GETDATE() AS DATE), '9999-12-31', 1);

    -- Insert new version for changed customers
    INSERT INTO dbo.Customer_Dim (source_customer_id, name, city, province, credit_score, effective_from, effective_to, is_current)
    SELECT
        s.customer_id, s.name, s.city, s.province, s.credit_score,
        CAST(GETDATE() AS DATE), '9999-12-31', 1
    FROM OLTP.novamart.Customers s
    INNER JOIN dbo.Customer_Dim t ON s.customer_id = t.source_customer_id
    WHERE t.is_current = 0
      AND t.effective_to = CAST(GETDATE() AS DATE)  -- just expired today
      AND NOT EXISTS (
          SELECT 1 FROM dbo.Customer_Dim
          WHERE source_customer_id = s.customer_id AND is_current = 1
      );
END;
GO

-- =============================================================
-- FIX 3: Tax-correct Revenue View
-- Masla: Tax filing payment_received_date pe honi chahiye
--        order_date pe aggregate karna wrong tax filing
-- Fix: Alag view jo payment_date dimension use kare
-- Roman Urdu Comment: Tax authority ko payment date chahiye
--   order date nahi - ye 48M rupee difference banta hai
-- =============================================================

CREATE OR ALTER VIEW dbo.v_Revenue_For_Tax AS
SELECT
    -- Tax filing ke liye payment date use karo
    td.fiscal_year,
    td.fiscal_quarter,
    td.fiscal_month,
    c.city,
    c.province,
    SUM(sf.net_revenue) AS net_revenue_for_tax,
    SUM(sf.gross_revenue) AS gross_revenue,
    COUNT(DISTINCT sf.order_id) AS order_count
FROM dbo.Sales_Fact sf
INNER JOIN dbo.Time_Dim td ON sf.payment_date_key = td.date_key  -- Payment date!
INNER JOIN dbo.Customer_Dim c ON sf.customer_key = c.customer_key
    AND c.is_current = 1
WHERE sf.cancellation_flag = 0
GROUP BY td.fiscal_year, td.fiscal_quarter, td.fiscal_month, c.city, c.province;
GO

-- =============================================================
-- FIX 4: Basket Size - Fragment aggregation
-- Masla: POS terminal fragmentation - ek visit multiple transactions
-- Fix: Group by customer + store + time window to detect fragments
-- Roman Urdu Comment: Ek customer ki visit 3-4 transactions mein
--   toot jati thi - ab inhe ek basket mein joRo
-- =============================================================

CREATE OR ALTER VIEW dbo.v_Retail_Basket_Size AS
WITH basket_groups AS (
    SELECT
        sf.customer_key,
        sf.store_key,
        CAST(sf.order_date_key AS VARCHAR) AS visit_date,
        -- 30-minute window mein same customer same store = ek visit
        DATEADD(MINUTE, -30, MIN(o.order_date)) AS window_start,
        DATEADD(MINUTE, 30, MAX(o.order_date)) AS window_end,
        SUM(sf.net_revenue) AS basket_total,
        COUNT(DISTINCT sf.order_id) AS fragment_count
    FROM dbo.Sales_Fact sf
    INNER JOIN OLTP.novamart.Orders o ON sf.order_id = o.order_id
    WHERE sf.channel = 'RETAIL'
      AND sf.cancellation_flag = 0
    GROUP BY sf.customer_key, sf.store_key, CAST(sf.order_date_key AS VARCHAR),
             DATEPART(HOUR, o.order_date), DATEPART(MINUTE, o.order_date)/30
)
SELECT
    visit_date,
    store_key,
    AVG(basket_total) AS avg_basket_size,
    SUM(basket_total) AS total_revenue,
    COUNT(*) AS visit_count,
    AVG(fragment_count) AS avg_fragments_per_visit
FROM basket_groups
GROUP BY visit_date, store_key;
GO

-- =============================================================
-- FIX 5: Inventory Turnover - Use proper average not 2AM max
-- Masla: ETL 2AM pe chalta tha - ye maximum inventory tha
--        turnover ratio 40% understated tha
-- Fix: Multiple snapshots se average lo
-- =============================================================

-- Inventory snapshot table banao (hourly snapshots ke saath populate karo)
IF NOT EXISTS (SELECT * FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_NAME = 'Inventory_Snapshots')
BEGIN
    CREATE TABLE dbo.Inventory_Snapshots (
        snapshot_id     BIGINT IDENTITY(1,1) PRIMARY KEY,
        snapshot_time   DATETIME,
        product_id      INT,
        store_id        INT,
        quantity        INT,
        snapshot_date   DATE
    );
END;
GO

-- Correct inventory turnover view using daily average
CREATE OR ALTER VIEW dbo.v_Inventory_Turnover AS
WITH daily_avg_inventory AS (
    SELECT
        product_id,
        store_id,
        snapshot_date,
        AVG(quantity) AS avg_daily_qty,         -- Average, not max!
        MIN(quantity) AS min_daily_qty           -- Minimum for conservative calc
    FROM dbo.Inventory_Snapshots
    GROUP BY product_id, store_id, snapshot_date
)
SELECT
    dai.product_id,
    dai.store_id,
    SUM(sf.qty) AS units_sold,
    AVG(dai.avg_daily_qty) AS avg_inventory,
    CASE WHEN AVG(dai.avg_daily_qty) > 0
         THEN SUM(sf.qty) * 1.0 / AVG(dai.avg_daily_qty)
         ELSE NULL
    END AS inventory_turnover_ratio
FROM daily_avg_inventory dai
LEFT JOIN dbo.Sales_Fact sf ON dai.product_id = sf.product_id
    AND dai.snapshot_date = CAST(sf.order_date_key AS VARCHAR)
GROUP BY dai.product_id, dai.store_id;
GO

-- =============================================================
-- FIX 6: NovaPay Default Rate - Correct Classification
-- Masla: Restructured plans counted as defaulted (wrong!)
--        Reversed installments inflate the rate
--        Actual: 3.2%, Reported: 7.8% (PKR 420M over-provisioned)
-- =============================================================

CREATE OR ALTER VIEW dbo.v_NovaPay_Default_Rate AS
WITH plan_classification AS (
    SELECT
        plan_id,
        customer_id,
        plan_amount,
        status,
        -- Correctly classify each plan
        CASE
            WHEN status = 'DEFAULTED' AND restructure_date IS NULL
                THEN 'GENUINE_DEFAULT'
            WHEN status = 'DEFAULTED' AND restructure_date IS NOT NULL
                THEN 'RESTRUCTURED_ACTIVE'  -- Not actually defaulted!
            WHEN status = 'REVERSED'
                THEN 'REVERSED'             -- Exclude from both
            ELSE 'PERFORMING'
        END AS true_classification
    FROM OLTP.novamart.NovaPay_Plans
    WHERE status NOT IN ('CANCELLED')
)
SELECT
    COUNT(*) AS total_plans,
    SUM(CASE WHEN true_classification = 'GENUINE_DEFAULT' THEN 1 ELSE 0 END) AS genuine_defaults,
    SUM(CASE WHEN true_classification NOT IN ('REVERSED') THEN 1 ELSE 0 END) AS eligible_plans,
    ROUND(
        SUM(CASE WHEN true_classification = 'GENUINE_DEFAULT' THEN 1.0 ELSE 0 END)
        / NULLIF(SUM(CASE WHEN true_classification NOT IN ('REVERSED') THEN 1.0 ELSE 0 END), 0)
        * 100, 2
    ) AS correct_default_rate_pct,  -- Should be ~3.2%
    7.8 AS previously_reported_rate,
    7.8 - ROUND(
        SUM(CASE WHEN true_classification = 'GENUINE_DEFAULT' THEN 1.0 ELSE 0 END)
        / NULLIF(SUM(CASE WHEN true_classification NOT IN ('REVERSED') THEN 1.0 ELSE 0 END), 0)
        * 100, 2
    ) AS rate_overstatement
FROM plan_classification;
GO

PRINT 'Migration 06 Complete: All 6 ETL errors fixed';
PRINT 'Revenue: refunds + cancellations + promos now included';
PRINT 'Geography: SCD Type 2 implemented';
PRINT 'Tax: payment_date view created';
PRINT 'Basket: fragment aggregation added';
PRINT 'Inventory: average snapshot view created';
PRINT 'Default rate: correct classification logic applied';
GO
