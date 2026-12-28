-- =============================================================================
-- 00_load_and_dq.sql
-- Olist Delivery Bottleneck Analysis — Load raw CSVs, build helper views, run DQ
-- Dialect: DuckDB (PostgreSQL-compatible SQL style)
--
-- Expects a SQL variable `data_dir` (set by run_pipeline.py) pointing at the
-- folder that holds the 9 official Kaggle CSVs (olistbr/brazilian-ecommerce).
--
-- Export marker: an "@export:" comment line placed immediately above a SELECT
-- saves that query's result to outputs/tables/<name>.csv.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. RAW LOADS — every column is read exactly as Kaggle ships it (read_csv_auto
--    infers TIMESTAMP / DOUBLE / VARCHAR and strips the UTF-8 BOM).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE raw_orders AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_orders_dataset.csv', header = true);

CREATE OR REPLACE TABLE raw_order_items AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_order_items_dataset.csv', header = true);

CREATE OR REPLACE TABLE raw_order_payments AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_order_payments_dataset.csv', header = true);

CREATE OR REPLACE TABLE raw_order_reviews AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_order_reviews_dataset.csv', header = true);

CREATE OR REPLACE TABLE raw_customers AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_customers_dataset.csv', header = true);

CREATE OR REPLACE TABLE raw_sellers AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_sellers_dataset.csv', header = true);

CREATE OR REPLACE TABLE raw_products AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_products_dataset.csv', header = true);

CREATE OR REPLACE TABLE raw_category_translation AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/product_category_name_translation.csv', header = true);

CREATE OR REPLACE TABLE raw_geolocation AS
SELECT *
FROM read_csv_auto(getvariable('data_dir') || '/olist_geolocation_dataset.csv', header = true);


-- -----------------------------------------------------------------------------
-- 2. GRAIN-SAFE HELPER VIEWS
--    Rationale: the raw tables are NOT at order grain.
--      order_items     -> many rows per order (multi-item, multi-seller)
--      order_payments  -> many rows per order (split payments / vouchers)
--      order_reviews   -> can have >1 review per order
--      geolocation     -> many lat/lng points per zip prefix
--    Joining these raw tables directly fans out GMV, counts and rates.
--    Every helper view below collapses to ONE row per its declared key first.
-- -----------------------------------------------------------------------------

-- 2.1 Zip-prefix centroid: 1 row per 5-digit zip prefix (avoids cartesian blowup
--     when attaching coordinates to orders). Zip codes are zero-padded to 5 chars
--     so BIGINT-inferred and VARCHAR-inferred sources still match the same key.
CREATE OR REPLACE VIEW v_geo_zip AS
SELECT
    LPAD(CAST(geolocation_zip_code_prefix AS VARCHAR), 5, '0') AS zip_prefix,
    AVG(TRY_CAST(geolocation_lat AS DOUBLE)) AS lat,
    AVG(TRY_CAST(geolocation_lng AS DOUBLE)) AS lng,
    COUNT(*) AS n_points
FROM raw_geolocation
GROUP BY 1;

-- 2.2 Order-items rollup: 1 row per order_id.
--     n_items / n_sellers / items_gmv / items_freight / max_shipping_limit_date
--     + "primary" seller and category (most items; tie-break earliest ship limit).
CREATE OR REPLACE VIEW v_order_items_agg AS
WITH item_enriched AS (
    SELECT
        oi.order_id,
        oi.order_item_id,
        oi.seller_id,
        TRY_CAST(oi.shipping_limit_date AS TIMESTAMP) AS shipping_limit_ts,
        COALESCE(TRY_CAST(oi.price AS DOUBLE), 0) AS price,
        COALESCE(TRY_CAST(oi.freight_value AS DOUBLE), 0) AS freight_value,
        COALESCE(ct.product_category_name_english, p.product_category_name, 'unknown') AS category_en
    FROM raw_order_items oi
    LEFT JOIN raw_products p ON oi.product_id = p.product_id
    LEFT JOIN raw_category_translation ct ON p.product_category_name = ct.product_category_name
),
seller_level AS (
    SELECT
        order_id,
        seller_id,
        COUNT(*) AS seller_items,
        MIN(shipping_limit_ts) AS seller_first_limit_ts,
        MAX(shipping_limit_ts) AS seller_max_limit_ts,
        MAX(category_en) AS category_en
    FROM item_enriched
    GROUP BY order_id, seller_id
),
primary_seller AS (
    SELECT
        order_id,
        seller_id,
        category_en,
        ROW_NUMBER() OVER (
            PARTITION BY order_id
            ORDER BY seller_items DESC, seller_first_limit_ts ASC, seller_id ASC
        ) AS rn
    FROM seller_level
)
SELECT
    i.order_id,
    COUNT(*) AS n_items,
    COUNT(DISTINCT i.seller_id) AS n_sellers,
    SUM(i.price) AS items_gmv,
    SUM(i.freight_value) AS items_freight,
    MIN(i.shipping_limit_ts) AS min_shipping_limit_ts,
    MAX(i.shipping_limit_ts) AS max_shipping_limit_ts,
    MAX(ps.seller_id) FILTER (WHERE ps.rn = 1) AS primary_seller_id,
    MAX(ps.category_en) FILTER (WHERE ps.rn = 1) AS primary_category_en
FROM item_enriched i
JOIN primary_seller ps
  ON i.order_id = ps.order_id
 AND ps.rn = 1
GROUP BY i.order_id;

-- 2.3 Order-payments rollup: 1 row per order_id (sum of all payment rows).
CREATE OR REPLACE VIEW v_order_payments_agg AS
SELECT
    order_id,
    SUM(COALESCE(TRY_CAST(payment_value AS DOUBLE), 0)) AS payment_total,
    COUNT(*) AS n_payments
FROM raw_order_payments
GROUP BY order_id;

-- 2.4 Latest review per order: exactly 1 row per order_id.
--     Order: latest survey answer, then latest creation date, then review_id.
CREATE OR REPLACE VIEW v_order_reviews_latest AS
SELECT
    order_id,
    review_id,
    review_score,
    review_creation_date,
    review_answer_timestamp
FROM (
    SELECT
        r.*,
        ROW_NUMBER() OVER (
            PARTITION BY order_id
            ORDER BY review_answer_timestamp DESC NULLS LAST,
                     review_creation_date DESC NULLS LAST,
                     review_id ASC
        ) AS rn
    FROM raw_order_reviews r
) ranked
WHERE rn = 1;

-- 2.5 Clean order-grain base view for all delivered-order analysis.
--     Conventions:
--       * All stage durations in fractional days (epoch seconds / 86400).
--       * is_late compares CALENDAR DATES: delivered DATE > estimated DATE
--         (the Olist estimated date is a midnight timestamp; a parcel delivered
--         later the same calendar day is still on time).
--       * delay_days is signed: > 0 late, 0 = promised timestamp, < 0 early.
--       * delay_calendar_days is the integer calendar-day delay used for buckets.
--       * Orders with missing timestamps or negative stage durations are
--         excluded (counted in 00_dq_negative_durations.csv / 00_dq_cohort_attrition.csv).
CREATE OR REPLACE VIEW v_delivered_orders AS
WITH base AS (
    SELECT
        o.order_id,
        o.customer_id,
        c.customer_unique_id,
        UPPER(TRIM(c.customer_state)) AS customer_state,
        LPAD(CAST(c.customer_zip_code_prefix AS VARCHAR), 5, '0') AS customer_zip,
        i.primary_seller_id,
        UPPER(TRIM(s.seller_state)) AS seller_state,
        LPAD(CAST(s.seller_zip_code_prefix AS VARCHAR), 5, '0') AS seller_zip,
        i.primary_category_en,
        COALESCE(i.n_items, 0) AS n_items,
        COALESCE(i.n_sellers, 0) AS n_sellers,
        COALESCE(i.items_gmv, 0) AS items_gmv,
        COALESCE(i.items_freight, 0) AS items_freight,
        COALESCE(p.payment_total, 0) AS payment_total,
        COALESCE(p.n_payments, 0) AS n_payments,
        r.review_score,
        r.review_creation_date AS review_creation_ts,
        r.review_answer_timestamp AS review_answer_ts,
        TRY_CAST(o.order_purchase_timestamp AS TIMESTAMP) AS purchase_ts,
        TRY_CAST(o.order_approved_at AS TIMESTAMP) AS approved_ts,
        TRY_CAST(o.order_delivered_carrier_date AS TIMESTAMP) AS carrier_ts,
        TRY_CAST(o.order_delivered_customer_date AS TIMESTAMP) AS delivered_ts,
        TRY_CAST(o.order_estimated_delivery_date AS TIMESTAMP) AS estimated_ts,
        i.max_shipping_limit_ts,
        cg.lat AS customer_lat,
        cg.lng AS customer_lng,
        sg.lat AS seller_lat,
        sg.lng AS seller_lng
    FROM raw_orders o
    JOIN raw_customers c ON o.customer_id = c.customer_id
    LEFT JOIN v_order_items_agg i ON o.order_id = i.order_id
    LEFT JOIN raw_sellers s ON i.primary_seller_id = s.seller_id
    LEFT JOIN v_order_payments_agg p ON o.order_id = p.order_id
    LEFT JOIN v_order_reviews_latest r ON o.order_id = r.order_id
    LEFT JOIN v_geo_zip cg
           ON LPAD(CAST(c.customer_zip_code_prefix AS VARCHAR), 5, '0') = cg.zip_prefix
    LEFT JOIN v_geo_zip sg
           ON LPAD(CAST(s.seller_zip_code_prefix AS VARCHAR), 5, '0') = sg.zip_prefix
    WHERE o.order_status = 'delivered'
      AND TRY_CAST(o.order_purchase_timestamp AS TIMESTAMP) IS NOT NULL
      AND TRY_CAST(o.order_approved_at AS TIMESTAMP) IS NOT NULL
      AND TRY_CAST(o.order_delivered_carrier_date AS TIMESTAMP) IS NOT NULL
      AND TRY_CAST(o.order_delivered_customer_date AS TIMESTAMP) IS NOT NULL
      AND TRY_CAST(o.order_estimated_delivery_date AS TIMESTAMP) IS NOT NULL
),
staged AS (
    SELECT
        *,
        EXTRACT(EPOCH FROM (approved_ts - purchase_ts)) / 86400.0 AS approval_lag_days,
        EXTRACT(EPOCH FROM (carrier_ts - approved_ts)) / 86400.0 AS seller_handling_days,
        EXTRACT(EPOCH FROM (delivered_ts - carrier_ts)) / 86400.0 AS carrier_transit_days,
        EXTRACT(EPOCH FROM (delivered_ts - purchase_ts)) / 86400.0 AS total_actual_days,
        EXTRACT(EPOCH FROM (estimated_ts - purchase_ts)) / 86400.0 AS promised_days,
        EXTRACT(EPOCH FROM (delivered_ts - estimated_ts)) / 86400.0 AS delay_days,
        DATEDIFF('day', CAST(estimated_ts AS DATE), CAST(delivered_ts AS DATE)) AS delay_calendar_days,
        CASE
            WHEN max_shipping_limit_ts IS NULL THEN NULL
            WHEN carrier_ts > max_shipping_limit_ts THEN TRUE
            ELSE FALSE
        END AS is_seller_late_handoff,
        COALESCE(
            EXTRACT(EPOCH FROM (max_shipping_limit_ts - approved_ts)) / 86400.0,
            NULL
        ) AS promised_handling_days,
        COALESCE(
            EXTRACT(EPOCH FROM (carrier_ts - max_shipping_limit_ts)) / 86400.0,
            NULL
        ) AS seller_handoff_delay_days,
        COALESCE(
            EXTRACT(EPOCH FROM (estimated_ts - max_shipping_limit_ts)) / 86400.0,
            NULL
        ) AS promised_transit_days,
        CASE
            WHEN seller_state IS NULL OR customer_state IS NULL THEN NULL
            WHEN customer_state = seller_state THEN TRUE
            ELSE FALSE
        END AS same_state,
        (COALESCE(n_sellers, 0) = 1) AS is_single_seller
    FROM base
),
enriched AS (
    SELECT
        *,
        EXTRACT(EPOCH FROM (delivered_ts - carrier_ts)) / 86400.0
            - COALESCE(promised_transit_days, NULL) AS transit_overrun_days,
        CASE
            WHEN customer_lat IS NULL OR seller_lat IS NULL THEN NULL
            ELSE ROUND(
                2 * 6371 * ASIN(SQRT(
                    POWER(SIN(RADIANS(customer_lat - seller_lat) / 2), 2)
                    + COS(RADIANS(seller_lat)) * COS(RADIANS(customer_lat))
                      * POWER(SIN(RADIANS(customer_lng - seller_lng) / 2), 2)
                )), 1)
        END AS lane_distance_km
    FROM staged
)
SELECT
    *,
    CASE WHEN delay_calendar_days > 0 THEN TRUE ELSE FALSE END AS is_late,
    seller_state || ' -> ' || customer_state AS lane_key
FROM enriched
WHERE approval_lag_days >= 0
  AND seller_handling_days >= 0
  AND carrier_transit_days >= 0
  AND promised_days > 0;


-- -----------------------------------------------------------------------------
-- 3. DATA QUALITY (DQ) CHECKS — exported to outputs/tables/00_dq_*.csv
-- -----------------------------------------------------------------------------

-- 3.1 Row counts + primary-key / composite-key duplication per raw table.
--     (Geolocation is intentionally many points per zip; its "key" is a zip prefix.)
-- @export: 00_dq_table_profile.csv
SELECT 'raw_orders' AS table_name, 'order_id' AS key_definition,
       COUNT(*) AS row_count,
       COUNT(DISTINCT order_id) AS distinct_keys,
       COUNT(*) - COUNT(DISTINCT order_id) AS duplicate_key_rows,
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT order_id)) / NULLIF(COUNT(*), 0), 3) AS duplicate_rate_pct
FROM raw_orders
UNION ALL
SELECT 'raw_order_items', 'order_id + order_item_id',
       COUNT(*),
       COUNT(DISTINCT order_id || '|' || CAST(order_item_id AS VARCHAR)),
       COUNT(*) - COUNT(DISTINCT order_id || '|' || CAST(order_item_id AS VARCHAR)),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT order_id || '|' || CAST(order_item_id AS VARCHAR))) / NULLIF(COUNT(*), 0), 3)
FROM raw_order_items
UNION ALL
SELECT 'raw_order_payments', 'order_id + payment_sequential',
       COUNT(*),
       COUNT(DISTINCT order_id || '|' || CAST(payment_sequential AS VARCHAR)),
       COUNT(*) - COUNT(DISTINCT order_id || '|' || CAST(payment_sequential AS VARCHAR)),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT order_id || '|' || CAST(payment_sequential AS VARCHAR))) / NULLIF(COUNT(*), 0), 3)
FROM raw_order_payments
UNION ALL
SELECT 'raw_order_reviews', 'review_id',
       COUNT(*),
       COUNT(DISTINCT review_id),
       COUNT(*) - COUNT(DISTINCT review_id),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT review_id)) / NULLIF(COUNT(*), 0), 3)
FROM raw_order_reviews
UNION ALL
SELECT 'raw_customers', 'customer_id',
       COUNT(*), COUNT(DISTINCT customer_id),
       COUNT(*) - COUNT(DISTINCT customer_id),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT customer_id)) / NULLIF(COUNT(*), 0), 3)
FROM raw_customers
UNION ALL
SELECT 'raw_sellers', 'seller_id',
       COUNT(*), COUNT(DISTINCT seller_id),
       COUNT(*) - COUNT(DISTINCT seller_id),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT seller_id)) / NULLIF(COUNT(*), 0), 3)
FROM raw_sellers
UNION ALL
SELECT 'raw_products', 'product_id',
       COUNT(*), COUNT(DISTINCT product_id),
       COUNT(*) - COUNT(DISTINCT product_id),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT product_id)) / NULLIF(COUNT(*), 0), 3)
FROM raw_products
UNION ALL
SELECT 'raw_category_translation', 'product_category_name',
       COUNT(*), COUNT(DISTINCT product_category_name),
       COUNT(*) - COUNT(DISTINCT product_category_name),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT product_category_name)) / NULLIF(COUNT(*), 0), 3)
FROM raw_category_translation
UNION ALL
SELECT 'raw_geolocation', 'geolocation_zip_code_prefix (not unique by design)',
       COUNT(*), COUNT(DISTINCT geolocation_zip_code_prefix),
       COUNT(*) - COUNT(DISTINCT geolocation_zip_code_prefix),
       ROUND(100.0 * (COUNT(*) - COUNT(DISTINCT geolocation_zip_code_prefix)) / NULLIF(COUNT(*), 0), 3)
FROM raw_geolocation;

-- 3.2 Fan-out risk profile: how many child rows exist per order in each
--     many-to-one table (the reason every join goes through an order-grain view).
-- @export: 00_dq_fanout_risk.csv
WITH child_counts AS (
    SELECT 'order_items' AS child_table, order_id, COUNT(*) AS n_rows
    FROM raw_order_items GROUP BY order_id
    UNION ALL
    SELECT 'order_payments', order_id, COUNT(*)
    FROM raw_order_payments GROUP BY order_id
    UNION ALL
    SELECT 'order_reviews', order_id, COUNT(*)
    FROM raw_order_reviews GROUP BY order_id
)
SELECT
    child_table,
    SUM(n_rows) AS total_child_rows,
    COUNT(*) AS orders_with_child_rows,
    SUM(CASE WHEN n_rows > 1 THEN 1 ELSE 0 END) AS orders_with_multiple_rows,
    ROUND(100.0 * SUM(CASE WHEN n_rows > 1 THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 2) AS pct_orders_with_multiple_rows,
    MAX(n_rows) AS max_rows_per_order
FROM child_counts
GROUP BY child_table
ORDER BY child_table;

-- 3.3 Null reachability of every timestamp the pipeline depends on.
-- @export: 00_dq_timestamp_nullity.csv
SELECT 'olist_orders.order_purchase_timestamp' AS column_name,
       COUNT(*) AS total_rows,
       SUM(CASE WHEN order_purchase_timestamp IS NULL THEN 1 ELSE 0 END) AS null_rows,
       ROUND(100.0 * SUM(CASE WHEN order_purchase_timestamp IS NULL THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 3) AS null_rate_pct
FROM raw_orders
UNION ALL
SELECT 'olist_orders.order_approved_at', COUNT(*),
       SUM(CASE WHEN order_approved_at IS NULL THEN 1 ELSE 0 END),
       ROUND(100.0 * SUM(CASE WHEN order_approved_at IS NULL THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 3)
FROM raw_orders
UNION ALL
SELECT 'olist_orders.order_delivered_carrier_date', COUNT(*),
       SUM(CASE WHEN order_delivered_carrier_date IS NULL THEN 1 ELSE 0 END),
       ROUND(100.0 * SUM(CASE WHEN order_delivered_carrier_date IS NULL THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 3)
FROM raw_orders
UNION ALL
SELECT 'olist_orders.order_delivered_customer_date', COUNT(*),
       SUM(CASE WHEN order_delivered_customer_date IS NULL THEN 1 ELSE 0 END),
       ROUND(100.0 * SUM(CASE WHEN order_delivered_customer_date IS NULL THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 3)
FROM raw_orders
UNION ALL
SELECT 'olist_orders.order_estimated_delivery_date', COUNT(*),
       SUM(CASE WHEN order_estimated_delivery_date IS NULL THEN 1 ELSE 0 END),
       ROUND(100.0 * SUM(CASE WHEN order_estimated_delivery_date IS NULL THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 3)
FROM raw_orders
UNION ALL
SELECT 'olist_order_items.shipping_limit_date', COUNT(*),
       SUM(CASE WHEN shipping_limit_date IS NULL THEN 1 ELSE 0 END),
       ROUND(100.0 * SUM(CASE WHEN shipping_limit_date IS NULL THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 3)
FROM raw_order_items;

-- 3.4 Order-status distribution.
-- @export: 00_dq_order_status_distribution.csv
SELECT
    order_status,
    COUNT(*) AS order_count,
    ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS share_pct
FROM raw_orders
GROUP BY order_status
ORDER BY order_count DESC;

-- 3.5 Negative-duration / timestamp-order anomalies among delivered orders.
-- @export: 00_dq_negative_durations.csv
WITH d AS (
    SELECT *
    FROM raw_orders
    WHERE order_status = 'delivered'
      AND order_purchase_timestamp IS NOT NULL
      AND order_approved_at IS NOT NULL
      AND order_delivered_carrier_date IS NOT NULL
      AND order_delivered_customer_date IS NOT NULL
      AND order_estimated_delivery_date IS NOT NULL
)
SELECT
    COUNT(*) AS delivered_orders_with_all_timestamps,
    SUM(CASE WHEN order_approved_at < order_purchase_timestamp THEN 1 ELSE 0 END) AS approved_before_purchase,
    SUM(CASE WHEN order_delivered_carrier_date < order_approved_at THEN 1 ELSE 0 END) AS carrier_before_approval,
    SUM(CASE WHEN order_delivered_customer_date < order_delivered_carrier_date THEN 1 ELSE 0 END) AS delivered_before_carrier,
    SUM(CASE WHEN order_delivered_customer_date < order_purchase_timestamp THEN 1 ELSE 0 END) AS delivered_before_purchase,
    SUM(CASE WHEN order_estimated_delivery_date <= order_purchase_timestamp THEN 1 ELSE 0 END) AS estimated_not_after_purchase,
    SUM(CASE WHEN CAST(order_delivered_customer_date AS DATE) > CAST(order_estimated_delivery_date AS DATE) THEN 1 ELSE 0 END) AS late_by_calendar_date,
    SUM(CASE WHEN order_delivered_customer_date > order_estimated_delivery_date THEN 1 ELSE 0 END) AS late_by_exact_timestamp
FROM d;

-- 3.6 Cohort attrition: raw delivered -> clean v_delivered_orders cohort.
-- @export: 00_dq_cohort_attrition.csv
WITH delivered AS (
    SELECT
        order_id,
        order_purchase_timestamp,
        order_approved_at,
        order_delivered_carrier_date,
        order_delivered_customer_date,
        order_estimated_delivery_date
    FROM raw_orders
    WHERE order_status = 'delivered'
),
flagged AS (
    SELECT
        order_id,
        (order_purchase_timestamp IS NOT NULL
         AND order_approved_at IS NOT NULL
         AND order_delivered_carrier_date IS NOT NULL
         AND order_delivered_customer_date IS NOT NULL
         AND order_estimated_delivery_date IS NOT NULL) AS has_all_timestamps,
        (order_purchase_timestamp IS NOT NULL
         AND order_approved_at IS NOT NULL
         AND order_delivered_carrier_date IS NOT NULL
         AND order_delivered_customer_date IS NOT NULL
         AND order_estimated_delivery_date IS NOT NULL
         AND order_approved_at >= order_purchase_timestamp
         AND order_delivered_carrier_date >= order_approved_at
         AND order_delivered_customer_date >= order_delivered_carrier_date
         AND order_estimated_delivery_date > order_purchase_timestamp) AS is_clean
    FROM delivered
)
SELECT
    (SELECT COUNT(*) FROM delivered) AS delivered_raw,
    SUM(CASE WHEN has_all_timestamps THEN 1 ELSE 0 END) AS delivered_with_all_timestamps,
    SUM(CASE WHEN is_clean THEN 1 ELSE 0 END) AS delivered_clean_expected,
    SUM(CASE WHEN NOT has_all_timestamps THEN 1 ELSE 0 END) AS excluded_missing_timestamps,
    SUM(CASE WHEN has_all_timestamps AND NOT is_clean THEN 1 ELSE 0 END) AS excluded_negative_duration,
    (SELECT COUNT(*) FROM v_delivered_orders) AS v_delivered_orders_actual
FROM flagged;

-- 3.7 Grain guard: every helper view must be exactly one row per declared key.
-- @export: 00_dq_view_grain_check.csv
SELECT 'v_geo_zip' AS view_name,
       COUNT(*) AS row_count,
       COUNT(DISTINCT zip_prefix) AS distinct_keys,
       (COUNT(*) = COUNT(DISTINCT zip_prefix)) AS grain_ok
FROM v_geo_zip
UNION ALL
SELECT 'v_order_items_agg', COUNT(*), COUNT(DISTINCT order_id),
       (COUNT(*) = COUNT(DISTINCT order_id))
FROM v_order_items_agg
UNION ALL
SELECT 'v_order_payments_agg', COUNT(*), COUNT(DISTINCT order_id),
       (COUNT(*) = COUNT(DISTINCT order_id))
FROM v_order_payments_agg
UNION ALL
SELECT 'v_order_reviews_latest', COUNT(*), COUNT(DISTINCT order_id),
       (COUNT(*) = COUNT(DISTINCT order_id))
FROM v_order_reviews_latest
UNION ALL
SELECT 'v_delivered_orders', COUNT(*), COUNT(DISTINCT order_id),
       (COUNT(*) = COUNT(DISTINCT order_id))
FROM v_delivered_orders;
