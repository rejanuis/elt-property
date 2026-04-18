#!/usr/bin/env bash
# ELT Step 1 (alternative) — load via bq CLI
# Usage: GCP_PROJECT_ID=your-project-id bash load_raw.sh

set -euo pipefail

PROJECT="${GCP_PROJECT_ID:?Set GCP_PROJECT_ID}"
DATASET="cove_raw"
LOCATION="asia-southeast1"
DATA_DIR="$(cd "$(dirname "$0")/.." && pwd)"

echo "Creating dataset ${PROJECT}.${DATASET} ..."
bq --project_id="${PROJECT}" mk --dataset --location="${LOCATION}" "${DATASET}" 2>/dev/null || true

echo "Loading properties ..."
bq --project_id="${PROJECT}" load \
  --source_format=NEWLINE_DELIMITED_JSON \
  --replace \
  --schema '_id:STRING,name:STRING,city:STRING,lease_start_date:STRING,lease_end_date:STRING,updatedAt:TIMESTAMP,deletedAt:STRING' \
  "${DATASET}.raw_properties" \
  "${DATA_DIR}/properties.jsonl"

echo "Loading rooms ..."
bq --project_id="${PROJECT}" load \
  --source_format=NEWLINE_DELIMITED_JSON \
  --replace \
  --schema '_id:STRING,propertyId:STRING,room_number:STRING,type:STRING,updatedAt:TIMESTAMP,deletedAt:STRING' \
  "${DATASET}.raw_rooms" \
  "${DATA_DIR}/rooms.jsonl"

echo "Loading tenancies ..."
bq --project_id="${PROJECT}" load \
  --source_format=NEWLINE_DELIMITED_JSON \
  --replace \
  --schema '_id:STRING,roomId:STRING,tenant_id:STRING,checkInDate:STRING,checkOutDate:STRING,status:STRING,updatedAt:TIMESTAMP' \
  "${DATASET}.raw_tenancies" \
  "${DATA_DIR}/tenancies.jsonl"

echo "Done. All raw tables loaded into ${PROJECT}.${DATASET}"
