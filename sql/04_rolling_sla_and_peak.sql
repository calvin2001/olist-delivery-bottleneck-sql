-- =============================================================================
-- 04_rolling_sla_and_peak.sql
-- Q4 — Daily/Weekly Rolling SLA & Peak-Season Stress
--
-- Every delivered order is assigned to its purchase calendar date (cohort
-- view: all orders placed on that date, with their eventual delivery outcome).
--
--   * 04_daily_rolling_sla.csv : daily orders, daily late rate,
--       7-day rolling late rate (volume-weighted: SUM(late)/SUM(orders) over
--       ROWS BETWEEN 6 PRECEDING AND CURRENT ROW) and 7-day rolling order count.
--       A calendar date spine fills days with zero orders so the 7-day frame is
--       literally 7 calendar days.
--   * 04_weekly_sla_wow.csv : weekly aggregate with WoW order growth and
--       WoW late-rate delta (percentage points) via LAG().
--   * 04_monthly_sla_mom.csv : monthly aggregate with MoM deltas via LAG().
--
-- Outputs:
--   04_daily_rolling_sla.csv
--   04_weekly_sla_wow.csv
--   04_monthly_sla_mom.csv
-- =============================================================================

-- @export: 04_daily_rolling_sla.csv
WITH bounds AS (
    SELECT
        MIN(CAST(purchase_ts AS DATE)) AS min_date,
        MAX(CAST(purchase_ts AS DATE)) AS max_date
    FROM v_delivered_orders
),
date_spine AS (
    SELECT CAST(t.gs AS DATE) AS order_date
    FROM bounds b
    CROSS JOIN generate_series(b.min_date, b.max_date, INTERVAL 1 DAY) AS t(gs)
),
daily AS (
    SELECT
        CAST(purchase_ts AS DATE) AS order_date,
        COUNT(*) AS daily_orders,
        SUM(CASE WHEN is_late THEN 1 ELSE 0 END) AS daily_late_orders
    FROM v_delivered_orders
    GROUP BY 1
),
daily_filled AS (
    SELECT
        sp.order_date,
        COALESCE(d.daily_orders, 0) AS daily_orders,
        COALESCE(d.daily_late_orders, 0) AS daily_late_orders
    FROM date_spine sp
    LEFT JOIN daily d ON sp.order_date = d.order_date
)
SELECT
    order_date,
    daily_orders,
    daily_late_orders,
    ROUND(100.0 * daily_late_orders / NULLIF(daily_orders, 0), 2) AS daily_late_rate_pct,
    SUM(daily_orders) OVER w AS rolling_7d_orders,
    SUM(daily_late_orders) OVER w AS rolling_7d_late_orders,
    ROUND(100.0 * SUM(daily_late_orders) OVER w / NULLIF(SUM(daily_orders) OVER w, 0), 2) AS rolling_7d_late_rate_pct,
    ROUND(SUM(daily_orders) OVER w / 7.0, 1) AS rolling_7d_avg_daily_orders
FROM daily_filled
WINDOW w AS (ORDER BY order_date ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)
ORDER BY order_date;


-- Weekly table with WoW deltas via LAG().
-- days_covered < 7 flags partial weeks at the start/end of the dataset.
-- @export: 04_weekly_sla_wow.csv
WITH bounds AS (
    SELECT
        MIN(CAST(purchase_ts AS DATE)) AS min_date,
        MAX(CAST(purchase_ts AS DATE)) AS max_date
    FROM v_delivered_orders
),
daily AS (
    SELECT
        CAST(purchase_ts AS DATE) AS order_date,
        COUNT(*) AS daily_orders,
        SUM(CASE WHEN is_late THEN 1 ELSE 0 END) AS daily_late_orders
    FROM v_delivered_orders
    GROUP BY 1
),
weekly AS (
    SELECT
        CAST(DATE_TRUNC('week', order_date) AS DATE) AS week_start,
        COUNT(DISTINCT order_date) AS days_with_data,
        SUM(daily_orders) AS weekly_orders,
        SUM(daily_late_orders) AS weekly_late_orders
    FROM daily
    GROUP BY 1
),
weekly_rates AS (
    SELECT
        week_start,
        days_with_data,
        weekly_orders,
        weekly_late_orders,
        CAST(weekly_late_orders AS DOUBLE) / NULLIF(weekly_orders, 0) AS late_rate
    FROM weekly
)
SELECT
    w.week_start,
    (w.days_with_data < 7) AS is_partial_week,
    w.days_with_data,
    w.weekly_orders,
    w.weekly_late_orders,
    ROUND(100.0 * w.late_rate, 2) AS weekly_late_rate_pct,
    ROUND(100.0 * (w.late_rate - LAG(w.late_rate) OVER (ORDER BY w.week_start)), 2) AS wow_late_rate_delta_pp,
    ROUND(100.0 * (w.weekly_orders - LAG(w.weekly_orders) OVER (ORDER BY w.week_start))
          / NULLIF(LAG(w.weekly_orders) OVER (ORDER BY w.week_start), 0), 2) AS wow_orders_growth_pct,
    ROUND(100.0 * AVG(w.late_rate) OVER (
              ORDER BY w.week_start ROWS BETWEEN 3 PRECEDING AND CURRENT ROW), 2) AS rolling_4w_late_rate_pct
FROM weekly_rates w
CROSS JOIN bounds b
ORDER BY w.week_start;


-- Monthly table with MoM deltas via LAG().
-- @export: 04_monthly_sla_mom.csv
WITH monthly AS (
    SELECT
        CAST(DATE_TRUNC('month', purchase_ts) AS DATE) AS month_start,
        COUNT(*) AS monthly_orders,
        SUM(CASE WHEN is_late THEN 1 ELSE 0 END) AS monthly_late_orders,
        ROUND(AVG(total_actual_days), 2) AS avg_actual_days,
        ROUND(AVG(promised_days), 2) AS avg_promised_days
    FROM v_delivered_orders
    GROUP BY 1
),
monthly_rates AS (
    SELECT
        *,
        CAST(monthly_late_orders AS DOUBLE) / NULLIF(monthly_orders, 0) AS late_rate
    FROM monthly
)
SELECT
    month_start,
    monthly_orders,
    monthly_late_orders,
    ROUND(100.0 * late_rate, 2) AS monthly_late_rate_pct,
    ROUND(100.0 * (late_rate - LAG(late_rate) OVER (ORDER BY month_start)), 2) AS mom_late_rate_delta_pp,
    ROUND(100.0 * (monthly_orders - LAG(monthly_orders) OVER (ORDER BY month_start))
          / NULLIF(LAG(monthly_orders) OVER (ORDER BY month_start), 0), 2) AS mom_orders_growth_pct,
    avg_actual_days,
    avg_promised_days
FROM monthly_rates
ORDER BY month_start;
