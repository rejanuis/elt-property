/*
  mart_monthly_occupancy
  ----------------------
  Calculates monthly occupancy rate per property.

  Occupancy Rate =  occupied_room_nights
                   ------------------------------------ x 100
                   available_rooms x days_in_month

  Definitions
  -----------
  available_rooms:   Count of rooms belonging to the property that were NOT
                     deleted before the month started. Full-month convention:
                     a room active at any point in the month counts for the
                     whole month (standard co-living KPI practice).

  occupied_room_nights: Sum of tenancy nights (hotel checkout convention:
                     check_out_date is departure, not a billed night) that
                     fall within the calendar month. Only tenancies on
                     *active* (non-deleted) rooms in the property's active
                     lease window are counted -- this prevents anomalous data
                     (e.g. t_009 on deleted r_201, t_016 past deleted p_003)
                     from inflating the numerator.

  Property active window: A property appears in a month only when its lease
  covers the month AND it was not soft-deleted before the month started.

  Data quality anomalies handled:
    - t_006 checkout past property lease end (+15d): nights after lease end
      are simply not counted because the property has no active_properties row
      for that month.
    - t_009 on deleted r_201 (checkout +59d after room deletion): filtered by
      room active check in occupied_nights.
    - t_010 / t_011 double-booking on r_202 (6-night overlap Jun 2025):
      both are counted; occupancy for that room will exceed 100% in June,
      surfacing the anomaly for investigation.
    - t_016 past deleted p_003 (+61d after property deletion): filtered by
      property active window join in occupied_nights.

  Date range: 2025-01 to 2026-06 (covers all tenancy data plus buffer).
*/

WITH

-- ── 1. Date spine: one row per calendar month ──────────────────────────────
months AS (
    SELECT
        month_start,
        LAST_DAY(month_start)                                   AS month_end,
        DATE_DIFF(
            LAST_DAY(month_start),
            month_start,
            DAY
        ) + 1                                                   AS days_in_month
    FROM UNNEST(
        GENERATE_DATE_ARRAY('2025-01-01', '2026-06-01', INTERVAL 1 MONTH)
    ) AS month_start
),

-- ── 2. Properties active in each month ────────────────────────────────────
active_properties AS (
    SELECT
        p.property_id,
        p.property_name,
        p.city,
        m.month_start,
        m.month_end,
        m.days_in_month
    FROM {{ ref('stg_properties') }}    p
    CROSS JOIN months                   m
    WHERE
        -- lease covers the month
        p.lease_start_date <= m.month_end
        AND p.lease_end_date >= m.month_start
        -- property not deleted before the month started
        AND (p.deleted_at IS NULL OR p.deleted_at > m.month_start)
),

-- ── 3. Rooms available per property per month ──────────────────────────────
available_rooms AS (
    SELECT
        r.property_id,
        ap.month_start,
        COUNT(r.room_id)                                        AS available_rooms
    FROM {{ ref('stg_rooms') }}         r
    JOIN active_properties              ap
        ON r.property_id = ap.property_id
    WHERE
        -- room not deleted before the month started
        r.deleted_at IS NULL OR r.deleted_at > ap.month_start
    GROUP BY 1, 2
),

-- ── 4. Occupied room-nights per property per month ─────────────────────────
-- Hotel convention: check_out_date is departure day (not a billable night).
-- Nights in month = LEAST(check_out, next day after month_end)
--                 - GREATEST(check_in, month_start)
--
-- Critical: join to active_properties so that:
--   (a) occupied nights are only counted within the property's active lease
--       window (handles t_006 past property lease end, t_016 past p_003 deletion)
--   (b) room deletion is checked so a tenancy on a deleted room does not
--       inflate the numerator (handles t_009 on r_201 after Dec-31 deletion)
occupied_nights AS (
    SELECT
        r.property_id,
        ap.month_start,
        SUM(
            DATE_DIFF(
                LEAST(t.check_out_date,
                      DATE_ADD(ap.month_end, INTERVAL 1 DAY)),  -- exclusive upper bound
                GREATEST(t.check_in_date, ap.month_start),
                DAY
            )
        )                                                       AS occupied_nights
    FROM {{ ref('stg_tenancies') }}     t
    JOIN {{ ref('stg_rooms') }}         r   ON t.room_id    = r.room_id
    -- anchor to the property's active months only
    JOIN active_properties              ap  ON r.property_id = ap.property_id
        AND t.check_in_date  <  DATE_ADD(ap.month_end, INTERVAL 1 DAY)
        AND t.check_out_date >  ap.month_start
    WHERE
        -- exclude tenancies on rooms that were deleted before this month started
        r.deleted_at IS NULL OR r.deleted_at > ap.month_start
    GROUP BY 1, 2
),

-- ── 5. Overlap nights per property per month (double-booking contribution) ─
-- Counts how many of the occupied_nights come from overlapping tenancies.
-- overlap_start = GREATEST(t1.check_in, t2.check_in)
-- overlap_end   = LEAST(t1.check_out, t2.check_out)  [exclusive]
-- Only pairs where both rooms are active in that month are considered.
overlap_nights AS (
    SELECT
        r.property_id,
        ap.month_start,
        SUM(
            DATE_DIFF(
                LEAST(
                    LEAST(a.check_out_date, b.check_out_date),
                    DATE_ADD(ap.month_end, INTERVAL 1 DAY)
                ),
                GREATEST(
                    GREATEST(a.check_in_date, b.check_in_date),
                    ap.month_start
                ),
                DAY
            )
        )                                                       AS overlap_nights
    FROM {{ ref('stg_tenancies') }}     a
    JOIN {{ ref('stg_tenancies') }}     b
        ON  a.room_id = b.room_id
        AND a.tenancy_id < b.tenancy_id          -- canonical pair, no duplicates
        AND a.check_in_date  < b.check_out_date  -- overlap exists
        AND a.check_out_date > b.check_in_date
    JOIN {{ ref('stg_rooms') }}         r   ON a.room_id     = r.room_id
    JOIN active_properties              ap  ON r.property_id  = ap.property_id
        -- overlap window intersects the month
        AND GREATEST(a.check_in_date, b.check_in_date) < DATE_ADD(ap.month_end, INTERVAL 1 DAY)
        AND LEAST(a.check_out_date,   b.check_out_date) > ap.month_start
    WHERE r.deleted_at IS NULL OR r.deleted_at > ap.month_start
    GROUP BY 1, 2
),

-- ── 6. Final assembly ──────────────────────────────────────────────────────
final AS (
    SELECT
        ap.property_id,
        ap.property_name,
        ap.city,
        ap.month_start,
        FORMAT_DATE('%Y-%m', ap.month_start)                    AS month,
        ar.available_rooms,
        ap.days_in_month,
        ar.available_rooms * ap.days_in_month                   AS total_available_nights,
        COALESCE(on_.occupied_nights, 0)                        AS occupied_nights,

        -- Raw occupancy: may exceed 100% when double bookings exist.
        -- Use this metric in the anomaly-detection view in Looker Studio.
        ROUND(
            SAFE_DIVIDE(
                COALESCE(on_.occupied_nights, 0),
                ar.available_rooms * ap.days_in_month
            ) * 100,
            2
        )                                                       AS occupancy_rate_pct,

        -- Nights attributable to double bookings in this month (0 if none).
        -- Shown as a separate bar/annotation in Looker Studio.
        COALESCE(ov_.overlap_nights, 0)                         AS double_booked_nights,

        -- Adjusted occupancy: subtracts the double-counted overlap nights
        -- from the numerator so the rate stays <= 100%.
        -- Use this as the primary KPI in Looker Studio.
        ROUND(
            SAFE_DIVIDE(
                GREATEST(
                    COALESCE(on_.occupied_nights, 0)
                    - COALESCE(ov_.overlap_nights, 0),
                    0
                ),
                ar.available_rooms * ap.days_in_month
            ) * 100,
            2
        )                                                       AS adjusted_occupancy_rate_pct,

        -- Flag months that contain anomalies
        CASE
            WHEN COALESCE(ov_.overlap_nights, 0) > 0 THEN TRUE
            ELSE FALSE
        END                                                     AS has_double_booking

    FROM active_properties              ap
    JOIN available_rooms                ar
        ON ap.property_id = ar.property_id
        AND ap.month_start = ar.month_start
    LEFT JOIN occupied_nights           on_
        ON ap.property_id = on_.property_id
        AND ap.month_start = on_.month_start
    LEFT JOIN overlap_nights            ov_
        ON ap.property_id = ov_.property_id
        AND ap.month_start = ov_.month_start
)

SELECT
    property_id,
    property_name,
    city,
    month_start,
    month,
    available_rooms,
    days_in_month,
    total_available_nights,
    occupied_nights,
    double_booked_nights,
    occupancy_rate_pct,
    adjusted_occupancy_rate_pct,
    has_double_booking
FROM final
ORDER BY month_start, property_name
