# NovaMart remediation lab report

Generated 2026-12-23 20:38 UTC on PostgreSQL 16.2, scale 1 (385,145 rows). Median of 5 runs after one warm-up; both phases freshly vacuumed and analyzed, so the gains come from the structural fixes alone.

![Median query time before and after](lab_chart.svg)

## Measured query times

| Query | Fix | Before (ms) | After (ms) | Speed-up |
|---|---|---:|---:|---:|
| Stock check for one product in one store | UNION ALL views replaced by LIST partitions with a (store_id, product_id) key | 84.13 | 0.03 | 2804.3x |
| Everyone reporting to one manager (recursive CTE) | Index on Employees.manager_id | 27.39 | 0.34 | 79.8x |
| Last 10 orders with items for one customer | Indexes on Orders(customer_id, order_date) and OrderItems(order_id) | 40.89 | 0.10 | 393.2x |
| Product attribute search (JSONB containment) | GIN index rebuilt with jsonb_path_ops | 0.83 | 0.23 | 3.7x |

## Plans

**Stock check for one product in one store**

- before: seq on inventory_base
- after: index on inventory_store_2 (inventory_store_2_product_id_idx)

**Everyone reporting to one manager (recursive CTE)**

- before: index only on employees (employees_pkey); seq on employees
- after: index on employees (idx_employees_manager_id); index only on employees (employees_pkey)

**Last 10 orders with items for one customer**

- before: seq on orderitems; seq on orders
- after: index on orders (idx_orders_customer_id); index only on orderitems (idx_orderitems_order_id)

**Product attribute search (JSONB containment)**

- before: bitmap heap on product_enrichment; bitmap index idx_product_enrichment_gin_broken
- after: bitmap heap on product_enrichment; bitmap index idx_product_enrichment_path_ops

## Remediation checks (tests/run_all_tests.py)

- broken state: 4/16 pass
- after migrations 01-05: 16/16 pass

| Check | Broken | Fixed |
|---|---|---|
| GIN index uses jsonb_path_ops operator class | FAIL | PASS |
| Old broken GIN index (jsonb_ops) removed | PASS | PASS |
| Inventory table is partitioned by store_id | FAIL | PASS |
| Employee manager_id index exists | FAIL | PASS |
| work_mem increased beyond 4MB | FAIL | PASS |
| autovacuum enabled on Products table | FAIL | PASS |
| novamart_app role does NOT have superuser | PASS | PASS |
| Least-privilege roles exist for each application | PASS | PASS |
| No full PAN numbers remaining in card column | ERROR | PASS |
| Audit triggers exist on Customers and NovaPay_Plans | FAIL | PASS |
| Row Level Security enabled on Customers | FAIL | PASS |
| Version column exists on Customers for OCC | FAIL | PASS |
| fn_safe_inventory_checkout function exists | FAIL | PASS |
| fn_safe_credit_update function exists | FAIL | PASS |
| Orphan NovaPay plans are identified and flagged | PASS | PASS |
| PAN classification log exists with action records | ERROR | PASS |
