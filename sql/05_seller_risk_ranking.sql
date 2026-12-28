-- =============================================================================
-- 05_seller_risk_ranking.sql
-- Q5 — Leakage-Free Point-in-Time Seller Risk Tiering
--
-- Goal: rank sellers by delivery risk WITHOUT using any information from the
-- order being scored (or from the future).
--
-- Design:
--   1. single_seller : delivered orders fulfilled by exactly one seller
--                      (primary_seller_id = seller_id, multi-seller orders excluded).
--   2. order_pit     : chronological history per seller; for every order we
--                      compute PRIOR-only stats with the window frame
--                      ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING:
--                        prior_orders    = COUNT(*)
--                        prior_late_rate = AVG(is_late)
--                      Row 1 of each seller has prior_orders = 0 / NULL rate.
--   3. Holdout calibration:
--                        train window : purchase_ts <  DATE '2017-09-01'
--                        test window  : purchase_ts >= DATE '2017-09-01'
--                      Each seller's feature is taken AS OF the cutoff (their
--                      last train order's prior-only stats). Sellers with
--                      prior_orders >= 20 are split into risk quartiles with
--                      NTILE(4) (quartile 1 = highest prior late rate), then
--                      scored on their ACTUAL late rate in the later window.
--   4. Order-level calibration curve: NTILE(10) on prior_late_rate vs the
--      actual late rate of the NEXT order (strictly out-of-time).
--   5. Watchlist: current sellers (as of dataset end, prior_orders >= 20)
--      ranked by point-in-time prior late rate with RANK().
--
-- Outputs:
--   05_risk_quartile_calibration.csv       (holdout quartile calibration)
--   05_prior_rate_decile_next_order.csv    (order-level calibration curve)
--   05_seller_risk_watchlist.csv           (top-50 current risk ranking)
--   05_pit_leakage_check.csv               (window-frame sanity check)
-- =============================================================================

-- Cutoff date used throughout this project for train/test splits:
--   DATE '2017-09-01'  (earlier ~12 months = train, later period = test)

-- 5.1 Holdout quartile calibration.
-- @export: 05_risk_quartile_calibration.csv
WITH params AS (
    SELECT DATE '2017-09-01' AS cutoff_date
),
single_seller AS (
    SELECT
        order_id,
        primary_seller_id AS seller_id,
        purchase_ts,
        is_late,
        items_gmv
    FROM v_delivered_orders
    WHERE is_single_seller
      AND primary_seller_id IS NOT NULL
),
order_pit AS (
    SELECT
        seller_id,
        order_id,
        purchase_ts,
        is_late,
        ROW_NUMBER() OVER w_seq AS order_seq,
        COUNT(*) OVER w_prior AS prior_orders,
        AVG(CASE WHEN is_late THEN 1.0 ELSE 0.0 END) OVER w_prior AS prior_late_rate
    FROM single_seller
    WINDOW
        w_seq   AS (PARTITION BY seller_id ORDER BY purchase_ts, order_id),
        w_prior AS (PARTITION BY seller_id ORDER BY purchase_ts, order_id
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
),
asof_features AS (
    SELECT seller_id, prior_orders, prior_late_rate
    FROM (
        SELECT
            seller_id,
            prior_orders,
            prior_late_rate,
            ROW_NUMBER() OVER (PARTITION BY seller_id ORDER BY purchase_ts DESC, order_id DESC) AS rn_recent
        FROM order_pit
        WHERE purchase_ts < (SELECT cutoff_date FROM params)
    ) latest_train_order
    WHERE rn_recent = 1
),
scored AS (
    SELECT
        seller_id,
        prior_orders,
        prior_late_rate,
        NTILE(4) OVER (ORDER BY prior_late_rate DESC, seller_id) AS risk_quartile
    FROM asof_features
    WHERE prior_orders >= 20
),
test_outcomes AS (
    SELECT
        seller_id,
        COUNT(*) AS test_orders,
        SUM(CASE WHEN is_late THEN 1 ELSE 0 END) AS test_late_orders
    FROM single_seller
    WHERE purchase_ts >= (SELECT cutoff_date FROM params)
    GROUP BY seller_id
),
joined AS (
    SELECT
        sc.seller_id,
        sc.risk_quartile,
        sc.prior_orders,
        sc.prior_late_rate,
        COALESCE(t.test_orders, 0) AS test_orders,
        COALESCE(t.test_late_orders, 0) AS test_late_orders
    FROM scored sc
    LEFT JOIN test_outcomes t ON sc.seller_id = t.seller_id
),
quartile_agg AS (
    SELECT
        risk_quartile,
        COUNT(*) AS n_sellers,
        SUM(prior_orders) AS prior_orders_in_cohort,
        ROUND(100.0 * AVG(prior_late_rate), 2) AS avg_prior_late_rate_pct,
        ROUND(100.0 * MIN(prior_late_rate), 2) AS min_prior_late_rate_pct,
        ROUND(100.0 * MAX(prior_late_rate), 2) AS max_prior_late_rate_pct,
        SUM(test_orders) AS test_orders,
        SUM(test_late_orders) AS test_late_orders,
        ROUND(100.0 * SUM(test_late_orders) / NULLIF(SUM(test_orders), 0), 2) AS realized_test_late_rate_pct
    FROM joined
    GROUP BY risk_quartile
),
test_baseline AS (
    SELECT
        CAST(SUM(test_late_orders) AS DOUBLE) / NULLIF(SUM(test_orders), 0) AS test_late_rate
    FROM test_outcomes
)
SELECT
    q.risk_quartile,
    q.n_sellers,
    q.prior_orders_in_cohort,
    q.avg_prior_late_rate_pct,
    q.min_prior_late_rate_pct,
    q.max_prior_late_rate_pct,
    q.test_orders,
    q.test_late_orders,
    q.realized_test_late_rate_pct,
    ROUND(
        (CAST(q.test_late_orders AS DOUBLE) / NULLIF(q.test_orders, 0)) / NULLIF(b.test_late_rate, 0),
        2
    ) AS lift_vs_test_baseline
FROM quartile_agg q
CROSS JOIN test_baseline b
ORDER BY q.risk_quartile;


-- 5.2 Order-level calibration curve: prior late rate decile vs next-order outcome.
--     Only orders with prior_orders >= 20 (sellers with enough history).
-- @export: 05_prior_rate_decile_next_order.csv
WITH single_seller AS (
    SELECT
        order_id,
        primary_seller_id AS seller_id,
        purchase_ts,
        is_late
    FROM v_delivered_orders
    WHERE is_single_seller
      AND primary_seller_id IS NOT NULL
),
order_pit AS (
    SELECT
        seller_id,
        order_id,
        purchase_ts,
        is_late,
        CASE WHEN is_late THEN 1.0 ELSE 0.0 END AS late_flag,
        COUNT(*) OVER w_prior AS prior_orders,
        AVG(CASE WHEN is_late THEN 1.0 ELSE 0.0 END) OVER w_prior AS prior_late_rate
    FROM single_seller
    WINDOW w_prior AS (PARTITION BY seller_id ORDER BY purchase_ts, order_id
                       ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
),
eligible AS (
    SELECT
        seller_id,
        order_id,
        purchase_ts,
        late_flag,
        prior_orders,
        prior_late_rate
    FROM order_pit
    WHERE prior_orders >= 20
),
deciles AS (
    SELECT
        *,
        NTILE(10) OVER (ORDER BY prior_late_rate ASC, seller_id ASC, purchase_ts ASC, order_id ASC) AS risk_decile
    FROM eligible
)
SELECT
    risk_decile,
    COUNT(*) AS n_orders,
    ROUND(100.0 * AVG(prior_late_rate), 2) AS avg_prior_late_rate_pct,
    ROUND(100.0 * AVG(late_flag), 2) AS next_order_late_rate_pct,
    ROUND(AVG(prior_orders), 1) AS avg_prior_orders
FROM deciles
GROUP BY risk_decile
ORDER BY risk_decile;


-- 5.3 Current seller risk watchlist (as of dataset end, prior_orders >= 20).
--     Point-in-time features only: a seller's LAST order is excluded from its
--     own prior stats (frame ends at 1 PRECEDING), so scores are leakage-free.
-- @export: 05_seller_risk_watchlist.csv
WITH single_seller AS (
    SELECT
        order_id,
        primary_seller_id AS seller_id,
        seller_state,
        purchase_ts,
        is_late,
        items_gmv
    FROM v_delivered_orders
    WHERE is_single_seller
      AND primary_seller_id IS NOT NULL
),
order_pit AS (
    SELECT
        seller_id,
        seller_state,
        order_id,
        purchase_ts,
        COUNT(*) OVER w_prior AS prior_orders,
        AVG(CASE WHEN is_late THEN 1.0 ELSE 0.0 END) OVER w_prior AS prior_late_rate,
        SUM(items_gmv) OVER w_prior AS prior_gmv
    FROM single_seller
    WINDOW w_prior AS (PARTITION BY seller_id ORDER BY purchase_ts, order_id
                       ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
),
latest AS (
    SELECT
        seller_id,
        seller_state,
        prior_orders,
        prior_late_rate,
        prior_gmv,
        ROW_NUMBER() OVER (PARTITION BY seller_id ORDER BY purchase_ts DESC, order_id DESC) AS rn_recent
    FROM order_pit
),
current_scores AS (
    SELECT
        seller_id,
        seller_state,
        prior_orders,
        ROUND(100.0 * prior_late_rate, 2) AS prior_late_rate_pct,
        ROUND(prior_gmv, 2) AS prior_gmv
    FROM latest
    WHERE rn_recent = 1
      AND prior_orders >= 20
)
SELECT
    RANK() OVER (ORDER BY prior_late_rate_pct DESC, prior_orders DESC) AS risk_rank,
    seller_id,
    seller_state,
    prior_orders,
    prior_late_rate_pct,
    prior_gmv
FROM current_scores
ORDER BY risk_rank, prior_orders DESC
LIMIT 50;


-- 5.4 Point-in-time window sanity check: prior_orders must equal order_seq - 1
--     and the first order of every seller must have a NULL prior rate.
-- @export: 05_pit_leakage_check.csv
WITH single_seller AS (
    SELECT
        order_id,
        primary_seller_id AS seller_id,
        purchase_ts,
        is_late
    FROM v_delivered_orders
    WHERE is_single_seller
      AND primary_seller_id IS NOT NULL
),
order_pit AS (
    SELECT
        seller_id,
        order_id,
        ROW_NUMBER() OVER w_seq AS order_seq,
        COUNT(*) OVER w_prior AS prior_orders,
        AVG(CASE WHEN is_late THEN 1.0 ELSE 0.0 END) OVER w_prior AS prior_late_rate
    FROM single_seller
    WINDOW
        w_seq   AS (PARTITION BY seller_id ORDER BY purchase_ts, order_id),
        w_prior AS (PARTITION BY seller_id ORDER BY purchase_ts, order_id
                    ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
)
SELECT
    COUNT(*) AS orders_checked,
    SUM(CASE WHEN prior_orders <> order_seq - 1 THEN 1 ELSE 0 END) AS prior_count_violations,
    SUM(CASE WHEN order_seq = 1 AND prior_late_rate IS NOT NULL THEN 1 ELSE 0 END) AS first_order_not_null_violations,
    SUM(CASE WHEN order_seq > 1 AND prior_late_rate < 0 THEN 1 ELSE 0 END) AS negative_rate_violations
FROM order_pit;
