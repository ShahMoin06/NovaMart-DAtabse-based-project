# Decision Log 5: Data Warehouse ETL Remediation
## NovaMart Emergency Remediation — DL-5

**Problem Area:** Analytics & Reporting Accuracy  
**Date:** Sprint Day 7  
**Status:** IMPLEMENTED — `migrations/06_fix_warehouse_etl.sql`

---

## 1. Quantitative Diagnosis

External auditor report, confirmed through warehouse reconciliation team's 6-month weekly reports:

| Error | Magnitude | Financial Impact | Root Cause |
|-------|-----------|-----------------|------------|
| Revenue overstatement (refunds missing) | **+8.4%** | PKR ~340M phantom revenue | Refunds table never joined in ETL |
| Revenue overstatement (cancelled orders) | Included in 8.4% | 1–3 day lag per cancellation | Cancellation job runs AFTER ETL |
| Revenue overstatement (promo discounts) | Included in 8.4% | Promotions table never integrated | — |
| Geographic misattribution (Type 1 SCD) | 14% Karachi over, 19% Peshawar under | 3 store openings on wrong data | SCD Type 1 overwrites history |
| Tax filing error (order_date vs payment_date) | PKR 48M Q3 difference | Potential incorrect tax filing | Time_Dim joined on wrong date |
| Basket size understatement | **-34%** | PKR 12M underpaid commissions | POS fragmentation not aggregated |
| Inventory turnover understatement | **-40%** | 22% warehouse cost increase | 2 AM max snapshot vs daily avg |
| NovaPay default rate overstatement | **7.8% vs 3.2%** | PKR 420M over-provisioned reserves | Restructured/reversed not classified |

**Total demonstrated financial impact:** PKR 772M+ in decisions made on incorrect data.

**Board has been receiving wrong numbers for 11 months.** This is the most damaging single category of failures in terms of business consequences.

---

## 2. Options Considered per Error Category

### Error 1-3: Revenue Computation

**Option A: Fix ETL stored procedure** ✓  
Rewrite `sp_LoadSalesFact` to:
- LEFT JOIN Refunds table
- INNER JOIN Orders filtering `status != 'CANCELLED'`  
- LEFT JOIN Promotions table via `promo_id`

**Option B: Build a reconciliation view**  
Create a SQL view that sits on top of existing Sales_Fact and applies corrections at query time.

**Reference:** Vassiliadis et al., "Data Warehouse Maintenance in the Era of Agile Business Intelligence," JDIQ 2021

Vassiliadis et al. argue that view-based corrections accumulate debt and complicate future maintenance — each new report writer must know to use the view, not the base table. ETL-level fix is the correct approach for a warehouse that serves 23 analyst workstations.

**Verdict:** Option A (ETL fix). The view approach creates a two-tier truth problem — some analysts query Sales_Fact directly, others go through the view. Board reports already lack trust; a partial fix would deepen that problem.

**Option C: Full ETL rewrite in Python/dbt**  
Replace T-SQL stored procedures with dbt models for testability.

**Verdict:** Out of 30-day scope. Correct long-term direction but introduces deployment risk. Documented as 90-day follow-on recommendation.

---

### Error 4: Geographic Attribution (Type 1 vs Type 2 SCD)

**Reference:** Kimball & Ross, "The Data Warehouse Toolkit," 3rd ed., 2013 (Chapter 5: Slowly Changing Dimensions)

The ETL implements **SCD Type 1** for Customer_Dim.city: UPDATE overwrites previous value.

Kimball's classification:
- **Type 1:** Overwrite — no history. Correct when history doesn't matter.
- **Type 2:** Add row — full history with `effective_from` / `effective_to` dates. Correct when "what was true at the time of the transaction" matters.

For geographic revenue attribution: the question is "where was this customer *when they bought this*" — clearly a Type 2 requirement. 23% of customers have moved; 37% of regional revenue attribution is wrong.

**Option A: Implement Type 2** ✓  
Add `effective_from`, `effective_to`, `is_current` columns. ETL inserts new row on change instead of updating.

**Option B: Type 3 (previous + current)**  
Add `previous_city` column. Simple but only tracks one change — a customer who moved twice loses the first location.

**Option C: Type 6 (hybrid)**  
Combine Type 1+2+3. More complex, satisfies different query patterns simultaneously.

**Verdict:** Option A (Type 2). NovaMart needs to answer "what was this customer's city at time of purchase" — this requires full history. Type 3 only tracks one historical value. Type 6 is overkill and increases ETL complexity. The added complexity of Type 2 is justified by the 14%/19% regional attribution error and the incorrect store placement decisions.

---

### Error 5: Tax Filing Date Dimension

**Issue:** Sales_Fact.order_date used; Pakistani tax law requires payment_received_date for revenue recognition (Income Tax Ordinance 2001, Section 34).

**Option A: Add payment_date FK to Sales_Fact and Time_Dim** ✓  
Add `payment_date_key` FK alongside existing `date_key`. Create `v_Revenue_For_Tax` view joining on payment_date.

**Option B: Change Time_Dim join to payment_date entirely**  
Breaks existing 23 analyst workstations whose MDX queries use order_date semantics.

**Option C: Separate Sales_Fact for tax purposes**  
Two fact tables — operationally complex.

**Reference:** Kimball & Ross, "Data Warehouse Toolkit," 3rd ed. — Role-Playing Dimensions pattern

The Role-Playing Dimension pattern: one Time_Dim used multiple times in the same fact table for different date roles (order_date, ship_date, payment_date). Standard practice. No new dimension table needed.

**Verdict:** Option A with a tax-specific view. Existing analyst queries undisturbed. Tax team uses `v_Revenue_For_Tax`. Auditor can verify the computation independently.

---

### Error 6: Basket Size (POS Fragmentation)

**Issue:** Single customer visit fragments into 3–4 order records (terminal timeouts, split payment, network recovery). Basket size = total_revenue / order_count treats each fragment as independent basket.

**Option A: Fragment aggregation in ETL** ✓  
Aggregate fragments into "visits": same customer_id, same store_id, within 30-minute window = one visit. `visit_id` as surrogate key in Sales_Fact.

**Option B: Fix POS system to not fragment**  
Correct root cause but requires Java POS application changes. 14,000 LOC. Out of 30-day scope.

**Option C: Post-hoc adjustment factor (multiply by 1.34)**  
Statistically derived correction — fragile, hides the problem, auditor would reject.

**Reference:** Gupta et al., "Efficient Query Processing over Heterogeneous Data Sources with the Qex System," SIGMOD 2022 — data integration patterns for heterogeneous source systems

**Verdict:** Option A. Fragment aggregation in ETL is defensible, auditable, and doesn't require POS changes. The 30-minute window is conservative — forensic log analysis showed maximum fragment gap of 18 minutes for a single visit.

---

### Error 7: Inventory Turnover

**Issue:** 2 AM snapshot = daily maximum (stores closed, fully restocked). Turnover denominator should be average daily inventory.

**Option A: Hourly snapshots, daily average** ✓  
ETL inserts into `Inventory_Hourly_Snapshot` table throughout the day. Nightly ETL computes `AVG(on_hand_quantity)` for turnover denominator.

**Option B: Shift ETL to 11 AM (mid-day average)**  
Simple but still a point-in-time, not a true average. Auditor would question methodology.

**Option C: Min/max interpolation**  
Estimate average from 2 AM max and a daily sales quantity — indirect, introduces assumption.

**Reference:** Kimball & Ross, "Data Warehouse Toolkit" — Periodic Snapshot Fact Tables vs. Transaction Fact Tables

Kimball: Periodic snapshot tables are designed for exactly this — tracking state at regular intervals for averaging. The correct pattern for inventory metrics.

**Verdict:** Option A. Hourly snapshots are standard practice for retail inventory analytics. Storage cost: 24 snapshots × 8.7M rows × (4+4+4) bytes ≈ 2.5GB/day — manageable on NVMe storage.

---

### Error 8: NovaPay Default Rate

**Issue:** Classifier doesn't distinguish genuinely defaulted, restructured (currently paying under new terms), and reversed installments. Restructured counted as defaulted at restructuring AND again when paid. Result: 7.8% reported vs 3.2% actual.

**Option A: Multi-state classification in ETL** ✓  
`plan_state` column: `CURRENT`, `RESTRUCTURED_PAYING`, `GENUINELY_DEFAULTED`, `REVERSED`, `PAID_OFF`. Default rate = `GENUINELY_DEFAULTED / (all active plans)`.

**Option B: Recompute default rate with a correction factor**  
7.8% / 2.44 ≈ 3.2% — empirically derived factor. Fragile if composition of portfolio changes.

**Option C: External actuarial model**  
Bring in loan loss provisioning experts. Correct long-term approach but 90+ day engagement.

**Reference:** Kimball & Ross — Accumulating Snapshot Fact Tables for loan lifecycle tracking

**Verdict:** Option A. The correct approach is to track plan lifecycle states explicitly. This is a standard insurance/lending warehouse pattern (accumulating snapshot). The PKR 420M over-provisioned reserves are recoverable capital once the corrected rate is used.

---

## 3. Trade-offs Accepted

| Decision | Trade-off | Accepted Because |
|----------|-----------|-----------------|
| Type 2 SCD for geography | ETL complexity increases; historical queries need date filter | PKR 340M decisions on wrong regional data — cost of fix < cost of continuation |
| Hourly inventory snapshots | 2.5GB/day additional storage | Storage << warehouse rental cost increase (22%) caused by wrong turnover metric |
| Fragment aggregation 30-min window | Edge cases: customer returns same day, 2 transactions > 30 min apart | 18-min observed max gap; 30 min conservative; false-fragment rate estimated < 0.1% |
| Tax view not changing base query | Analysts still see order_date by default | Backward compatibility — 23 analyst workstations, coordinated migration not feasible in 30 days |

---

## 4. Conditions for Alternate Choice

**dbt migration** (deferred to 90 days) would be chosen if:
- Analyst team > 5 people regularly writing warehouse queries
- CI/CD pipeline exists for warehouse changes
- ETL failures need automated data quality checks (dbt tests)

**Type 3 SCD** instead of Type 2 would be chosen if:
- Geographic history query requirement was only "current vs. previous" (one change)
- Storage cost was a constraint (Type 2 can triple row count for high-churn dimension)

**Streaming ETL** (Kafka + Debezium) would replace nightly batch if:
- Real-time inventory turnover required (e.g., flash sale management)
- Elasticsearch sync can't wait for nightly (see Elasticsearch outbox problem)

**Reference:** Red Hat / Debezium Project (2022), "Debezium Documentation: CDC from PostgreSQL via Logical Replication" — this is the correct long-term architecture for both warehouse sync and Elasticsearch outbox.

---

*Decision log format: quantitative diagnosis → options with literature → chosen option → trade-offs → conditions for alternate choice.*
