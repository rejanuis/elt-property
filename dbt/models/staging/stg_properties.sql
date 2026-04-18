/*
  stg_properties
  ──────────────
  Cleans raw property records:
  - Renames fields to snake_case
  - Parses date strings to DATE
  - Normalises deletedAt (two formats in source: ISO 8601 and "YYYY-MM-DD HH:MM:SS")
  - Keeps deleted properties so downstream models can reason about them
    (e.g. show occupancy up until the deletion date)
*/

WITH source AS (
    SELECT * FROM {{ source('raw', 'raw_properties') }}
),

cleaned AS (
    SELECT
        _id                                             AS property_id,
        name                                            AS property_name,
        city,

        PARSE_DATE('%Y-%m-%d', lease_start_date)        AS lease_start_date,
        PARSE_DATE('%Y-%m-%d', lease_end_date)          AS lease_end_date,

        TIMESTAMP(updatedAt)                            AS updated_at,

        -- deletedAt arrives as either NULL, "YYYY-MM-DD HH:MM:SS", or ISO 8601.
        -- SAFE.PARSE_DATE on the first 10 chars covers both formats.
        CASE
            WHEN deletedAt IS NULL          THEN NULL
            WHEN TRIM(deletedAt) = ''       THEN NULL
            ELSE SAFE.PARSE_DATE('%Y-%m-%d', LEFT(TRIM(deletedAt), 10))
        END                                             AS deleted_at,

        -- Derived convenience flag
        CASE
            WHEN deletedAt IS NULL OR TRIM(deletedAt) = '' THEN FALSE
            ELSE TRUE
        END                                             AS is_deleted

    FROM source
)

SELECT * FROM cleaned
