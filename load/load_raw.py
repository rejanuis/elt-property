"""
ELT Step 1 -- Extract & Load
Loads raw JSONL files from MongoDB export into BigQuery raw tables.

Requires: Python 3.8.10+
          google-cloud-bigquery>=3.4.0,<4.0.0

Authentication (pick one):
  Option A -- Application Default Credentials (ADC):
    Windows CMD:        set CLOUDSDK_PYTHON=C:/Users/rejan/AppData/Local/Programs/Python/Python312/python.exe
                        gcloud auth application-default login
    PowerShell:         $env:CLOUDSDK_PYTHON="C:/Users/.../Python312/python.exe"
                        gcloud auth application-default login
    Then run:           python load_raw.py

  Option B -- Service Account key file:
    Windows CMD:        set GOOGLE_APPLICATION_CREDENTIALS=C:/path/to/key.json
    PowerShell:         $env:GOOGLE_APPLICATION_CREDENTIALS="C:/path/to/key.json"
    Then run:           python load_raw.py

Usage:
    set GCP_PROJECT_ID=your-project-id        (Windows CMD)
    $env:GCP_PROJECT_ID="your-project-id"     (PowerShell)
    python load_raw.py
"""

from __future__ import annotations  # PEP 563: postponed evaluation (3.7+)

import os
import sys
from pathlib import Path
from typing import Dict, List, Optional

from google.cloud import bigquery
from google.oauth2 import service_account

# ---- Config -----------------------------------------------------------------

PROJECT_ID = os.environ.get("GCP_PROJECT_ID")
if not PROJECT_ID:
    sys.exit("Error: GCP_PROJECT_ID environment variable is not set.")

# Optional: path to a service account JSON key file.
# If set, takes priority over Application Default Credentials.
SA_KEY_PATH = os.environ.get("GOOGLE_APPLICATION_CREDENTIALS")

RAW_DATASET = "cove_raw"
LOCATION = "asia-southeast1"          # Singapore region -- change if needed
DATA_DIR = Path(__file__).resolve().parent.parent  # elt-property/ folder

# ---- Schemas (explicit -- avoids autodetect surprises) ----------------------
# Using Dict/List from typing for Python 3.8 compatibility
# (built-in generics like dict[str, ...] require Python 3.9+)

SCHEMAS: Dict[str, List[bigquery.SchemaField]] = {
    "raw_properties": [
        bigquery.SchemaField("_id", "STRING", description="MongoDB document _id"),
        bigquery.SchemaField("name", "STRING"),
        bigquery.SchemaField("city", "STRING"),
        bigquery.SchemaField("lease_start_date", "STRING"),
        bigquery.SchemaField("lease_end_date", "STRING"),
        bigquery.SchemaField("updatedAt", "TIMESTAMP"),
        bigquery.SchemaField("deletedAt", "STRING",
                             description="Soft-delete timestamp; format varies"),
    ],
    "raw_rooms": [
        bigquery.SchemaField("_id", "STRING"),
        bigquery.SchemaField("propertyId", "STRING"),
        bigquery.SchemaField("room_number", "STRING"),
        bigquery.SchemaField("type", "STRING",
                             description="standard | master"),
        bigquery.SchemaField("updatedAt", "TIMESTAMP"),
        bigquery.SchemaField("deletedAt", "STRING"),
    ],
    "raw_tenancies": [
        bigquery.SchemaField("_id", "STRING"),
        bigquery.SchemaField("roomId", "STRING"),
        bigquery.SchemaField("tenant_id", "STRING"),
        bigquery.SchemaField("checkInDate", "STRING"),
        bigquery.SchemaField("checkOutDate", "STRING"),
        bigquery.SchemaField("status", "STRING",
                             description="active | cancelled"),
        bigquery.SchemaField("updatedAt", "TIMESTAMP"),
    ],
}

FILES: Dict[str, Path] = {
    "raw_properties": DATA_DIR / "properties.jsonl",
    "raw_rooms":      DATA_DIR / "rooms.jsonl",
    "raw_tenancies":  DATA_DIR / "tenancies.jsonl",
}

# ---- Main -------------------------------------------------------------------


def _make_client():
    # type: () -> bigquery.Client
    if SA_KEY_PATH:
        print("Auth: using service account key -> {}".format(SA_KEY_PATH))
        creds = service_account.Credentials.from_service_account_file(
            SA_KEY_PATH,
            scopes=["https://www.googleapis.com/auth/cloud-platform"],
        )
        return bigquery.Client(project=PROJECT_ID, credentials=creds)
    print("Auth: using Application Default Credentials (ADC)")
    return bigquery.Client(project=PROJECT_ID)


def main():
    # type: () -> None
    client = _make_client()

    # Create dataset (idempotent)
    dataset_ref = bigquery.DatasetReference(PROJECT_ID, RAW_DATASET)
    dataset = bigquery.Dataset(dataset_ref)
    dataset.location = LOCATION
    client.create_dataset(dataset, exists_ok=True)
    print("Dataset `{}.{}` ready.".format(PROJECT_ID, RAW_DATASET))

    for table_name, file_path in FILES.items():
        print("\nLoading {} -> {} ...".format(file_path.name, table_name),
              end=" ", flush=True)

        job_config = bigquery.LoadJobConfig(
            source_format=bigquery.SourceFormat.NEWLINE_DELIMITED_JSON,
            schema=SCHEMAS[table_name],
            write_disposition=bigquery.WriteDisposition.WRITE_TRUNCATE,
            ignore_unknown_values=True,   # tolerate extra / missing fields
            max_bad_records=0,
        )

        with file_path.open("rb") as fh:
            job = client.load_table_from_file(
                fh,
                dataset_ref.table(table_name),
                job_config=job_config,
            )
        job.result()  # wait for completion
        tbl = client.get_table(dataset_ref.table(table_name))
        print("OK -- {} rows loaded.".format(tbl.num_rows))

    print("\nAll raw tables loaded successfully.")


if __name__ == "__main__":
    main()
