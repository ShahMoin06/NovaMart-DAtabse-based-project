-- =============================================================
-- NovaMart Group: Broken State Sample Data
-- File: setup/02_broken_state_data.sql
-- Purpose: Insert representative sample data that reproduces
--          all the failure modes documented in the case study.
-- Roman Urdu Comment: Ye data deliberately broken hai -
--   phantom inventory, orphan plans, malformed JSON, all issues
-- =============================================================

SET search_path = novamart;

-- =============================================================
-- Categories (seedhey data, koi masla nahi)
-- =============================================================
INSERT INTO Categories (category_id, name, parent_id) VALUES
(1, 'Electronics', NULL),
(2, 'Televisions', 1),
(3, 'Apparel', NULL),
(4, 'Groceries', NULL),
(5, 'Digital Goods', NULL),
(6, 'Financial Products', NULL),
(7, 'Logistics Services', NULL);

-- =============================================================
-- Suppliers
-- =============================================================
INSERT INTO Suppliers (supplier_id, name, city) VALUES
(1, 'TechDistributors Pvt Ltd', 'Karachi'),
(2, 'FashionWholesale Co', 'Lahore'),
(3, 'GroceryChain Suppliers', 'Islamabad');

-- =============================================================
-- Products - DELIBERATELY BROKEN
-- Masla 1: 4 entity types ek table mein (physical, digital, financial, logistics)
-- Masla 2: description column mein 3 alag formats
-- Masla 3: weight_kg financial product mein stored (galti se)
-- =============================================================
INSERT INTO Products (product_id, sku, product_type, name, description, price, weight_kg, category_id, supplier_id)
VALUES
-- Physical product - description mein normal text
(1, 'ELEC-TV-001', 'PHYSICAL', 'Samsung 55 inch 4K TV',
 'A stunning 4K UHD television with HDR support and smart features built in.',
 85000.00, 18.5, 2, 1),

-- Physical product - description mein plain text
(2, 'ELEC-TV-002', 'PHYSICAL', 'LG 43 inch FHD TV',
 'Full HD display with LG WebOS smart platform. Multiple HDMI ports.',
 45000.00, 9.2, 2, 1),

-- Digital product - description mein ad-hoc key=value format (purani migration style)
(3, 'DIG-SUB-001', 'DIGITAL', 'Netflix 1 Month Subscription',
 'platform=Netflix|duration=30days|screens=4|quality=4K|type=subscription',
 1200.00, NULL, 5, NULL),

-- Financial product - description mein SQL-escaped JSON (half-migrated)
(4, 'FIN-PLAN-001', 'FINANCIAL', '12 Month Easy Installment Plan',
 '{\"tenure\":12,\"rate\":18.5,\"min_credit\":650,\"type\":\"installment\"}',
 0.00, 0.5,  -- MASLA: weight_kg financial product mein - ye galti hai
 6, NULL),

-- Logistics product
(5, 'LOG-DEL-001', 'LOGISTICS', 'Same Day Delivery Slot',
 'Express delivery within Islamabad and Rawalpindi zones only.',
 299.00, NULL, 7, NULL);

-- product_enrichment - DELIBERATELY INCONSISTENT screen_size representations
-- Masla: 7 alag formats ek hi attribute ke liye (television category)
INSERT INTO product_enrichment (product_id, attributes) VALUES
(1, '{"screen_size": 55, "resolution": "4K", "brand": "Samsung"}'),
(1, '{"screen_size": "55", "hdmi_ports": 3}'),   -- string vs number
(2, '{"screen_size": "43 inches", "refresh_rate": 60}'),  -- unit included
(2, '{"screen_size": {"size": 43, "unit": "inches"}, "smart": true}'),  -- nested object
(2, '{"screen_size": [43], "panel_type": "IPS"}'),  -- array
(2, '{"screen_size": null, "display_size": 43}'),   -- null + wrong key name
(1, '{"display_size": 55, "hdr": "HDR10+"}');        -- different key name

-- =============================================================
-- Customers - DELIBERATELY BROKEN
-- Masla 1: profile_data VARCHAR mein malformed JSON (truncated)
-- Masla 2: card_last_sixteen mein full 16-digit PAN (security!)
-- =============================================================
INSERT INTO Customers (customer_id, name, email, phone, city, profile_data, card_last_sixteen, available_credit) VALUES
-- Customer with valid nested JSON address
(1, 'Ahmed Khan', 'ahmed@example.com', '0300-1234567', 'Islamabad',
 '{"address": {"district": "F-7", "province": "ICT"}, "loyalty_tier": "Gold"}',
 NULL, 50000.00),

-- Customer with flat address (inconsistent structure)
(2, 'Sara Ali', 'sara@example.com', '0321-9876543', 'Lahore',
 '{"city": "Lahore", "area": "DHA Phase 5", "loyalty_tier": "Silver"}',
 NULL, 30000.00),

-- Customer with FULL PAN stored - ye major security breach hai
(3, 'Bilal Hussain', 'bilal@example.com', '0333-1111222', 'Karachi',
 '{"address": [{"type": "home", "city": "Karachi"}, {"type": "office", "city": "Karachi"}]}',
 '4532015112830366',  -- MASLA: Full PAN yahan stored hai!
 25000.00),

-- Customer with TRUNCATED/malformed JSON (bulk import truncation)
(4, 'Zara Malik', 'zara@example.com', '0345-5555666', 'Peshawar',
 '{"address": {"district": "Hayatabad", "province": "KPK", "preferences": {"newsletter": tru',
 -- MASLA: JSON truncated at 8000 char limit - closing brackets missing
 '5425233430109903',  -- Another full PAN
 15000.00),

-- Customer with marketing prefs instead of address (wrong structure)
(5, 'Usman Raza', 'usman@example.com', '0312-7777888', 'Multan',
 '{"sms_opt_in": true, "email_opt_in": false, "promo_channel": "whatsapp"}',
 NULL, 40000.00);

-- =============================================================
-- Employees - BROKEN hierarchy (no index on manager_id)
-- 6-tier hierarchy to simulate the recursive CTE problem
-- =============================================================
INSERT INTO Employees (employee_id, name, role, manager_id, store_id) VALUES
(1, 'Imran Qureshi', 'CEO', NULL, NULL),
(2, 'Nadia Sheikh', 'Regional Director North', 1, NULL),
(3, 'Farhan Baig', 'Area Manager Islamabad', 2, NULL),
(4, 'Hira Javed', 'Store Manager F-7', 3, 1),
(5, 'Kamran Niazi', 'Department Lead Electronics', 4, 1),
(6, 'Sana Tariq', 'Floor Staff', 5, 1),
-- More staff for store 1
(7, 'Ali Hassan', 'Floor Staff', 5, 1),
(8, 'Rabia Khan', 'Department Lead Apparel', 4, 1),
(9, 'Omar Farooq', 'Floor Staff', 8, 1),
(10, 'Meera Bano', 'Regional Director South', 1, NULL);
-- Note: 180,000 rows wala problem yahan simulate nahi ho sakta
-- but recursive query ka structure same hai

-- =============================================================
-- Inventory - Base table (before partitioning fix)
-- =============================================================
INSERT INTO Inventory_Base (product_id, store_id, quantity, reserved_qty) VALUES
(1, 1, 5, 0),
(1, 2, 3, 0),
(2, 1, 10, 0),
(2, 3, 7, 0),
(3, 1, 999, 0),  -- digital product - unlimited
(4, 1, 999, 0),  -- financial product
(5, 1, 50, 0);

-- =============================================================
-- Orders aur OrderItems
-- =============================================================
INSERT INTO Orders (order_id, customer_id, order_date, status, total_amount, channel) VALUES
(1, 1, NOW() - INTERVAL '5 days', 'COMPLETED', 85000.00, 'ONLINE'),
(2, 2, NOW() - INTERVAL '3 days', 'COMPLETED', 45000.00, 'ONLINE'),
(3, 3, NOW() - INTERVAL '1 day', 'CANCELLED', 1200.00, 'ONLINE'),  -- CANCELLED but ETL counted it!
(4, 4, NOW() - INTERVAL '2 days', 'PENDING', 85000.00, 'RETAIL'),
(5, 5, NOW() - INTERVAL '4 days', 'COMPLETED', 46200.00, 'ONLINE');

INSERT INTO OrderItems (order_id, product_id, qty, unit_price) VALUES
(1, 1, 1, 85000.00),
(2, 2, 1, 45000.00),
(3, 3, 1, 1200.00),   -- cancelled order item
(4, 1, 1, 85000.00),
(5, 2, 1, 45000.00),
(5, 3, 1, 1200.00);

-- =============================================================
-- Refunds - ETL isko ignore karta tha
-- =============================================================
INSERT INTO Refunds (order_id, refund_amount, refund_date, reason) VALUES
(1, 5000.00, NOW() - INTERVAL '4 days', 'Customer requested partial refund'),
(2, 45000.00, NOW() - INTERVAL '2 days', 'Product defective - full refund');

-- Reviews
INSERT INTO Reviews (product_id, customer_id, rating, created_at) VALUES
(1, 1, 5, NOW() - INTERVAL '4 days'),
(1, 4, 4, NOW() - INTERVAL '1 day'),
(2, 2, 2, NOW() - INTERVAL '2 days'),
(2, 5, 4, NOW() - INTERVAL '3 days');

-- Promotions
INSERT INTO Promotions (promo_id, code, discount_amount, valid_from, valid_to) VALUES
(1, 'SUMMER10', 500.00, '2026-01-01', '2026-12-31');

-- =============================================================
-- NovaPay_Plans - ORPHAN RECORDS (broken FK)
-- Masla: customer_id 999 exist nahi karta - orphan plan!
-- =============================================================
INSERT INTO NovaPay_Plans (plan_id, customer_id, order_id, product_id, plan_amount, monthly_payment, tenure_months, status)
VALUES
(1, 1, 5, 2, 45000.00, 4000.00, 12, 'ACTIVE'),   -- valid plan
(2, 2, 4, 1, 85000.00, 7500.00, 12, 'ACTIVE'),   -- valid plan
-- Orphan plans - customer already deleted from DB
(3, 999, NULL, NULL, 15000.00, 1500.00, 12, 'ACTIVE'),   -- ORPHAN! customer 999 nahi hai
(4, 998, NULL, NULL, 22000.00, 2000.00, 12, 'ACTIVE'),   -- ORPHAN!
(5, 997, NULL, NULL, 8000.00, 750.00, 12, 'ACTIVE');     -- ORPHAN! real financial obligation

-- Verify broken state
DO $$
BEGIN
    RAISE NOTICE '=== BROKEN STATE VERIFICATION ===';
    RAISE NOTICE 'Products with autovacuum disabled: check pg_class';
    RAISE NOTICE 'Orphan NovaPay plans: %', (SELECT COUNT(*) FROM NovaPay_Plans WHERE customer_id NOT IN (SELECT customer_id FROM Customers));
    RAISE NOTICE 'Customers with full PAN stored: %', (SELECT COUNT(*) FROM Customers WHERE card_last_sixteen IS NOT NULL);
    RAISE NOTICE 'Broken state successfully recreated!';
END $$;
