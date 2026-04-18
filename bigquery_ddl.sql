-- ═══════════════════════════════════════════════════════════════════════════
-- BigQuery DDL — tables created by the ELT pipeline
-- Replace YOUR_PROJECT with your actual GCP project ID.
-- ═══════════════════════════════════════════════════════════════════════════

-- ─── RAW LAYER (created by load_raw.py / load_raw.sh) ─────────────────────

CREATE SCHEMA IF NOT EXISTS `YOUR_PROJECT.cove_raw`
OPTIONS (location = 'asia-southeast1');

CREATE OR REPLACE TABLE `YOUR_PROJECT.cove_raw.raw_properties` (
    _id              STRING    OPTIONS (description = 'MongoDB _id'),
    name             STRING,
    city             STRING,
    lease_start_date STRING,
    lease_end_date   STRING,
    updatedAt        TIMESTAMP,
    deletedAt        STRING    OPTIONS (description = 'Soft-delete; format inconsistent across records')
);

CREATE OR REPLACE TABLE `YOUR_PROJECT.cove_raw.raw_rooms` (
    _id          STRING,
    propertyId   STRING,
    room_number  STRING,
    type         STRING    OPTIONS (description = 'standard | master'),
    updatedAt    TIMESTAMP,
    deletedAt    STRING
);

CREATE OR REPLACE TABLE `YOUR_PROJECT.cove_raw.raw_tenancies` (
    _id          STRING,
    roomId       STRING,
    tenant_id    STRING,
    checkInDate  STRING,
    checkOutDate STRING,
    status       STRING    OPTIONS (description = 'active | cancelled'),
    updatedAt    TIMESTAMP
);


-- ─── STAGING LAYER (created by dbt as views) ──────────────────────────────

CREATE SCHEMA IF NOT EXISTS `YOUR_PROJECT.cove_property_staging`
OPTIONS (location = 'asia-southeast1');

-- stg_properties (BigQuery view — actual SQL lives in dbt/models/staging/stg_properties.sql)
CREATE OR REPLACE VIEW `YOUR_PROJECT.cove_property_staging.stg_properties` AS
SELECT
    _id                                                     AS property_id,
    name                                                    AS property_name,
    city,
    PARSE_DATE('%Y-%m-%d', lease_start_date)                AS lease_start_date,
    PARSE_DATE('%Y-%m-%d', lease_end_date)                  AS lease_end_date,
    TIMESTAMP(updatedAt)                                    AS updated_at,
    CASE
        WHEN deletedAt IS NULL OR TRIM(deletedAt) = ''  THEN NULL
        ELSE SAFE.PARSE_DATE('%Y-%m-%d', LEFT(TRIM(deletedAt), 10))
    END                                                     AS deleted_at,
    CASE
        WHEN deletedAt IS NULL OR TRIM(deletedAt) = ''  THEN FALSE
        ELSE TRUE
    END                                                     AS is_deleted
FROM `YOUR_PROJECT.cove_raw.raw_properties`;


-- stg_rooms
CREATE OR REPLACE VIEW `YOUR_PROJECT.cove_property_staging.stg_rooms` AS
SELECT
    _id                                                     AS room_id,
    propertyId                                              AS property_id,
    room_number,
    type                                                    AS room_type,
    TIMESTAMP(updatedAt)                                    AS updated_at,
    CASE
        WHEN deletedAt IS NULL OR TRIM(deletedAt) = ''  THEN NULL
        ELSE SAFE.PARSE_DATE('%Y-%m-%d', LEFT(TRIM(deletedAt), 10))
    END                                                     AS deleted_at,
    CASE
        WHEN deletedAt IS NULL OR TRIM(deletedAt) = ''  THEN FALSE
        ELSE TRUE
    END                                                     AS is_deleted
FROM `YOUR_PROJECT.cove_raw.raw_rooms`;


-- stg_tenancies (cancelled records excluded)
CREATE OR REPLACE VIEW `YOUR_PROJECT.cove_property_staging.stg_tenancies` AS
SELECT
    _id                                                     AS tenancy_id,
    roomId                                                  AS room_id,
    tenant_id,
    PARSE_DATE('%Y-%m-%d', checkInDate)                     AS check_in_date,
    PARSE_DATE('%Y-%m-%d', checkOutDate)                    AS check_out_date,
    status,
    TIMESTAMP(updatedAt)                                    AS updated_at
FROM `YOUR_PROJECT.cove_raw.raw_tenancies`
WHERE LOWER(status) != 'cancelled';


-- ─── MARTS LAYER (created by dbt as table) ────────────────────────────────

CREATE SCHEMA IF NOT EXISTS `YOUR_PROJECT.cove_property_marts`
OPTIONS (location = 'asia-southeast1');

-- mart_monthly_occupancy (actual SQL lives in dbt/models/marts/mart_monthly_occupancy.sql)
CREATE OR REPLACE TABLE `YOUR_PROJECT.cove_property_marts.mart_monthly_occupancy` AS

WITH months AS (
    SELECT
        month_start,
        LAST_DAY(month_start)                                       AS month_end,
        DATE_DIFF(LAST_DAY(month_start), month_start, DAY) + 1      AS days_in_month
    FROM UNNEST(
        GENERATE_DATE_ARRAY('2025-01-01', '2026-06-01', INTERVAL 1 MONTH)
    ) AS month_start
),

active_properties AS (
    SELECT p.property_id, p.property_name, p.city,
           m.month_start, m.month_end, m.days_in_month
    FROM `YOUR_PROJECT.cove_property_staging.stg_properties` p
    CROSS JOIN months m
    WHERE p.lease_start_date <= m.month_end
      AND p.lease_end_date   >= m.month_start
      AND (p.deleted_at IS NULL OR p.deleted_at > m.month_start)
),

available_rooms AS (
    SELECT r.property_id, ap.month_start,
           COUNT(r.room_id) AS available_rooms
    FROM `YOUR_PROJECT.cove_property_staging.stg_rooms` r
    JOIN active_properties ap ON r.property_id = ap.property_id
    WHERE r.deleted_at IS NULL OR r.deleted_at > ap.month_start
    GROUP BY 1, 2
),

occupied_nights AS (
    SELECT r.property_id, ap.month_start,
        SUM(
            DATE_DIFF(
                LEAST(t.check_out_date, DATE_ADD(ap.month_end, INTERVAL 1 DAY)),
                GREATEST(t.check_in_date, ap.month_start),
                DAY
            )
        ) AS occupied_nights
    FROM `YOUR_PROJECT.cove_property_staging.stg_tenancies` t
    JOIN `YOUR_PROJECT.cove_property_staging.stg_rooms`     r   ON t.room_id    = r.room_id
    -- anchor to property active window: filters post-deletion/post-lease tenancies
    JOIN active_properties                                   ap  ON r.property_id = ap.property_id
      AND t.check_in_date  < DATE_ADD(ap.month_end, INTERVAL 1 DAY)
      AND t.check_out_date > ap.month_start
    WHERE r.deleted_at IS NULL OR r.deleted_at > ap.month_start  -- exclude deleted-room tenancies
    GROUP BY 1, 2
)

SELECT
    ap.property_id,
    ap.property_name,
    ap.city,
    ap.month_start,
    FORMAT_DATE('%Y-%m', ap.month_start)            AS month,
    ar.available_rooms,
    ap.days_in_month,
    ar.available_rooms * ap.days_in_month           AS total_available_nights,
    COALESCE(on_.occupied_nights, 0)                AS occupied_nights,
    ROUND(
        SAFE_DIVIDE(
            COALESCE(on_.occupied_nights, 0),
            ar.available_rooms * ap.days_in_month
        ) * 100, 2
    )                                               AS occupancy_rate_pct
FROM active_properties  ap
JOIN available_rooms    ar  ON ap.property_id = ar.property_id
                            AND ap.month_start = ar.month_start
LEFT JOIN occupied_nights on_ ON ap.property_id = on_.property_id
                              AND ap.month_start = on_.month_start
ORDER BY ap.month_start, ap.property_name;
