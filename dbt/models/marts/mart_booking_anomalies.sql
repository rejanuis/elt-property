/*
  mart_booking_anomalies
  ----------------------
  Surfaces all data quality anomalies found in tenancy/room/property relations.
  Designed to be used as an alert table in Looker Studio alongside the main
  occupancy chart -- so anomalies are visible without distorting the KPI.

  Anomaly types included
  ----------------------
  DOUBLE_BOOKING       : Two active tenancies on the same room have overlapping
                         dates (physically impossible for one room).
  CHECKOUT_PAST_LEASE  : A tenancy's checkout date exceeds the property's
                         lease_end_date.
  TENANCY_PAST_DELETION: An active tenancy extends past the soft-deletion date
                         of its room or property.
*/

WITH

-- ── 1. Double bookings: all overlapping active-tenancy pairs per room ──────
double_bookings AS (
    SELECT
        'DOUBLE_BOOKING'                                    AS anomaly_type,
        a.room_id,
        r.property_id,
        p.property_name,
        a.tenancy_id                                        AS tenancy_id_1,
        b.tenancy_id                                        AS tenancy_id_2,
        a.check_in_date                                     AS t1_check_in,
        a.check_out_date                                    AS t1_check_out,
        b.check_in_date                                     AS t2_check_in,
        b.check_out_date                                    AS t2_check_out,
        -- actual overlap window
        GREATEST(a.check_in_date, b.check_in_date)          AS overlap_start,
        LEAST(a.check_out_date,   b.check_out_date)         AS overlap_end,
        DATE_DIFF(
            LEAST(a.check_out_date,   b.check_out_date),
            GREATEST(a.check_in_date, b.check_in_date),
            DAY
        )                                                   AS overlap_nights,
        'Two active tenancies share the same room on overlapping dates' AS description
    FROM {{ ref('stg_tenancies') }}     a
    JOIN {{ ref('stg_tenancies') }}     b
        ON  a.room_id = b.room_id
        -- canonical ordering avoids duplicate pairs (a,b) and (b,a)
        AND a.tenancy_id < b.tenancy_id
        -- overlap condition (checkout is exclusive, hotel convention)
        AND a.check_in_date  < b.check_out_date
        AND a.check_out_date > b.check_in_date
    JOIN {{ ref('stg_rooms') }}         r  ON a.room_id    = r.room_id
    JOIN {{ ref('stg_properties') }}    p  ON r.property_id = p.property_id
),

-- ── 2. Checkouts past property lease end ──────────────────────────────────
past_lease AS (
    SELECT
        'CHECKOUT_PAST_LEASE'                               AS anomaly_type,
        r.room_id,
        p.property_id,
        p.property_name,
        t.tenancy_id                                        AS tenancy_id_1,
        CAST(NULL AS STRING)                                AS tenancy_id_2,
        t.check_in_date                                     AS t1_check_in,
        t.check_out_date                                    AS t1_check_out,
        CAST(NULL AS DATE)                                  AS t2_check_in,
        CAST(NULL AS DATE)                                  AS t2_check_out,
        p.lease_end_date                                    AS overlap_start,   -- boundary violated
        t.check_out_date                                    AS overlap_end,
        DATE_DIFF(t.check_out_date, p.lease_end_date, DAY) AS overlap_nights,
        CONCAT(
            'Checkout (',
            CAST(t.check_out_date AS STRING),
            ') exceeds property lease end (',
            CAST(p.lease_end_date AS STRING),
            ')'
        )                                                   AS description
    FROM {{ ref('stg_tenancies') }}     t
    JOIN {{ ref('stg_rooms') }}         r  ON t.room_id     = r.room_id
    JOIN {{ ref('stg_properties') }}    p  ON r.property_id = p.property_id
    WHERE t.check_out_date > p.lease_end_date
),

-- ── 3. Active tenancies past room or property soft-deletion ───────────────
past_deletion AS (
    SELECT
        CASE
            WHEN r.deleted_at IS NOT NULL AND t.check_out_date > r.deleted_at
                THEN 'TENANCY_PAST_ROOM_DELETION'
            ELSE 'TENANCY_PAST_PROPERTY_DELETION'
        END                                                 AS anomaly_type,
        r.room_id,
        p.property_id,
        p.property_name,
        t.tenancy_id                                        AS tenancy_id_1,
        CAST(NULL AS STRING)                                AS tenancy_id_2,
        t.check_in_date                                     AS t1_check_in,
        t.check_out_date                                    AS t1_check_out,
        CAST(NULL AS DATE)                                  AS t2_check_in,
        CAST(NULL AS DATE)                                  AS t2_check_out,
        COALESCE(r.deleted_at, p.deleted_at)                AS overlap_start,
        t.check_out_date                                    AS overlap_end,
        DATE_DIFF(
            t.check_out_date,
            COALESCE(r.deleted_at, p.deleted_at),
            DAY
        )                                                   AS overlap_nights,
        CONCAT(
            'Tenancy checkout (',
            CAST(t.check_out_date AS STRING),
            ') extends past ',
            CASE
                WHEN r.deleted_at IS NOT NULL AND t.check_out_date > r.deleted_at
                    THEN CONCAT('room deletion (', CAST(r.deleted_at AS STRING), ')')
                ELSE CONCAT('property deletion (', CAST(p.deleted_at AS STRING), ')')
            END
        )                                                   AS description
    FROM {{ ref('stg_tenancies') }}     t
    JOIN {{ ref('stg_rooms') }}         r  ON t.room_id     = r.room_id
    JOIN {{ ref('stg_properties') }}    p  ON r.property_id = p.property_id
    WHERE
        (r.deleted_at IS NOT NULL AND t.check_out_date > r.deleted_at)
        OR (p.deleted_at IS NOT NULL AND t.check_out_date > p.deleted_at)
),

-- ── Union all anomaly types ────────────────────────────────────────────────
all_anomalies AS (
    SELECT * FROM double_bookings
    UNION ALL
    SELECT * FROM past_lease
    UNION ALL
    SELECT * FROM past_deletion
)

SELECT
    anomaly_type,
    property_name,
    room_id,
    tenancy_id_1,
    tenancy_id_2,
    t1_check_in,
    t1_check_out,
    t2_check_in,
    t2_check_out,
    overlap_start,
    overlap_end,
    overlap_nights,
    description
FROM all_anomalies
ORDER BY anomaly_type, room_id, overlap_start
