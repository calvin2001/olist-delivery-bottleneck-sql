# Olist Delivery Bottleneck Analysis — SQL Portfolio Project

**DuckDB · SQL · Python · Portfolio-ready starter for Business Intelligence Engineer (BIE) applications**

> **The question:** Olist promises customers an estimated delivery date on every order. When that promise breaks, *which stage of the funnel is responsible* — payment approval, seller handling, or carrier transit — *what does lateness cost* in review score and revenue at risk, and *which SLA promise-buffer policy* would have prevented the most late deliveries for the least customer-experience cost?

> **Status:** complete. Every number below was produced by running `python run_pipeline.py` on the real [Kaggle Olist dataset](https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce) (9 CSVs, 99,441 orders; run on 2026-12-28) and copied verbatim from the exported tables in `outputs/tables/` — no numbers are invented. Step-by-step setup / re-run guide: [`README.ko.md`](README.ko.md).

---

## Executive Summary — 3 takeaways

1. **Carrier transit is the bottleneck, not seller handling.** Of **6,509 calendar-late orders** (6.85% of the 95,082-order clean delivered cohort), **76.72% are carrier-transit-only** (11.86% shared seller+carrier, 11.41% seller-handoff-only). Late orders spend **27.88 days in carrier transit vs. 8.00 for on-time orders** (seller handling 5.57 vs. 2.65), and **9.96 of their 11.31 average late days** are attributed to carrier transit vs. 1.35 to late seller handoff.
2. **Lateness costs reviews and puts GMV at risk.** The 1-star rate climbs from **6.51%** (delivered ≥ 4 days early, avg score 4.303) to **55.03%** (3-7 days late) and **69.83%** (≥ 8 days late, avg score 1.696). Late buckets (1+ days late) hold **R$1,146,490.15 — 7.53% of GMV** (R$15,211,231.41 clean-cohort payment total).
3. **Promise buffers help, and Q6 prices the trade-off.** A blanket **+3-day buffer cuts simulated late orders by 28.58%** (7.87% → 5.62% on 72,919 test orders) at a cost of +3 promised days on every order. Targeting the **17 highest-risk train lanes** buffers only **10.05% of test orders** (avg +0.302 promised days) for a 3.82% late-order reduction. Seller risk from point-in-time features is monotonic and leakage-free (quartile 1 realized 9.94% vs. 6.69% for quartile 4, lift 1.25; 0 window violations).

---

## 1. Why this project (BIE signal)

A Business Intelligence Engineer is expected to do four things well: **define metrics defensibly, model at the right grain, write SQL that does not lie, and turn the result into a decision.** This project is structured around exactly that loop:

| BIE skill | How it shows up here |
|---|---|
| Metric definition | Late delivery is defined on **calendar dates** (`delivered DATE > estimated DATE`), the way a customer experiences the promise — not on a raw timestamp difference. Both definitions are reported in DQ. |
| Grain discipline | The raw Olist tables are many-to-one at order grain (items, payments, reviews, geolocation). Every join goes through an **order-grain helper view** first; GMV and freight are explicitly deduplicated (fan-out is measured and guarded). |
| Data quality | `00_load_and_dq.sql` exports row counts, key duplication, fan-out risk, timestamp nullity, status mix, negative-duration anomalies, cohort attrition and a grain assertion for every view. |
| Leakage-free thinking | Seller risk is **point-in-time** (`ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING`) and validated on an out-of-time holdout. The SLA buffer simulation learns lanes on an earlier period only. |
| Decision framing | Q6 does not stop at "buffers reduce lateness"; it prices the tradeoff as **late-order reduction vs. average promised days added** (customer-experience cost). |

---

## 2. Data

**Source:** [Brazilian E-Commerce Public Dataset by Olist](https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce) (Kaggle, `olistbr/brazilian-ecommerce`). Roughly 100k orders placed at Olist Store between 2016 and 2018, with order status, payment, review, product, seller, customer and geolocation data. Download the 9 CSVs into `data/raw/` (not committed — see `.gitignore`).

| # | File | Grain | Key columns used |
|---|---|---|---|
| 1 | `olist_orders_dataset.csv` | 1 row / `order_id` | `order_status`, `order_purchase_timestamp`, `order_approved_at`, `order_delivered_carrier_date`, `order_delivered_customer_date`, `order_estimated_delivery_date` |
| 2 | `olist_order_items_dataset.csv` | 1 row / `order_id` + `order_item_id` | `product_id`, `seller_id`, `shipping_limit_date`, `price`, `freight_value` |
| 3 | `olist_order_payments_dataset.csv` | 1 row / `order_id` + `payment_sequential` | `payment_type`, `payment_installments`, `payment_value` |
| 4 | `olist_order_reviews_dataset.csv` | 1 row / `review_id` (can repeat per `order_id`) | `review_score`, `review_creation_date`, `review_answer_timestamp` |
| 5 | `olist_customers_dataset.csv` | 1 row / `customer_id` | `customer_unique_id`, `customer_zip_code_prefix`, `customer_city`, `customer_state` |
| 6 | `olist_sellers_dataset.csv` | 1 row / `seller_id` | `seller_zip_code_prefix`, `seller_city`, `seller_state` |
| 7 | `olist_products_dataset.csv` | 1 row / `product_id` | `product_category_name`, `product_weight_g`, `product_length_cm`, `product_height_cm`, `product_width_cm` |
| 8 | `product_category_name_translation.csv` | 1 row / `product_category_name` | `product_category_name_english` |
| 9 | `olist_geolocation_dataset.csv` | many rows / `geolocation_zip_code_prefix` | `geolocation_lat`, `geolocation_lng`, `geolocation_city`, `geolocation_state` |

### Order-grain views built in `sql/00_load_and_dq.sql`

| View | Grain | Purpose |
|---|---|---|
| `v_geo_zip` | 1 row / 5-digit zip prefix | Zip-prefix centroid (`AVG(lat)`, `AVG(lng)`) — avoids cartesian blowup when attaching coordinates to orders. |
| `v_order_items_agg` | 1 row / `order_id` | `n_items`, `n_sellers`, `items_gmv`, `items_freight`, `max_shipping_limit_ts`, primary seller & English category. |
| `v_order_payments_agg` | 1 row / `order_id` | `payment_total`, `n_payments`. |
| `v_order_reviews_latest` | 1 row / `order_id` | Latest review via `ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY review_answer_timestamp DESC, review_creation_date DESC, review_id)`. |
| `v_delivered_orders` | 1 row / delivered `order_id` | Clean analysis base: stage durations in days, `is_late`, delay in calendar days, promised vs. actual handling/transit, lane, Haversine distance, review score. |

**Cohort rule for `v_delivered_orders`:** `order_status = 'delivered'`, all five order timestamps present, stage durations non-negative, `promised_days > 0`. Exclusions are counted in `00_dq_cohort_attrition.csv`.

---

## 3. Analysis map — 6 questions, 7 SQL files

| # | File | Business question | SQL techniques demonstrated | Exported tables |
|---|---|---|---|---|
| Q0 | `00_load_and_dq.sql` | Is the data trustworthy and at the right grain? | `read_csv_auto`, DDL views, `ROW_NUMBER`, `FILTER`, `HAVING`-style DQ, `UNION ALL` profiles | `00_dq_*.csv` (7 files) |
| Q1 | `01_stage_lead_time.sql` | Where does end-to-end lead time actually go — overall, same-state vs cross-state, on-time vs late? | CTEs, `CROSS JOIN LATERAL`, `PERCENTILE_CONT(...) WITHIN GROUP (ORDER BY ...)`, `CASE WHEN` | `01_stage_lead_time_by_geo_split.csv`, `01_stage_lead_time_by_outcome.csv` |
| Q2 | `02_bottleneck_attribution.sql` | Is lateness a **seller handling** problem or a **carrier transit** problem, and which lanes are worst? | `COALESCE`, `CASE WHEN`, `LEAST`/`GREATEST`, `HAVING COUNT(*) >= 100`, `RANK() OVER (ORDER BY late_rate DESC)`, `SUM(COUNT(*)) OVER ()` | `02_late_vs_ontime_bottleneck.csv`, `02_late_order_root_cause_mix.csv`, `02_delayed_lanes_ranking.csv` |
| Q3 | `03_review_and_revenue_impact.sql` | What does lateness cost in review score and revenue at risk? | Delay bucketing with `CASE WHEN`, conditional aggregation with `FILTER`, deduplicated GMV via order-grain view, window share | `03_delay_bucket_impact.csv` |
| Q4 | `04_rolling_sla_and_peak.sql` | How does the late rate move day to day, and what does peak season do to it? | Date spine, `SUM(...) OVER (ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)`, `LAG()` WoW/MoM deltas, `DATE_TRUNC` | `04_daily_rolling_sla.csv`, `04_weekly_sla_wow.csv`, `04_monthly_sla_mom.csv` |
| Q5 | `05_seller_risk_ranking.sql` | Can sellers be tiered by delivery risk **without leaking the future**? | Point-in-time `COUNT(*)`/`AVG(...)`/`SUM(...) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)`, `NTILE(4)` / `NTILE(10)`, out-of-time holdout at `DATE '2017-09-01'`, `RANK()` | `05_risk_quartile_calibration.csv`, `05_prior_rate_decile_next_order.csv`, `05_seller_risk_watchlist.csv`, `05_pit_leakage_check.csv` |
| Q6 | `06_promise_buffer_simulation.sql` | Which SLA promise-buffer policy buys the most late-order reduction per day of promise padding? | Train/test date split, `NTILE(4)` lane-risk quartiles learned on train only, counterfactual policy grid via `CROSS JOIN`, calendar-date comparison | `06_promise_buffer_simulation.csv`, `06_lane_risk_quartiles.csv` |

**Train/test cutoff used in Q5 and Q6:** `DATE '2017-09-01'` — orders purchased before the cutoff learn the features; orders on/after the cutoff are scored/simulated.

---

## 4. Results (real Kaggle Olist dataset)

> Every value below is copied from the named CSV in `outputs/tables/`, produced by `python run_pipeline.py` on the 9 official Kaggle CSVs (run 2026-12-28). Units: days are fractional days unless noted; `%` = percent; `pp` = percentage points; `R$` = Olist payment totals (`payment_total`, deduplicated at order grain).

### 4.1 Data quality snapshot (`00_dq_*.csv`)

| Check | Source column | Value |
|---|---|---|
| Raw orders (`row_count`) | `00_dq_table_profile.csv` → `raw_orders.row_count` | 99,441 |
| Duplicate `order_id` rows (`duplicate_key_rows`) | `00_dq_table_profile.csv` → `raw_orders.duplicate_key_rows` | 0 (duplicate rate 0.0%) |
| Orders with >1 item row (`orders_with_multiple_rows`) | `00_dq_fanout_risk.csv` → `order_items` | 9,803 (9.94% of orders; max 21 rows/order) |
| Orders with >1 payment row | `00_dq_fanout_risk.csv` → `order_payments` | 2,961 (2.98% of orders; max 29 rows/order) |
| Orders with >1 review row | `00_dq_fanout_risk.csv` → `order_reviews` | 547 (0.55% of orders; max 3 rows/order) |
| Delivered orders with missing timestamps (`excluded_missing_timestamps`) | `00_dq_cohort_attrition.csv` | 23 (of 96,478 delivered orders) |
| Delivered orders excluded for negative duration (`excluded_negative_duration`) | `00_dq_cohort_attrition.csv` | 1,373 (1,350 `carrier_before_approval` + 23 `delivered_before_carrier`) |
| Clean delivered cohort (`v_delivered_orders_actual`) | `00_dq_cohort_attrition.csv` | 95,082 |
| Late orders (calendar-date definition) | `00_dq_negative_durations.csv` → `late_by_calendar_date` | 6,533 (of 96,455 delivered orders with all five timestamps) |
| Late orders (exact-timestamp definition) | `00_dq_negative_durations.csv` → `late_by_exact_timestamp` | 7,825 (+1,292 deliveries made on the estimated calendar date after 00:00) |
| Grain check: every helper view 1 row per key (`grain_ok` all true?) | `00_dq_view_grain_check.csv` | **Yes — all 5 views `grain_ok = true`**: `v_geo_zip` 19,015; `v_order_items_agg` 98,666; `v_order_payments_agg` 99,440; `v_order_reviews_latest` 98,673; `v_delivered_orders` 95,082 (row_count = distinct_keys in every row) |

> **Denominators.** The DQ late counts use the 96,455 delivered orders that have all five timestamps (before the 1,373 negative-duration exclusions): 6,533 / 96,455 = 6.77% calendar-late. Inside the clean **95,082-order** analysis cohort (`v_delivered_orders`, which is what Q1–Q3 use), **6,509 orders (6.85%)** are calendar-late. Reconciliation: `v_delivered_orders` GMV/freight/payment totals equal the raw `order_items`/`order_payments` sums for the same order ids exactly (R$13,043,202.42 items GMV; R$2,165,307.96 freight; R$15,211,231.41 payment; R$15,211,231.41 = sum of the six Q3 buckets), and raw totals equal the order-grain helper views exactly (R$13,591,643.70 items GMV, R$2,251,909.54 freight, R$16,008,872.12 payments) — no fan-out.

### 4.2 Q1 — End-to-end lead time decomposition (days, overall)

Source: `01_stage_lead_time_by_geo_split.csv` (`geo_scope = 'overall'`)

| Stage | Mean | p50 | p90 | p95 |
|---|---|---|---|---|
| `approval_lag` | 0.402 | 0.014 | 1.389 | 1.909 |
| `seller_handling` | 2.852 | 1.849 | 6.019 | 8.131 |
| `carrier_transit` | 9.364 | 7.110 | 18.947 | 24.327 |
| `total_actual` | 12.618 | 10.271 | 23.156 | 29.398 |
| `promised` | 23.745 | 23.235 | 34.292 | 38.422 |
| `delay` | -11.127 | -11.585 | -1.109 | 3.883 |

| Split (`geo_scope`) | Mean `total_actual` (days) | Mean `delay` (days) |
|---|---|---|
| `same_state` | 7.986 | -9.602 |
| `cross_state` | 15.217 | -11.982 |

> `n_orders`: overall 95,082 · `same_state` 34,179 · `cross_state` 60,903. Negative `delay` = delivered before the promise (the promise is conservative: mean 23.745 days promised vs. 12.618 days actual). Carrier transit is 74% of actual lead time (9.364 / 12.618) and 11.913 days cross-state vs. 4.823 same-state.

### 4.3 Q2 — Seller handling vs carrier transit bottleneck

Source: `02_late_vs_ontime_bottleneck.csv`

| Metric | On-time orders | Late orders |
|---|---|---|
| Orders (`n_orders`) | 88,573 | 6,509 |
| % of orders with late seller handoff (`pct_seller_late_handoff`) | 7.76 | 27.87 |
| Avg seller handling days (`avg_seller_handling_days`) | 2.65 | 5.57 |
| Avg seller handoff late days (`avg_seller_handoff_late_days`) | 0.16 | 1.95 |
| Avg carrier transit days (`avg_carrier_transit_days`) | 8.00 | 27.88 |
| Avg transit overrun days (`avg_transit_overrun_days`) | -9.22 | 11.74 |
| Avg late days (`avg_late_days`) | 0.00 | 11.31 |
| Avg seller-attributed delay days (`avg_seller_attributed_delay_days`) | 0.00 | 1.35 |
| Avg carrier-attributed delay days (`avg_carrier_attributed_delay_days`) | 0.00 | 9.96 |

Source: `02_late_order_root_cause_mix.csv`

| Driver class | Share of late orders (%) | Avg late days |
|---|---|---|
| `seller_handoff_only` | 11.41 (743 orders) | 7.58 |
| `carrier_transit_only` | 76.72 (4,994 orders) | 11.62 |
| `both_shared` | 11.86 (772 orders) | 12.88 |
| `same_day_boundary` | 0.00 (0 orders) | — (class not observed) |

> `same_day_boundary` has **0 orders** in the real data: 4,994 + 772 + 743 = 6,509 late orders (shares sum to 99.99% from rounding). Olist's estimated delivery date is a midnight timestamp, so every calendar-late order is ≥ 1.0 day late in fractional days (min 1.0023 d) and both attributed contributions can never both be ≤ 0.5 day.

Source: `02_delayed_lanes_ranking.csv` (lanes with ≥100 delivered orders; 69 lanes qualify, top 25 exported)

| Rank | Lane (seller_state → customer_state) | Orders | Late rate (%) | Avg delay days (all) |
|---|---|---|---|---|
| 1 | SP -> AL | 254 | 23.62 | -7.34 |
| 2 | MA -> SP | 117 | 21.37 | -8.59 |
| 3 | SP -> MA | 481 | 19.54 | -8.52 |
| 4 | SP -> SE | 205 | 16.59 | -8.65 |
| 5 | SP -> PI | 326 | 16.56 | -9.82 |

> `avg_delay_days_all` is negative because the average order on every lane still arrives before its promised date; when late, these lanes run 8.95–16.59 days past the promise (`avg_delay_days_when_late`).

### 4.4 Q3 — Cost of lateness: review score & revenue at risk

Source: `03_delay_bucket_impact.csv` (order-grain, deduplicated GMV)

| Delay bucket | Orders | Share of orders (%) | Avg review score | % 1-star | % ≤2-star | GMV (R$) | GMV share (%) | Freight (R$) |
|---|---|---|---|---|---|---|---|---|
| `early_4p` (≤ -4d) | 82,581 | 86.85 | 4.303 | 6.51 | 9.10 | 13,178,467.14 | 86.64 | 1,876,884.69 |
| `early_1_3` (-3 to -1d) | 4,709 | 4.95 | 4.132 | 7.94 | 11.24 | 686,451.34 | 4.51 | 96,681.03 |
| `on_time` (0d) | 1,283 | 1.35 | 4.033 | 8.50 | 12.43 | 199,822.78 | 1.31 | 27,553.28 |
| `late_1_2` (1-2d) | 1,361 | 1.43 | 3.512 | 18.78 | 25.54 | 216,712.64 | 1.42 | 31,723.14 |
| `late_3_7` (3-7d) | 2,293 | 2.41 | 2.230 | 55.03 | 63.89 | 407,815.80 | 2.68 | 56,706.76 |
| `late_8p` (≥ 8d) | 2,855 | 3.00 | 1.696 | 69.83 | 79.31 | 521,961.71 | 3.43 | 75,759.06 |

**GMV in late buckets (1+ days late):** R$1,146,490.15 · **% of GMV in late buckets:** 7.53% (sum of the three rounded `gmv_share_pct` rows: 1.42 + 2.68 + 3.43; exact 7.54% on 1,146,490.15 / 15,211,231.41)

> Review metrics use reviewed orders only (`n_reviewed_orders` = 94,443 of 95,082; 99.33% reviewed) and `on_time` = delivered exactly on the promised calendar date (0 days early/late) — the early buckets already absorb deliveries 1+ days before the promise. Late buckets cover 6,509 orders (6.85% of the cohort; the three rounded `share_of_orders_pct` rows sum to 6.84) and R$1,146,490.15 of the R$15,211,231.41 clean-cohort payment total.

### 4.5 Q4 — Rolling SLA & peak-season stress

Source: `04_daily_rolling_sla.csv`, `04_weekly_sla_wow.csv`, `04_monthly_sla_mom.csv`

| Metric | Value |
|---|---|
| Peak order-volume day (purchase date) | 2017-11-24 |
| Orders on peak day | 1,147 |
| 7-day rolling late rate on peak day (%) | 15.53 |
| Highest 7-day rolling late rate in the dataset (%) | 27.25 (7-day window: 1,736 orders, 473 late) |
| Date of highest 7-day rolling late rate | 2018-03-07 |
| Worst full week (`week_start`) by late rate | 2018-02-26 |
| Worst week late rate (%) | 26.34 (1,849 orders, 487 late) |
| Largest WoW order growth (%) and week | +131.53% — week of 2017-11-20 (2,915 orders vs. 1,259) |
| Largest WoW late-rate spike (pp) and week | +8.92 pp — week of 2017-11-20 (late rate 17.26%) |
| Highest-volume month (`month_start`) | 2017-11-01 (7,287 orders, 12.41% late) |

> **Real-data guard (documented in `04_rolling_sla_and_peak.sql`).** `rolling_7d_late_rate_pct` is NULL unless the 7-day window is complete (7 calendar days) **and** holds ≥ 30 orders (99 early-day rows suppressed). Without that floor the raw maximum is 100.0% on 2016-09-15, when the whole window held 1 order (1 late) — an artefact, not a rate. Likewise `wow_orders_growth_pct` / `wow_late_rate_delta_pp` are reported only when both the current and previous week are full 7-day weeks and the previous week has ≥ 100 orders (`wow_comparable = true`; 83 of 91 weeks). The unguarded launch version produced +22,600% growth at 2016-10-03 on a 1-order base. The weak launch weeks (Sep–Dec 2016) are still in the CSV with NULL deltas. Peak week 2017-11-20 is Black Friday week; the worst-week spike (2018-02-26) and the rolling peak (2018-03-07) are a separate Feb–Mar 2018 lateness wave, not Black Friday itself.

### 4.6 Q5 — Leakage-free seller risk tiering (holdout at 2017-09-01)

Source: `05_risk_quartile_calibration.csv` (quartile 1 = highest prior late rate)

| Risk quartile | Sellers | Avg prior late rate (%) | Realized test late rate (%) | Lift vs test baseline |
|---|---|---|---|---|
| 1 (highest risk) | 60 | 8.01 | 9.94 | 1.25 |
| 2 | 60 | 3.87 | 8.43 | 1.06 |
| 3 | 60 | 2.12 | 7.70 | 0.97 |
| 4 (lowest risk) | 60 | 0.00 | 6.69 | 0.84 |

Source: `05_prior_rate_decile_next_order.csv` · `05_pit_leakage_check.csv`

| Order-level calibration | Value |
|---|---|
| Next-order late rate, decile 1 (lowest prior rate) (%) | 3.64 |
| Next-order late rate, decile 10 (highest prior rate) (%) | 12.54 |
| Point-in-time window violations (`prior_count_violations` + `first_order_not_null_violations`) | **0** (0 + 0; `orders_checked` = 93,859; `negative_rate_violations` = 0) |
| Top watchlist seller (`05_seller_risk_watchlist.csv`, rank 1) | `ad781527c93d00d89a11eecd9dcad7c1` (SP, 32 prior orders, 37.50% prior late rate, prior GMV R$5,059.68) |

> **Holdout details:** 240 sellers had ≥ 20 prior single-seller orders as of the 2017-09-01 cutoff (60 per quartile); those scored sellers carry 31,314 of the 71,898 test-window single-seller orders. The lift is computed against the test-window baseline late rate across all 71,898 single-seller test orders: 5,728 late = **7.97%**. The decile calibration curve uses all 66,520 order rows with `prior_orders ≥ 20` (6,652 per decile, deciles 1→10 monotonic from 3.64% to 12.54%).

### 4.7 Q6 — SLA promise-buffer counterfactual (test window = purchases ≥ 2017-09-01)

Source: `06_promise_buffer_simulation.csv`

| Policy | Buffer (days) | Test orders | Simulated late rate (%) | Late-order reduction vs baseline (%) | % of orders buffered | Avg promised days added |
|---|---|---|---|---|---|---|
| Baseline | 0 | 72,919 | 7.87 | 0.00 | 0.00 | 0.000 |
| Blanket | +1 | 72,919 | 6.87 | 12.67 | 100.00 | 1.000 |
| Blanket | +2 | 72,919 | 6.22 | 20.91 | 100.00 | 2.000 |
| Blanket | +3 | 72,919 | 5.62 | 28.58 | 100.00 | 3.000 |
| Targeted (train Q1 lanes) | +1 | 72,919 | 7.74 | 1.60 | 10.05 | 0.101 |
| Targeted (train Q1 lanes) | +2 | 72,919 | 7.66 | 2.67 | 10.05 | 0.201 |
| Targeted (train Q1 lanes) | +3 | 72,919 | 7.57 | 3.82 | 10.05 | 0.302 |

**Source:** `06_lane_risk_quartiles.csv` — 17 lanes placed in train-only risk quartile 1 (train late rate in parentheses):
SP -> AL (27.1%), MG -> PE (13.2%), MG -> BA (10.9%), MG -> CE (10.0%), SP -> PE (8.7%), SP -> SE (8.6%), SP -> RN (8.4%), SP -> PB (7.5%), PR -> BA (7.3%), SP -> SC (7.2%), MG -> ES (7.0%), PR -> SC (6.6%), PR -> ES (6.1%), RJ -> RJ (5.5%), SP -> BA (4.7%), MG -> SC (4.4%), SP -> PI (4.4%).

> **Split:** train window (purchases < 2017-09-01) = 22,163 delivered orders (20,849 of them in the 65 lanes with ≥ 30 train orders that were rated); test window (≥ 2017-09-01) = 72,919 delivered orders, baseline 5,739 late (7.87%). Targeted policies buffer 7,332 test orders (10.05%). **Reading the trade-off:** per average promised day added, targeted +1 is the most efficient row (1.60% late-order reduction for 0.101 avg days ≈ 15.8% per day vs. 12.67% per day for blanket +1), but its absolute reach is about 8× smaller (1.60% vs. 12.67% late-order reduction).

---

## 5. Figures (generated by `run_pipeline.py`)

![Stage lead time: on-time vs late](outputs/figures/01_stage_lead_time.png)

*Chart 1 — Mean approval lag, seller handling and carrier transit for on-time vs. late orders (source: `01_stage_lead_time_by_outcome.csv`).*

![Delay bucket vs review score](outputs/figures/02_delay_vs_review.png)

*Chart 2 — Average review score (bars) and % 1-star (line) by delay bucket (source: `03_delay_bucket_impact.csv`).*

![Daily 7-day rolling late rate and order volume](outputs/figures/03_rolling_late_rate.png)

*Chart 3 — Daily order volume vs. 7-day rolling late rate, with the peak order day highlighted (source: `04_daily_rolling_sla.csv`).*

---

## 6. Repository structure

```
olist-delivery-bottleneck-sql/
├── .gitignore
├── requirements.txt
├── README.md                         # this file (English portfolio README — verified real-data results)
├── README.ko.md                      # Korean setup & execution guide
├── run_pipeline.py                   # DuckDB runner + CSV export + 3 Matplotlib charts
├── sql/
│   ├── 00_load_and_dq.sql            # load 9 CSVs, helper views, DQ exports
│   ├── 01_stage_lead_time.sql        # Q1 lead time decomposition
│   ├── 02_bottleneck_attribution.sql # Q2 seller vs carrier bottleneck + lane ranking
│   ├── 03_review_and_revenue_impact.sql # Q3 delay bucket vs review & GMV
│   ├── 04_rolling_sla_and_peak.sql   # Q4 daily/weekly/monthly rolling SLA
│   ├── 05_seller_risk_ranking.sql    # Q5 point-in-time seller risk + calibration
│   └── 06_promise_buffer_simulation.sql # Q6 counterfactual SLA buffer policies
├── data/
│   ├── raw/.gitkeep                  # put the 9 Kaggle CSVs here (gitignored)
│   └── olist.duckdb                  # created locally by the pipeline (gitignored)
└── outputs/
    ├── tables/.gitkeep               # 22 exported CSVs after running
    └── figures/.gitkeep              # 3 PNG charts after running
```

---

## 7. How to run (English quickstart)

```bash
# 1. Put the 9 Kaggle CSVs in data/raw/
#    https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce

# 2. Install dependencies (Python 3.10+)
python -m pip install -r requirements.txt

# 3. Run every SQL file and render the charts
python run_pipeline.py

# Optional: custom data folder / database path
python run_pipeline.py --data-dir /path/to/csvs --db-path data/olist.duckdb
```

The runner prints each SQL file, each exported table (`outputs/tables/<name>.csv`) and each chart (`outputs/figures/*.png`). If a CSV is missing it stops before touching the database and lists exactly which files are needed.

**Korean step-by-step guide (Kaggle download → run → fill README → push):** [`README.ko.md`](README.ko.md)

---

## 8. Method notes, assumptions & limitations

- **Late definition:** `CAST(delivered_customer_date AS DATE) > CAST(order_estimated_delivery_date AS DATE)`. Olist's estimated date is a midnight timestamp, so a parcel delivered later the same calendar day is treated as **on time**. The exact-timestamp comparison is also reported in DQ for transparency.
- **Days:** stage durations are fractional days (`epoch / 86400`); delay buckets use integer calendar-day delay (`DATEDIFF('day', estimated_date, delivered_date)`).
- **Multi-seller orders:** lane analysis and seller risk use the **primary seller** (most items; ties broken by earliest shipping limit, then `seller_id`). Seller risk itself is restricted to **single-seller orders** so a seller is not blamed for another seller's items in the same cart.
- **Shipping limit:** multiple items can have different `shipping_limit_date` values; the order-level deadline used is the **latest** one (`max_shipping_limit_ts`), which is the most lenient view of seller handoff.
- **Review deduplication:** orders can have more than one review row; the latest survey answer is kept (`v_order_reviews_latest`). The Olist reviews file has no seller-reply field — `review_answer_timestamp` is the customer answering the satisfaction survey, not a seller response.
- **Attribution is descriptive, not causal:** the sequential seller/carrier split (`LEAST(late days, positive handoff delay)`) is a transparent heuristic, not a causal claim.
- **Geography:** distance uses zip-prefix centroids (Haversine, km); zip prefixes without geolocation rows yield `NULL` distance rather than dropping the order.
- **Train/test split:** Q5/Q6 fix the cutoff at `DATE '2017-09-01'`. Results are specific to this split; a rolling-origin backtest would be the next validation step.
- **Olist sample:** the dataset represents orders that reached Olist's marketplace and review flow; promotional/freight subsidies and real carrier handoffs are not observed directly.
- **Real-data volume guards (Q4):** `rolling_7d_late_rate_pct` is NULL unless the 7-day window covers 7 calendar days and ≥ 30 orders; `wow_orders_growth_pct` / `wow_late_rate_delta_pp` are NULL unless both weeks are full 7-day weeks and the prior week has ≥ 100 orders (`wow_comparable`). Without these guards the launch weeks (1 order on 2016-09-15; 1–73 orders through Jan 2017) produced a 100% rolling late rate and a +22,600% WoW growth figure. The weak early weeks are kept in the CSV with NULL rates/deltas rather than dropped.
- **Real-data definitional notes:** (a) 1,373 delivered orders are excluded for negative durations (1,350 `carrier_before_approval`, 23 `delivered_before_carrier`) and 23 delivered orders lack at least one timestamp; (b) the exact-timestamp late count (7,825) exceeds the calendar-date count (6,533) because the estimated date is midnight, so any delivery on the due date after 00:00 counts as exact-timestamp late; (c) `same_day_boundary` in Q2 is empty in the real data because every calendar-late order is ≥ 1.0 day late in fractional days; (d) review metrics use reviewed orders only (94,443 of 95,082); (e) 814 duplicate `review_id` rows exist (789 review ids appear more than once across orders), which is why reviews are deduplicated to one row per order (`v_order_reviews_latest`).
- **Q4 peak-day annotation:** the peak order-volume day (2017-11-24, 1,147 orders) is not the peak of the rolling late rate; the rolling peak is 27.25% on 2018-03-07 and the worst full week is 2018-02-26 (26.34%) — a Feb–Mar 2018 lateness wave distinct from Black Friday week.

---

## 9. What I would do next

1. Replace the single holdout with a rolling-origin backtest across multiple cutoffs (2017-06, 2017-09, 2018-01) to confirm quartile monotonicity is stable.
2. Test **state-pair-specific buffers** instead of a uniform +N days on target lanes (e.g., add buffer proportional to lane transit variance p90 − p50).
3. Add a cost model: value a late order by expected review drop × repeat-purchase elasticity, then choose the buffer that maximizes net value rather than late-rate reduction alone.
4. Parameterize lane volume floors / cutoff dates as pipeline arguments so the analysis can be re-run as a scheduled report.
