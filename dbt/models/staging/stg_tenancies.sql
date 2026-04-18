/*
  stg_tenancies
  ─────────────
  Cleans raw tenancy records:
  - Renames fields to snake_case
  - Parses date strings to DATE
  - Filters out cancelled tenancies — they represent bookings that never
    materialised and should not count toward occupied nights.

  NOTE: t_010 (r_202, Apr 1–Jul 1) and t_011 (r_202, Jun 25–Dec 1) overlap
  by 6 days (Jun 25–30). This is a data quality issue flagged in APPROACH.md.
  We preserve both records and let the occupancy metric surface the anomaly
  (it will show > 100 % occupancy for that room in June 2025).
*/

WITH source AS (
    SELECT * FROM {{ source('raw', 'raw_tenancies') }}
),

cleaned AS (
    SELECT
        _id                                             AS tenancy_id,
        roomId                                          AS room_id,
        tenant_id,

        -- checkInDate  = first night of the stay
        -- checkOutDate = checkout day (not a billable night; hotel convention)
        PARSE_DATE('%Y-%m-%d', checkInDate)             AS check_in_date,
        PARSE_DATE('%Y-%m-%d', checkOutDate)            AS check_out_date,

        status,
        TIMESTAMP(updatedAt)                            AS updated_at
    FROM source
    WHERE LOWER(status) != 'cancelled'   -- exclude cancelled bookings
)

SELECT * FROM cleaned
