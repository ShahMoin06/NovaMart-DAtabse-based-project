-- =============================================================
-- NovaMart Group: optional scale data for the measured benchmarks
-- File: setup/04_scale_data.sql
--
-- Adds enough synthetic rows for the query plans to matter. Run it after
-- 01-03 and before the migrations. scripts/lab.py does that for you.
--
--   psql -v scale=1 -f setup/04_scale_data.sql      (scale 1 = ~280k rows)
--
-- All generated rows use ids above 1000, so the hand-written rows from
-- 02_broken_state_data.sql are untouched.
-- =============================================================

\if :{?scale}
\else
    \set scale 1
\endif

SET search_path = novamart;

-- Products and their enrichment JSON (product search, problem 2)
INSERT INTO Products (product_id, sku, product_type, name, price, category_id, supplier_id)
SELECT 1000 + g,
       'SKU-' || g,
       (ARRAY['PHYSICAL', 'DIGITAL', 'FINANCIAL', 'LOGISTICS'])[1 + g % 4],
       'Product ' || g,
       100 + (g % 5000),
       1 + g % 10,
       1 + g % 5
FROM generate_series(1, 20000 * :scale) AS g;

INSERT INTO product_enrichment (product_id, attributes)
SELECT 1000 + g,
       jsonb_build_object(
           'brand', 'brand_' || (g % 300),
           'color', (ARRAY['red', 'blue', 'black', 'white', 'green', 'grey', 'gold'])[1 + g % 7],
           'warranty_months', (g % 4) * 6,
           'tags', jsonb_build_array('tag_' || (g % 50), 'tag_' || (g % 13)))
FROM generate_series(1, 20000 * :scale) AS g;

-- Inventory for three stores (the three UNION ALL views, problem 2)
INSERT INTO Inventory_Base (product_id, store_id, quantity, reserved_qty)
SELECT 1000 + g, s, (g * s) % 200, 0
FROM generate_series(1, 20000 * :scale) AS g
CROSS JOIN generate_series(1, 3) AS s;

-- Employees: an 8-way management tree (the payroll recursive CTE)
INSERT INTO Employees (employee_id, name, role, manager_id, store_id, is_active)
SELECT 1000 + g,
       'Employee ' || g,
       CASE WHEN g = 1 THEN 'CEO' ELSE 'Staff' END,
       CASE WHEN g = 1 THEN NULL ELSE 1000 + (g - 2) / 8 + 1 END,
       1 + g % 134,
       TRUE
FROM generate_series(1, 20000 * :scale) AS g;

-- Customers and their order history (the customer-service batch)
INSERT INTO Customers (customer_id, name, email, city, available_credit)
SELECT 1000 + g, 'Customer ' || g, 'c' || g || '@example.com',
       (ARRAY['Lahore', 'Karachi', 'Islamabad', 'Peshawar'])[1 + g % 4], 20000
FROM generate_series(1, 5000 * :scale) AS g;

INSERT INTO Orders (order_id, customer_id, order_date, status, total_amount, channel)
SELECT 1000 + g,
       1001 + (g * 7919) % (5000 * :scale),
       NOW() - (g % 720) * INTERVAL '1 hour',
       (ARRAY['COMPLETED', 'PENDING', 'CANCELLED'])[1 + g % 3],
       500 + g % 9000,
       (ARRAY['ONLINE', 'RETAIL'])[1 + g % 2]
FROM generate_series(1, 100000 * :scale) AS g;

INSERT INTO OrderItems (order_id, product_id, qty, unit_price)
SELECT 1000 + g, 1001 + g % (20000 * :scale), 1 + g % 3, 100 + g % 900
FROM generate_series(1, 100000 * :scale) AS g;
