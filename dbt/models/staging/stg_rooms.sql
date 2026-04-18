/*
  stg_rooms
  ─────────
  Cleans raw room records:
  - Renames fields to snake_case
  - Normalises deletedAt (same two-format problem as properties)
  - Keeps deleted rooms for historical occupancy calculations
    (a room deleted mid-year should still show up in earlier months)
*/

WITH source AS (
    SELECT * FROM {{ source('raw', 'raw_rooms') }}
),

cleaned AS (
    SELECT
        _id                                             AS room_id,
        propertyId                                      AS property_id,
        room_number,
        type                                            AS room_type,   -- standard | master

        TIMESTAMP(updatedAt)                            AS updated_at,

        CASE
            WHEN deletedAt IS NULL          THEN NULL
            WHEN TRIM(deletedAt) = ''       THEN NULL
            ELSE SAFE.PARSE_DATE('%Y-%m-%d', LEFT(TRIM(deletedAt), 10))
        END                                             AS deleted_at,

        CASE
            WHEN deletedAt IS NULL OR TRIM(deletedAt) = '' THEN FALSE
            ELSE TRUE
        END                                             AS is_deleted

    FROM source
)

SELECT * FROM cleaned
