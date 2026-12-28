-- =============================================================================
-- 03_review_and_revenue_impact.sql
-- Q3 — Cost of Lateness: Review Score & Revenue at Risk
--
-- Buckets delivered orders by integer calendar-day delay vs the promised
-- delivery date (v_delivered_orders.delay_calendar_days, positive = late):
--
--   early_4p    <= -4 days early
--   early_1_3   -3 to -1 days early
--   on_time      0 days (delivered on or before the promised calendar date)
--   late_1_2     1 to 2 days late
--   late_3_7     3 to 7 days late
--   late_8p     >= 8 days late
--
-- GRAIN DISCIPLINE: v_delivered_orders is 1 row per order_id, with
-- payment_total already summed across payment rows and items_freight already
-- summed across item rows. Every monetary column below is therefore
-- deduplicated — it is NOT fanned out across items, payments or reviews.
--
-- Output:
--   03_delay_bucket_impact.csv
-- =============================================================================

-- @export: 03_delay_bucket_impact.csv
WITH bucketed AS (
    SELECT
        order_id,
        review_score,
        payment_total,
        items_gmv,
        items_freight,
        delay_calendar_days,
        CASE
            WHEN delay_calendar_days <= -4 THEN 'early_4p'
            WHEN delay_calendar_days BETWEEN -3 AND -1 THEN 'early_1_3'
            WHEN delay_calendar_days = 0 THEN 'on_time'
            WHEN delay_calendar_days BETWEEN 1 AND 2 THEN 'late_1_2'
            WHEN delay_calendar_days BETWEEN 3 AND 7 THEN 'late_3_7'
            ELSE 'late_8p'
        END AS delay_bucket,
        CASE
            WHEN delay_calendar_days <= -4 THEN 1
            WHEN delay_calendar_days BETWEEN -3 AND -1 THEN 2
            WHEN delay_calendar_days = 0 THEN 3
            WHEN delay_calendar_days BETWEEN 1 AND 2 THEN 4
            WHEN delay_calendar_days BETWEEN 3 AND 7 THEN 5
            ELSE 6
        END AS bucket_sort
    FROM v_delivered_orders
)
SELECT
    delay_bucket,
    bucket_sort,
    COUNT(*) AS n_orders,
    ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS share_of_orders_pct,
    COUNT(review_score) AS n_reviewed_orders,
    ROUND(AVG(review_score), 3) AS avg_review_score,
    ROUND(100.0 * COUNT(*) FILTER (WHERE review_score = 1) / NULLIF(COUNT(review_score), 0), 2) AS pct_1_star,
    ROUND(100.0 * COUNT(*) FILTER (WHERE review_score <= 2) / NULLIF(COUNT(review_score), 0), 2) AS pct_le_2_star,
    ROUND(COALESCE(SUM(payment_total), 0), 2) AS gmv_total,
    ROUND(100.0 * COALESCE(SUM(payment_total), 0) / NULLIF(SUM(SUM(payment_total)) OVER (), 0), 2) AS gmv_share_pct,
    ROUND(COALESCE(AVG(payment_total), 0), 2) AS avg_order_gmv,
    ROUND(COALESCE(SUM(items_freight), 0), 2) AS items_freight_total,
    ROUND(100.0 * COALESCE(SUM(items_freight), 0) / NULLIF(SUM(payment_total), 0), 2) AS freight_pct_of_gmv
FROM bucketed
GROUP BY delay_bucket, bucket_sort
ORDER BY bucket_sort;
