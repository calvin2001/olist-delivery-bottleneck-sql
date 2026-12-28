-- =============================================================================
-- 02_bottleneck_attribution.sql
-- Q2 — Seller Handling vs Carrier Transit Bottleneck
--
-- Compares late vs on-time orders on:
--   * seller handoff lateness: did the seller hand the parcel to the carrier
--     AFTER shipping_limit_date? (is_seller_late_handoff, seller_handoff_delay_days)
--   * seller handling vs promised handling: seller_handling_days against
--     promised_handling_days (approved -> max shipping_limit_date)
--   * carrier transit vs the transit window that remained after the ship limit
--     (promised_transit_days = shipping_limit -> estimated delivery)
--   * sequential lateness attribution for late orders:
--       seller_attributed  = LEAST(late days, positive seller handoff delay)
--       carrier_attributed = remaining late days after seller portion
--     (seller lateness is counted first, because a late handoff shrinks the
--      carrier's window for the whole remaining journey)
--
-- Also ranks seller_state -> customer_state lanes by late rate with a minimum
-- volume filter (HAVING COUNT(*) >= 100) and RANK() OVER (ORDER BY late_rate).
--
-- Outputs:
--   02_late_vs_ontime_bottleneck.csv
--   02_late_order_root_cause_mix.csv
--   02_delayed_lanes_ranking.csv
-- =============================================================================

-- @export: 02_late_vs_ontime_bottleneck.csv
WITH classified AS (
    SELECT
        CASE WHEN is_late THEN 'late' ELSE 'on_time' END AS promise_outcome,
        order_id,
        is_late,
        is_seller_late_handoff,
        approval_lag_days,
        seller_handling_days,
        promised_handling_days,
        seller_handoff_delay_days,
        GREATEST(COALESCE(seller_handoff_delay_days, 0), 0) AS seller_handoff_late_days,
        carrier_transit_days,
        promised_transit_days,
        transit_overrun_days,
        CASE WHEN is_late THEN GREATEST(delay_days, 0) ELSE 0 END AS late_days,
        CASE
            WHEN is_late THEN LEAST(GREATEST(COALESCE(seller_handoff_delay_days, 0), 0), GREATEST(delay_days, 0))
            ELSE 0
        END AS seller_attributed_delay_days,
        CASE
            WHEN is_late THEN GREATEST(delay_days, 0)
                              - LEAST(GREATEST(COALESCE(seller_handoff_delay_days, 0), 0), GREATEST(delay_days, 0))
            ELSE 0
        END AS carrier_attributed_delay_days
    FROM v_delivered_orders
)
SELECT
    promise_outcome,
    COUNT(*) AS n_orders,
    SUM(CASE WHEN is_seller_late_handoff THEN 1 ELSE 0 END) AS n_seller_late_handoff,
    ROUND(100.0 * AVG(CASE WHEN is_seller_late_handoff THEN 1.0 ELSE 0.0 END), 2) AS pct_seller_late_handoff,
    ROUND(AVG(approval_lag_days), 2) AS avg_approval_lag_days,
    ROUND(AVG(seller_handling_days), 2) AS avg_seller_handling_days,
    ROUND(AVG(promised_handling_days), 2) AS avg_promised_handling_days,
    ROUND(AVG(seller_handoff_late_days), 2) AS avg_seller_handoff_late_days,
    ROUND(AVG(promised_transit_days), 2) AS avg_promised_transit_days,
    ROUND(AVG(carrier_transit_days), 2) AS avg_carrier_transit_days,
    ROUND(AVG(transit_overrun_days), 2) AS avg_transit_overrun_days,
    ROUND(AVG(late_days), 2) AS avg_late_days,
    ROUND(AVG(seller_attributed_delay_days), 2) AS avg_seller_attributed_delay_days,
    ROUND(AVG(carrier_attributed_delay_days), 2) AS avg_carrier_attributed_delay_days
FROM classified
GROUP BY promise_outcome
ORDER BY CASE promise_outcome WHEN 'on_time' THEN 1 ELSE 2 END;


-- Root-cause mix among LATE orders only.
-- driver_class rule: a side is a "driver" when it contributes > 0.5 day.
-- @export: 02_late_order_root_cause_mix.csv
WITH late_orders AS (
    SELECT
        order_id,
        GREATEST(delay_days, 0) AS late_days,
        LEAST(GREATEST(COALESCE(seller_handoff_delay_days, 0), 0), GREATEST(delay_days, 0)) AS seller_attributed_delay_days,
        GREATEST(delay_days, 0)
            - LEAST(GREATEST(COALESCE(seller_handoff_delay_days, 0), 0), GREATEST(delay_days, 0)) AS carrier_attributed_delay_days
    FROM v_delivered_orders
    WHERE is_late
),
driver AS (
    SELECT
        order_id,
        late_days,
        seller_attributed_delay_days,
        carrier_attributed_delay_days,
        CASE
            WHEN seller_attributed_delay_days > 0.5 AND carrier_attributed_delay_days > 0.5 THEN 'both_shared'
            WHEN seller_attributed_delay_days > 0.5 THEN 'seller_handoff_only'
            WHEN carrier_attributed_delay_days > 0.5 THEN 'carrier_transit_only'
            ELSE 'same_day_boundary'
        END AS driver_class
    FROM late_orders
)
SELECT
    driver_class,
    COUNT(*) AS n_late_orders,
    ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS share_of_late_orders_pct,
    ROUND(AVG(late_days), 2) AS avg_late_days,
    ROUND(AVG(seller_attributed_delay_days), 2) AS avg_seller_attributed_days,
    ROUND(AVG(carrier_attributed_delay_days), 2) AS avg_carrier_attributed_days
FROM driver
GROUP BY driver_class
ORDER BY n_late_orders DESC;


-- Lane ranking: seller_state -> customer_state, minimum 100 delivered orders.
-- @export: 02_delayed_lanes_ranking.csv
WITH lane_stats AS (
    SELECT
        seller_state,
        customer_state,
        COUNT(*) AS n_orders,
        SUM(CASE WHEN is_late THEN 1 ELSE 0 END) AS n_late_orders,
        AVG(CASE WHEN is_late THEN 1.0 ELSE 0.0 END) AS late_rate,
        AVG(delay_days) AS avg_delay_days_all,
        AVG(CASE WHEN is_late THEN delay_days END) AS avg_delay_days_when_late,
        AVG(seller_handoff_delay_days) AS avg_seller_handoff_delay_days,
        AVG(carrier_transit_days) AS avg_carrier_transit_days,
        AVG(promised_days) AS avg_promised_days,
        AVG(lane_distance_km) AS avg_distance_km
    FROM v_delivered_orders
    WHERE seller_state IS NOT NULL
      AND customer_state IS NOT NULL
    GROUP BY seller_state, customer_state
    HAVING COUNT(*) >= 100
)
SELECT
    RANK() OVER (ORDER BY late_rate DESC) AS late_rate_rank,
    seller_state,
    customer_state,
    seller_state || ' -> ' || customer_state AS lane,
    n_orders,
    n_late_orders,
    ROUND(100.0 * late_rate, 2) AS late_rate_pct,
    ROUND(avg_delay_days_all, 2) AS avg_delay_days_all,
    ROUND(avg_delay_days_when_late, 2) AS avg_delay_days_when_late,
    ROUND(avg_seller_handoff_delay_days, 2) AS avg_seller_handoff_delay_days,
    ROUND(avg_carrier_transit_days, 2) AS avg_carrier_transit_days,
    ROUND(avg_promised_days, 2) AS avg_promised_days,
    ROUND(avg_distance_km, 1) AS avg_distance_km
FROM lane_stats
ORDER BY late_rate DESC, n_orders DESC
LIMIT 25;
