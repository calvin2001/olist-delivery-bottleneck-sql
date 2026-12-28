-- =============================================================================
-- 06_promise_buffer_simulation.sql
-- Q6 — Counterfactual SLA Promise-Buffer Tradeoff
--
-- Question: if Olist padded the promised delivery date, how much late volume
-- would be avoided, and what would it cost in customer experience?
--
-- Design (out-of-time, no look-ahead):
--   * Lane = seller_state -> customer_state (primary seller state).
--   * Cutoff = DATE '2017-09-01' (same split as 05).
--       TRAIN = orders purchased BEFORE  cutoff  -> learn lane risk
--       TEST  = orders purchased ON/AFTER cutoff -> simulate policies
--   * Lane risk: train late rate per lane, lanes with >= 30 train orders,
--     NTILE(4) on train late rate (quartile 1 = highest-late lanes).
--     Lanes not seen in train (or below the volume floor) are NEVER targeted.
--
-- Policies evaluated on TEST orders:
--   baseline                  : no buffer
--   blanket_0..3              : +0/+1/+2/+3 days added to every promise
--   targeted_high_late_lanes  : +0/+1/+2/+3 days ONLY for train quartile-1 lanes
--
-- Metrics:
--   simulated_late_rate_pct      = % of test orders delivered after buffered date
--                                  (calendar-date comparison, same as is_late)
--   late_order_reduction_pct     = % fewer late orders than baseline
--   avg_promised_days_added      = average buffer added per test order
--                                  (customer-experience cost: a looser promise)
--
-- Outputs:
--   06_promise_buffer_simulation.csv
--   06_lane_risk_quartiles.csv
-- =============================================================================

-- @export: 06_promise_buffer_simulation.csv
WITH params AS (
    SELECT DATE '2017-09-01' AS cutoff_date
),
train_lanes AS (
    SELECT
        seller_state,
        customer_state,
        COUNT(*) AS train_orders,
        AVG(CASE WHEN is_late THEN 1.0 ELSE 0.0 END) AS train_late_rate
    FROM v_delivered_orders
    WHERE purchase_ts < (SELECT cutoff_date FROM params)
      AND seller_state IS NOT NULL
      AND customer_state IS NOT NULL
    GROUP BY seller_state, customer_state
    HAVING COUNT(*) >= 30
),
lane_risk AS (
    SELECT
        seller_state,
        customer_state,
        train_orders,
        train_late_rate,
        NTILE(4) OVER (ORDER BY train_late_rate DESC, seller_state, customer_state) AS train_lane_quartile
    FROM train_lanes
),
test_orders AS (
    SELECT
        o.order_id,
        CAST(o.estimated_ts AS DATE) AS estimated_date,
        CAST(o.delivered_ts AS DATE) AS delivered_date,
        o.is_late,
        COALESCE(lr.train_lane_quartile, 4) AS lane_risk_quartile,
        (lr.seller_state IS NOT NULL) AS is_lane_rated
    FROM v_delivered_orders o
    LEFT JOIN lane_risk lr
           ON o.seller_state = lr.seller_state
          AND o.customer_state = lr.customer_state
    WHERE o.purchase_ts >= (SELECT cutoff_date FROM params)
),
policies AS (
    SELECT 'baseline' AS policy_family, 0 AS buffer_days
    UNION ALL SELECT 'blanket', 1
    UNION ALL SELECT 'blanket', 2
    UNION ALL SELECT 'blanket', 3
    UNION ALL SELECT 'targeted_high_late_lanes', 1
    UNION ALL SELECT 'targeted_high_late_lanes', 2
    UNION ALL SELECT 'targeted_high_late_lanes', 3
),
sim_base AS (
    SELECT
        p.policy_family,
        p.buffer_days,
        t.order_id,
        t.is_late,
        CASE
            WHEN p.policy_family = 'blanket' THEN p.buffer_days
            WHEN p.policy_family = 'targeted_high_late_lanes' AND t.lane_risk_quartile = 1 THEN p.buffer_days
            ELSE 0
        END AS buffer_added_days,
        t.estimated_date,
        t.delivered_date
    FROM test_orders t
    CROSS JOIN policies p
),
simulated AS (
    SELECT
        policy_family,
        buffer_days,
        order_id,
        is_late,
        buffer_added_days,
        CASE WHEN delivered_date > estimated_date + buffer_added_days THEN 1 ELSE 0 END AS is_late_sim
    FROM sim_base
),
policy_agg AS (
    SELECT
        policy_family,
        buffer_days,
        COUNT(*) AS n_test_orders,
        SUM(is_late) AS n_late_baseline,
        SUM(is_late_sim) AS n_late_sim,
        AVG(CASE WHEN is_late_sim = 1 THEN 1.0 ELSE 0.0 END) AS late_rate_sim,
        SUM(CASE WHEN buffer_added_days > 0 THEN 1 ELSE 0 END) AS n_orders_buffered,
        AVG(buffer_added_days) AS avg_buffer_added_days
    FROM simulated
    GROUP BY policy_family, buffer_days
),
baseline AS (
    SELECT late_rate_sim
    FROM policy_agg
    WHERE policy_family = 'baseline'
)
SELECT
    p.policy_family,
    p.buffer_days,
    p.n_test_orders,
    p.n_late_baseline,
    p.n_late_sim,
    ROUND(100.0 * p.late_rate_sim, 2) AS simulated_late_rate_pct,
    ROUND(100.0 * (b.late_rate_sim - p.late_rate_sim) / NULLIF(b.late_rate_sim, 0), 2) AS late_order_reduction_pct,
    p.n_orders_buffered,
    ROUND(100.0 * p.n_orders_buffered / NULLIF(p.n_test_orders, 0), 2) AS pct_orders_buffered,
    ROUND(p.avg_buffer_added_days, 3) AS avg_promised_days_added,
    ROUND(p.late_rate_sim / NULLIF(b.late_rate_sim, 0), 3) AS late_rate_index_vs_baseline
FROM policy_agg p
CROSS JOIN baseline b
ORDER BY
    CASE p.policy_family
        WHEN 'baseline' THEN 0
        WHEN 'blanket' THEN 1
        ELSE 2
    END,
    p.buffer_days;


-- Lane risk quartiles learned from the TRAIN window only.
-- @export: 06_lane_risk_quartiles.csv
WITH params AS (
    SELECT DATE '2017-09-01' AS cutoff_date
),
train_lanes AS (
    SELECT
        seller_state,
        customer_state,
        COUNT(*) AS train_orders,
        AVG(CASE WHEN is_late THEN 1.0 ELSE 0.0 END) AS train_late_rate
    FROM v_delivered_orders
    WHERE purchase_ts < (SELECT cutoff_date FROM params)
      AND seller_state IS NOT NULL
      AND customer_state IS NOT NULL
    GROUP BY seller_state, customer_state
    HAVING COUNT(*) >= 30
),
lane_risk AS (
    SELECT
        seller_state,
        customer_state,
        train_orders,
        train_late_rate,
        NTILE(4) OVER (ORDER BY train_late_rate DESC, seller_state, customer_state) AS train_lane_quartile
    FROM train_lanes
)
SELECT
    train_lane_quartile,
    COUNT(*) AS n_lanes,
    SUM(train_orders) AS train_orders,
    ROUND(100.0 * MIN(train_late_rate), 2) AS min_train_late_rate_pct,
    ROUND(100.0 * AVG(train_late_rate), 2) AS avg_train_late_rate_pct,
    ROUND(100.0 * MAX(train_late_rate), 2) AS max_train_late_rate_pct,
    STRING_AGG(
        seller_state || ' -> ' || customer_state || ' (' || CAST(ROUND(100.0 * train_late_rate, 1) AS VARCHAR) || '%)',
        ', ' ORDER BY train_late_rate DESC
    ) FILTER (WHERE train_lane_quartile = 1) AS top_lanes_quartile_1
FROM lane_risk
GROUP BY train_lane_quartile
ORDER BY train_lane_quartile;
