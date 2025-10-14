#!/usr/bin/env python3
import os
import json
import boto3
import psycopg2
from psycopg2.extras import RealDictCursor
from contextlib import contextmanager
from dotenv import load_dotenv

# ---------------- Env ----------------
load_dotenv(dotenv_path=os.path.join(os.path.dirname(__file__), "..", ".env"))

PGHOST = os.getenv("PGHOST", "data-platform-db-postgres")
PGPORT = int(os.getenv("PGPORT", "5432"))
PGUSER = os.getenv("POSTGRES_USER", "postgres")
PGPASSWORD = os.getenv("POSTGRES_PASSWORD", "postgres_123")
PGDATABASE = os.getenv("SEMANTIC_DB", "semantic_layer")   # we export from semantic_layer

MINIO_ENDPOINT = os.getenv("MINIO_ENDPOINT", "http://data-platform-minio-s3:9000")  # internal
MINIO_ACCESS_KEY = os.getenv("MINIO_USER", "minioadmin")
MINIO_SECRET_KEY = os.getenv("MINIO_PASSWORD", "minioadmin123")
S3_BUCKET = os.getenv("S3_BUCKET", "mimic-fhir-demo")
S3_PREFIX = os.getenv("S3_PREFIX", "mimic-on-fhir-2.1.0/fhir")

# Table → output base filename (without extension)
TABLES = {
    "fhir_condition": "Condition",
    "fhir_encounter": "Encounter",
    "fhir_medication_administration": "MedicationAdministration",
    "fhir_medication_request": "MedicationRequest",
    "fhir_observation": "Observation",
    "fhir_observation_component": "ObservationComponent",
    "fhir_patient": "Patient",
    "fhir_procedure": "Procedure",
}

# --------- helpers ----------
@contextmanager
def pg_conn():
    conn = psycopg2.connect(
        host=PGHOST, port=PGPORT, user=PGUSER, password=PGPASSWORD, dbname=PGDATABASE
    )
    try:
        yield conn
    finally:
        conn.close()

def s3_client():
    return boto3.client(
        "s3",
        endpoint_url=MINIO_ENDPOINT,
        aws_access_key_id=MINIO_ACCESS_KEY,
        aws_secret_access_key=MINIO_SECRET_KEY,
        config=boto3.session.Config(s3={"addressing_style": "path"}),
        region_name="us-east-1",
    )

def stream_table_as_ndjson(cur, schema, table, out_path):
    # Read whole row as JSON per line
    cur.itersize = 1000
    cur.execute(f'SELECT row_to_json(t) AS doc FROM "{schema}"."{table}" t;')
    count = 0
    with open(out_path, "w", encoding="utf-8") as f:
        for row in cur:
            doc = row["doc"]
            f.write(json.dumps(doc, ensure_ascii=False) + "\n")
            count += 1
    return count

def upload_file_s3(s3, local_path, bucket, key):
    extra = {"ContentType": "application/x-ndjson"}
    s3.upload_file(local_path, bucket, key, ExtraArgs=extra)

# ------------- main -------------
def main():
    print(f"Connecting to PostgreSQL {PGHOST}:{PGPORT}/{PGDATABASE} as {PGUSER} …\n")
    s3 = s3_client()

    tmp_dir = os.path.abspath(
        os.path.join("/tmp", f"ndjson_{os.urandom(4).hex()}")
    )
    os.makedirs(tmp_dir, exist_ok=True)

    results = []

    with pg_conn() as conn:
        with conn.cursor(cursor_factory=RealDictCursor) as cur:
            for table, base in TABLES.items():
                out_name = f"{base}.ndjson"  # <-- no Mimic, no .gz
                out_path = os.path.join(tmp_dir, out_name)

                print(f"→ Export public.{table} → {out_path}")
                rows = stream_table_as_ndjson(cur, "public", table, out_path)
                print(f"   rows: {rows}")

                s3_key = f"{S3_PREFIX}/{out_name}"
                print(f"   Upload to s3://{S3_BUCKET}/{s3_key}\n")
                upload_file_s3(s3, out_path, S3_BUCKET, s3_key)

                results.append((table, rows, f"s3://{S3_BUCKET}/{s3_key}"))

    print("Summary:")
    for t, r, url in results:
        print(f" - {t:<35} {r:>5} rows  -> {url}")

if __name__ == "__main__":
    main()
