-- =============================================================================
-- 01_stage_lead_time.sql
-- Q1 — End-to-End Lead Time Decomposition (delivered orders)
--
-- Decomposes every delivered order into the four clocks a customer feels:
--   approval_lag      purchase  -> payment approved
--   seller_handling   approved  -> handed to carrier
--   carrier_transit   carrier   -> delivered to customer
--   total_actual      purchase  -> delivered to customer
-- plus promised_days (purchase -> estimated delivery) and delay_days
-- (delivered -> estimated; > 0 = late, fractional days).
--
-- Reports mean, p50, p90, p95 via PERCENTILE_CONT (ordered-set aggregate),
-- overall and split by same_state vs cross_state (primary seller state vs
-- customer state).
--
-- Outputs:
--   01_stage_lead_time_by_geo_split.csv   (scope: overall / same_state / cross_state)
--   01_stage_lead_time_by_outcome.csv     (scope: on_time / late, used by chart 1)
-- =============================================================================

-- @export: 01_stage_lead_time_by_geo_split.csv
WITH scoped AS (
    SELECT
        order_id,
        'overall' AS geo_scope,
        approval_lag_days,
        seller_handling_days,
        carrier_transit_days,
        total_actual_days,
        promised_days,
        delay_days
    FROM v_delivered_orders
    UNION ALL
    SELECT
        order_id,
        CASE WHEN same_state THEN 'same_state' ELSE 'cross_state' END AS geo_scope,
        approval_lag_days,
        seller_handling_days,
        carrier_transit_days,
        total_actual_days,
        promised_days,
        delay_days
    FROM v_delivered_orders
),
long_stage AS (
    SELECT
        s.geo_scope,
        st.stage,
        st.stage_sort,
        st.days
    FROM scoped s
    CROSS JOIN LATERAL (
        SELECT 'approval_lag' AS stage, 1 AS stage_sort, s.approval_lag_days AS days
        UNION ALL SELECT 'seller_handling', 2, s.seller_handling_days
        UNION ALL SELECT 'carrier_transit', 3, s.carrier_transit_days
        UNION ALL SELECT 'total_actual', 4, s.total_actual_days
        UNION ALL SELECT 'promised', 5, s.promised_days
        UNION ALL SELECT 'delay', 6, s.delay_days
    ) st
)
SELECT
    geo_scope,
    stage,
    COUNT(*) AS n_orders,
    ROUND(AVG(days), 3) AS mean_days,
    ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY days), 3) AS p50_days,
    ROUND(PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY days), 3) AS p90_days,
    ROUND(PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY days), 3) AS p95_days
FROM long_stage
GROUP BY geo_scope, stage, stage_sort
ORDER BY
    CASE geo_scope WHEN 'overall' THEN 0 WHEN 'same_state' THEN 1 ELSE 2 END,
    stage_sort;


-- Same decomposition split by promise outcome (on_time vs late) — chart 1 input.
-- @export: 01_stage_lead_time_by_outcome.csv
WITH scoped AS (
    SELECT
        order_id,
        CASE WHEN is_late THEN 'late' ELSE 'on_time' END AS promise_outcome,
        approval_lag_days,
        seller_handling_days,
        carrier_transit_days,
        total_actual_days,
        promised_days,
        delay_days
    FROM v_delivered_orders
),
long_stage AS (
    SELECT
        s.promise_outcome,
        st.stage,
        st.stage_sort,
        st.days
    FROM scoped s
    CROSS JOIN LATERAL (
        SELECT 'approval_lag' AS stage, 1 AS stage_sort, s.approval_lag_days AS days
        UNION ALL SELECT 'seller_handling', 2, s.seller_handling_days
        UNION ALL SELECT 'carrier_transit', 3, s.carrier_transit_days
        UNION ALL SELECT 'total_actual', 4, s.total_actual_days
        UNION ALL SELECT 'promised', 5, s.promised_days
        UNION ALL SELECT 'delay', 6, s.delay_days
    ) st
)
SELECT
    promise_outcome,
    stage,
    COUNT(*) AS n_orders,
    ROUND(AVG(days), 3) AS mean_days,
    ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY days), 3) AS p50_days,
    ROUND(PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY days), 3) AS p90_days,
    ROUND(PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY days), 3) AS p95_days
FROM long_stage
GROUP BY promise_outcome, stage, stage_sort
ORDER BY
    CASE promise_outcome WHEN 'on_time' THEN 0 ELSE 1 END,
    stage_sort;
