# ELT Pipeline — Approach & Design Notes

## Architecture Overview

```
MongoDB export          BigQuery                    dbt                  Looker Studio
(JSONL files)           (raw layer)                 (transform)          (visualise)
─────────────     ─────────────────────     ─────────────────────     ───────────────
properties.jsonl  →  cove_raw.raw_properties
rooms.jsonl       →  cove_raw.raw_rooms        stg_*  (views)
tenancies.jsonl   →  cove_raw.raw_tenancies → marts.mart_monthly_occupancy  → chart
```

**Why ELT (not ETL)?**  
Raw data is cheap to store in BigQuery and extremely valuable to keep unmodified — it lets us re-derive any transform, fix bugs, and audit history without re-ingesting from MongoDB. The heavy lifting happens inside BigQuery using SQL (dbt), not outside it.

---

## Layer Definitions

| Layer    | Dataset                  | Materialisation | Purpose |
|----------|--------------------------|-----------------|---------|
| Raw      | `cove_raw`               | Table (BQ load) | Verbatim copy of source JSONL |
| Staging  | `cove_property_staging`  | View            | Clean types, rename fields, no business logic |
| Mart     | `cove_property_marts`    | Table           | Business metric: occupancy rate |

---

## Occupancy Rate Definition

```
                 occupied room-nights in month
occupancy % = ─────────────────────────────────── × 100
              available_rooms × days_in_month
```

**Available rooms** — rooms belonging to the property that were *not* deleted before the month started. A property/room that was deleted mid-month counts as available for the whole month (full-month convention — simpler and common in co-living reporting).

**Occupied room-nights** — for each non-cancelled tenancy, the number of nights that fall within the calendar month. Uses the *hotel checkout convention*: `check_out_date` is the departure day, not a billed night. So:

```
nights_in_month = LEAST(check_out_date, month_end + 1 day)
               - GREATEST(check_in_date, month_start)
```

**Property active window** — a property only appears in months where its lease covers the month AND it was not deleted before the month started.

---

## Data Quality Issues Found

All anomalies were detected by cross-checking tenancy dates against property lease windows, room deletion dates, and sibling tenancies.

### 1. Tenancy checkout past property lease end — `t_006`
- **Room**: r_102 (Cove Lavender, p_001)
- **Tenancy**: Oct 10, 2025 → **Apr 15, 2026** (checkout)
- **Property lease ends**: Mar 31, 2026
- **Overshoot**: +15 days past lease end
- **Pipeline impact**: The mart's `active_properties` CTE stops including p_001 after March 2026, so April nights from t_006 are silently excluded from the mart. No action needed in dbt — occupancy for Apr 2026 simply shows no rows for Cove Lavender.
- **Business action**: Confirm with operations whether the lease was extended or the checkout date is erroneous.

### 2. Active tenancy past room deletion — `t_009`
- **Room**: r_201 (Cove Bugis, p_002), deleted **Dec 31, 2025**
- **Tenancy**: Nov 1, 2025 → **Feb 28, 2026** (checkout)
- **Overshoot**: +59 days past room deletion
- **Pipeline impact (before fix)**: Occupied nights for Jan–Feb 2026 would have been charged to p_002 even though r_201 is not in the denominator (available_rooms). This would produce inflated occupancy (>100%).
- **Fix**: `occupied_nights` CTE now filters `r.deleted_at IS NULL OR r.deleted_at > ap.month_start` — only rooms active in the given month contribute to the numerator.

### 3. Active tenancy past property soft-deletion — `t_016`
- **Room**: r_302 (Cove Joo Chiat, p_003), property deleted **Dec 1, 2025**
- **Tenancy**: Jul 5, 2025 → **Jan 31, 2026** (checkout)
- **Overshoot**: +61 days past property deletion
- **Pipeline impact**: Joining `occupied_nights` to `active_properties` (which excludes p_003 after Nov 2025) means Dec 2025 and Jan 2026 nights from t_016 are excluded from the mart automatically. No occupancy rows are emitted for Cove Joo Chiat after November 2025.

### 4. Double booking (overlapping tenancies) — `t_010` & `t_011` on r_202
- **Room**: r_202 (Cove Bugis, p_002)
- **t_010**: Apr 1, 2025 → Jul 1, 2025 (checkout)
- **t_011**: Jun 25, 2025 → Dec 1, 2025 (checkout)
- **Overlap**: Jun 25 – Jun 30 = **6 nights** — physically impossible for one room

**Recommended fix strategy — show anomaly AND clean KPI side by side:**

We avoid silently correcting the source data (that would hide the bug) but also avoid a misleading >100% occupancy KPI. Instead the pipeline produces **two metrics**:

| Column | Value in Jun 2025 for p_002 | Purpose |
|---|---|---|
| `occupancy_rate_pct` | >100% | Raw — alerts that a double booking exists |
| `adjusted_occupancy_rate_pct` | ≤100% | Primary KPI — overlap nights subtracted from numerator |
| `double_booked_nights` | 6 | Explicit count for drilldown |
| `has_double_booking` | TRUE | Boolean flag for Looker Studio conditional formatting |

A separate **`mart_booking_anomalies`** table lists every anomaly with full details (both tenancy IDs, overlap window, nights, description). In Looker Studio:
- **Main line chart**: use `adjusted_occupancy_rate_pct` coloured by `property_name`
- **Conditional colouring / annotation**: highlight bars/points where `has_double_booking = TRUE`
- **Anomaly detail table** (second page or below chart): connect to `mart_booking_anomalies`, filter by `anomaly_type = 'DOUBLE_BOOKING'`

**Root cause to investigate with ops team:**
The overlap suggests one of three scenarios:
1. t_010's checkout date was not updated when the tenant left early (data entry lag)
2. t_011 was pre-booked before t_010 checked out (system allowed overlapping reservations)
3. One record is a duplicate / test entry

**Source fix (once root cause confirmed):**
- If t_010 should end Jun 25: update `checkOutDate` in MongoDB and re-run the pipeline
- If t_011 should start Jul 1: update `checkInDate` in MongoDB and re-run

### 5. Early property termination — `p_003` (Cove Joo Chiat)
- **Lease end**: Dec 31, 2026 — **Deleted**: Dec 1, 2025
- The property was closed 395 days before its intended lease end.
- No dbt fix needed — the mart already excludes soft-deleted properties. Worth flagging to finance/legal to confirm the lease was legally terminated.

### 6. Same-day checkout / check-in (zero turnaround) — r_101 & r_102
- **r_101**: t_001 checks out Mar 15 → t_002 checks in Mar 15 (same day)
- **r_102**: t_004 checks out May 1 → t_005 checks in May 1 (same day)
- Not a data error per se — the hotel convention allows this (morning departure, afternoon arrival). But operations must clean and re-inspect the room in zero elapsed time.
- **Impact on metric**: none — hotel checkout convention means the departure day is not counted as an occupied night, so there is no double-count.

### 7. Inconsistent `deletedAt` format
- Two timestamp styles coexist in the source:
  - `"2025-12-01 00:00:00"` (local datetime string without timezone)
  - `null` / field absent entirely
- **Fix**: `LEFT(TRIM(deletedAt), 10)` extracts the `YYYY-MM-DD` prefix regardless of format.

### 8. Cancelled tenancy — `t_015`
- r_302, Jul 1–15, `status = "cancelled"`.
- **Fix**: filtered at the staging layer (`stg_tenancies` excludes `status != 'active'`).

### 9. Missing trailing newline in JSONL files
- `wc -l` reports one fewer line than actual record count (3 properties / 2 newlines; 6 rooms / 5 newlines) — JSONL files lack a final `\n`.
- BigQuery's JSON loader handles this correctly without any fix.

---

## Assumptions

1. **Nightly rental convention** — checkOutDate is departure (not billed). Used `DATE_DIFF(checkout, checkin, DAY)` which gives nights, not days.
2. **Full-month available rooms** — if a room existed at the start of a month, it's counted for the full month even if deleted mid-month. Simpler and matches standard KPI definitions.
3. **Property lease = availability window** — only show occupancy during the lease period. A property outside its lease range is not in the denominator.
4. **Cancelled = no nights occupied** — cancelled bookings should not affect the occupancy metric.
5. **Date range 2025-01 → 2026-06** — covers all data in the source files with a buffer.

---

## Setup & Run Instructions

### Prerequisites
- Python 3.9+  
- `gcloud` CLI authenticated (`gcloud auth application-default login`)
- dbt Core + dbt-bigquery adapter (`pip install dbt-bigquery`)
- A GCP project with BigQuery API enabled

### Step 1 — Load raw data

```bash
cd elt-property
pip install -r load/requirements.txt

export GCP_PROJECT_ID=your-project-id
python load/load_raw.py
```

Or using the bq CLI:

```bash
export GCP_PROJECT_ID=your-project-id
bash load/load_raw.sh
```

### Step 2 — Configure dbt

```bash
# Copy the profiles template
cp dbt/profiles.yml.example ~/.dbt/profiles.yml
# Edit ~/.dbt/profiles.yml — replace YOUR_GCP_PROJECT_ID

export GCP_PROJECT_ID=your-project-id
```

### Step 3 — Run dbt

```bash
cd elt-property/dbt
dbt deps          # install dbt_utils
dbt run           # build staging views + mart table
dbt test          # run schema tests
```

---

## Folder Structure

```
elt-property/
├── properties.jsonl        # Source data
├── rooms.jsonl
├── tenancies.jsonl
├── bigquery_ddl.sql        # Standalone DDL for all BigQuery tables
├── APPROACH.md             # This file
├── load/
│   ├── load_raw.py         # Python loader (recommended)
│   ├── load_raw.sh         # bq CLI alternative
│   └── requirements.txt
└── dbt/
    ├── dbt_project.yml
    ├── packages.yml
    ├── profiles.yml.example
    └── models/
        ├── staging/
        │   ├── _sources.yml
        │   ├── _schema.yml
        │   ├── stg_properties.sql
        │   ├── stg_rooms.sql
        │   └── stg_tenancies.sql
        └── marts/
            ├── _schema.yml
            └── mart_monthly_occupancy.sql
```
