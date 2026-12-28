# Olist Delivery Bottleneck Analysis — SQL Portfolio Project

**DuckDB · SQL · Python · Portfolio-ready starter for Business Intelligence Engineer (BIE) applications**

> **The question:** Olist promises customers an estimated delivery date on every order. When that promise breaks, *which stage of the funnel is responsible* — payment approval, seller handling, or carrier transit — *what does lateness cost* in review score and revenue at risk, and *which SLA promise-buffer policy* would have prevented the most late deliveries for the least customer-experience cost?

> **Status:** the repository, SQL logic and pipeline are complete. **Every result cell below is `TBD` on purpose — no numbers are invented.** Download the 9 Kaggle CSVs, run `python run_pipeline.py`, and fill the tables from `outputs/tables/*.csv` (step-by-step guide: [`README.ko.md`](README.ko.md)).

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

## 4. Results (fill after running the pipeline)

> All cells below are intentionally `TBD`. After `python run_pipeline.py`, copy the values from the named CSV in `outputs/tables/` and delete the TBD marker.

### 4.1 Data quality snapshot (`00_dq_*.csv`)

| Check | Source column | Value |
|---|---|---|
| Raw orders (`row_count`) | `00_dq_table_profile.csv` → `raw_orders.row_count` | TBD |
| Duplicate `order_id` rows (`duplicate_key_rows`) | `00_dq_table_profile.csv` → `raw_orders.duplicate_key_rows` | TBD |
| Orders with >1 item row (`orders_with_multiple_rows`) | `00_dq_fanout_risk.csv` → `order_items` | TBD |
| Orders with >1 payment row | `00_dq_fanout_risk.csv` → `order_payments` | TBD |
| Orders with >1 review row | `00_dq_fanout_risk.csv` → `order_reviews` | TBD |
| Delivered orders with missing timestamps (`excluded_missing_timestamps`) | `00_dq_cohort_attrition.csv` | TBD |
| Delivered orders excluded for negative duration (`excluded_negative_duration`) | `00_dq_cohort_attrition.csv` | TBD |
| Clean delivered cohort (`v_delivered_orders_actual`) | `00_dq_cohort_attrition.csv` | TBD |
| Late orders (calendar-date definition) | `00_dq_negative_durations.csv` → `late_by_calendar_date` | TBD |
| Late orders (exact-timestamp definition) | `00_dq_negative_durations.csv` → `late_by_exact_timestamp` | TBD |
| Grain check: every helper view 1 row per key (`grain_ok` all true?) | `00_dq_view_grain_check.csv` | TBD |

### 4.2 Q1 — End-to-end lead time decomposition (days, overall)

Source: `01_stage_lead_time_by_geo_split.csv` (`geo_scope = 'overall'`)

| Stage | Mean | p50 | p90 | p95 |
|---|---|---|---|---|
| `approval_lag` | TBD | TBD | TBD | TBD |
| `seller_handling` | TBD | TBD | TBD | TBD |
| `carrier_transit` | TBD | TBD | TBD | TBD |
| `total_actual` | TBD | TBD | TBD | TBD |
| `promised` | TBD | TBD | TBD | TBD |
| `delay` | TBD | TBD | TBD | TBD |

| Split (`geo_scope`) | Mean `total_actual` (days) | Mean `delay` (days) |
|---|---|---|
| `same_state` | TBD | TBD |
| `cross_state` | TBD | TBD |

### 4.3 Q2 — Seller handling vs carrier transit bottleneck

Source: `02_late_vs_ontime_bottleneck.csv`

| Metric | On-time orders | Late orders |
|---|---|---|
| Orders (`n_orders`) | TBD | TBD |
| % of orders with late seller handoff (`pct_seller_late_handoff`) | TBD | TBD |
| Avg seller handling days (`avg_seller_handling_days`) | TBD | TBD |
| Avg seller handoff late days (`avg_seller_handoff_late_days`) | TBD | TBD |
| Avg carrier transit days (`avg_carrier_transit_days`) | TBD | TBD |
| Avg transit overrun days (`avg_transit_overrun_days`) | TBD | TBD |
| Avg late days (`avg_late_days`) | TBD | TBD |
| Avg seller-attributed delay days (`avg_seller_attributed_delay_days`) | TBD | TBD |
| Avg carrier-attributed delay days (`avg_carrier_attributed_delay_days`) | TBD | TBD |

Source: `02_late_order_root_cause_mix.csv`

| Driver class | Share of late orders (%) | Avg late days |
|---|---|---|
| `seller_handoff_only` | TBD | TBD |
| `carrier_transit_only` | TBD | TBD |
| `both_shared` | TBD | TBD |
| `same_day_boundary` | TBD | TBD |

Source: `02_delayed_lanes_ranking.csv` (lanes with ≥100 delivered orders)

| Rank | Lane (seller_state → customer_state) | Orders | Late rate (%) | Avg delay days (all) |
|---|---|---|---|---|
| 1 | TBD | TBD | TBD | TBD |
| 2 | TBD | TBD | TBD | TBD |
| 3 | TBD | TBD | TBD | TBD |
| 4 | TBD | TBD | TBD | TBD |
| 5 | TBD | TBD | TBD | TBD |

### 4.4 Q3 — Cost of lateness: review score & revenue at risk

Source: `03_delay_bucket_impact.csv` (order-grain, deduplicated GMV)

| Delay bucket | Orders | Share of orders (%) | Avg review score | % 1-star | % ≤2-star | GMV | GMV share (%) | Freight |
|---|---|---|---|---|---|---|---|---|
| `early_4p` (≤ -4d) | TBD | TBD | TBD | TBD | TBD | TBD | TBD | TBD |
| `early_1_3` (-3 to -1d) | TBD | TBD | TBD | TBD | TBD | TBD | TBD | TBD |
| `on_time` (0d) | TBD | TBD | TBD | TBD | TBD | TBD | TBD | TBD |
| `late_1_2` (1-2d) | TBD | TBD | TBD | TBD | TBD | TBD | TBD | TBD |
| `late_3_7` (3-7d) | TBD | TBD | TBD | TBD | TBD | TBD | TBD | TBD |
| `late_8p` (≥ 8d) | TBD | TBD | TBD | TBD | TBD | TBD | TBD | TBD |

**GMV in late buckets (1+ days late):** TBD · **% of GMV in late buckets:** TBD

### 4.5 Q4 — Rolling SLA & peak-season stress

Source: `04_daily_rolling_sla.csv`, `04_weekly_sla_wow.csv`, `04_monthly_sla_mom.csv`

| Metric | Value |
|---|---|
| Peak order-volume day (purchase date) | TBD |
| Orders on peak day | TBD |
| 7-day rolling late rate on peak day (%) | TBD |
| Highest 7-day rolling late rate in the dataset (%) | TBD |
| Date of highest 7-day rolling late rate | TBD |
| Worst full week (`week_start`) by late rate | TBD |
| Worst week late rate (%) | TBD |
| Largest WoW order growth (%) and week | TBD |
| Largest WoW late-rate spike (pp) and week | TBD |
| Highest-volume month (`month_start`) | TBD |

### 4.6 Q5 — Leakage-free seller risk tiering (holdout at 2017-09-01)

Source: `05_risk_quartile_calibration.csv` (quartile 1 = highest prior late rate)

| Risk quartile | Sellers | Avg prior late rate (%) | Realized test late rate (%) | Lift vs test baseline |
|---|---|---|---|---|
| 1 (highest risk) | TBD | TBD | TBD | TBD |
| 2 | TBD | TBD | TBD | TBD |
| 3 | TBD | TBD | TBD | TBD |
| 4 (lowest risk) | TBD | TBD | TBD | TBD |

Source: `05_prior_rate_decile_next_order.csv` · `05_pit_leakage_check.csv`

| Order-level calibration | Value |
|---|---|
| Next-order late rate, decile 1 (lowest prior rate) (%) | TBD |
| Next-order late rate, decile 10 (highest prior rate) (%) | TBD |
| Point-in-time window violations (`prior_count_violations` + `first_order_not_null_violations`) | TBD |
| Top watchlist seller (`05_seller_risk_watchlist.csv`, rank 1) | TBD |

### 4.7 Q6 — SLA promise-buffer counterfactual (test window = purchases ≥ 2017-09-01)

Source: `06_promise_buffer_simulation.csv`

| Policy | Buffer (days) | Test orders | Simulated late rate (%) | Late-order reduction vs baseline (%) | % of orders buffered | Avg promised days added |
|---|---|---|---|---|---|---|
| Baseline | 0 | TBD | TBD | TBD | TBD | TBD |
| Blanket | +1 | TBD | TBD | TBD | TBD | TBD |
| Blanket | +2 | TBD | TBD | TBD | TBD | TBD |
| Blanket | +3 | TBD | TBD | TBD | TBD | TBD |
| Targeted (train Q1 lanes) | +1 | TBD | TBD | TBD | TBD | TBD |
| Targeted (train Q1 lanes) | +2 | TBD | TBD | TBD | TBD | TBD |
| Targeted (train Q1 lanes) | +3 | TBD | TBD | TBD | TBD | TBD |

Source: `06_lane_risk_quartiles.csv` — lanes placed in train-only risk quartile 1: TBD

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
├── README.md                         # this file (English portfolio README, TBD placeholders)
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

---

## 9. What I would do next

1. Replace the single holdout with a rolling-origin backtest across multiple cutoffs (2017-06, 2017-09, 2018-01) to confirm quartile monotonicity is stable.
2. Test **state-pair-specific buffers** instead of a uniform +N days on target lanes (e.g., add buffer proportional to lane transit variance p90 − p50).
3. Add a cost model: value a late order by expected review drop × repeat-purchase elasticity, then choose the buffer that maximizes net value rather than late-rate reduction alone.
4. Parameterize lane volume floors / cutoff dates as pipeline arguments so the analysis can be re-run as a scheduled report.
