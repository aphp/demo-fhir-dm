#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Reads FHIR from HAPI, builds minimal OMOP tables in DuckDB, and uploads
Parquet + the DuckDB database to MinIO.

Design:
- Pagination-safe FHIR fetch for Patient, Encounter, Condition, Procedure,
  Observation, MedicationRequest.
- Stable surrogate integer keys for OMOP (e.g., person_id) from Patient.id
  using a deterministic mapping table.
- OMOP columns follow your view-definitions as far as we can without a vocab.
  Where a numeric concept_id is required and we only have source codes,
  we set *_concept_id = 0 and fill *_source_value with the code/term.
- Outputs:
    /tmp/omop/omop.duckdb
    /tmp/omop/{person,visit_occurrence,condition_occurrence,procedure_occurrence,
               observation,drug_exposure}.parquet
- Uploads to MinIO bucket/prefix.
"""
import os, sys, time, math, json, re
from collections import defaultdict, OrderedDict
from datetime import datetime
import requests
import duckdb
import boto3
from botocore.client import Config
from dotenv import load_dotenv

load_dotenv(dotenv_path=os.path.join(os.getcwd(), '.env'))

HAPI = os.environ.get("HAPI_BASE_URL", "").rstrip("/")
if not HAPI:
    print("HAPI_BASE_URL is required in .env", file=sys.stderr); sys.exit(1)

MINIO_ENDPOINT = os.environ.get("MINIO_ENDPOINT")
MINIO_ACCESS_KEY = os.environ.get("MINIO_ACCESS_KEY") or os.environ.get("MINIO_ROOT_USER")
MINIO_SECRET_KEY = os.environ.get("MINIO_SECRET_KEY") or os.environ.get("MINIO_ROOT_PASSWORD")
OMOP_BUCKET = os.environ.get("MINIO_OMOP_BUCKET", "omop-export")
OMOP_PREFIX = os.environ.get("MINIO_OMOP_PREFIX", "v1").strip("/")

OUT_DIR = "/tmp/omop"
DB_PATH = os.path.join(OUT_DIR, "omop.duckdb")

os.makedirs(OUT_DIR, exist_ok=True)

session = requests.Session()
session.headers.update({"Accept": "application/fhir+json"})

def _dt(s):
    """Return date/datetime YYYY-MM-DD (or None) from FHIR string."""
    if not s: return None
    try:
        # keep date-only if that’s what we get
        if re.fullmatch(r"\d{4}-\d{2}-\d{2}", s):
            return s
        # try iso
        return datetime.fromisoformat(s.replace("Z","+00:00")).date().isoformat()
    except Exception:
        return None

def _ts(s):
    """Return ISO datetime (seconds) or None."""
    if not s: return None
    try:
        return datetime.fromisoformat(s.replace("Z","+00:00")).isoformat(timespec="seconds")
    except Exception:
        return None

def fhir_search(resource, params=None, max_pages=1000):
    """Generator over FHIR search results across pages."""
    url = f"{HAPI}/{resource}"
    params = params or {}
    while url and max_pages>0:
        r = session.get(url, params=params if "?" not in url else None, timeout=60)
        r.raise_for_status()
        b = r.json()
        if b.get("resourceType") != "Bundle":
            break
        for e in b.get("entry", []) or []:
            res = e.get("resource")
            if res: yield res
        # next link
        nxt = None
        for lk in b.get("link", []) or []:
            if lk.get("relation") == "next":
                nxt = lk.get("url")
                break
        url, params = (nxt, None) if nxt else (None, None)
        max_pages -= 1

print(f"Reading from HAPI: {HAPI}")

# --- Fetch the resources we care about
patients = list(fhir_search("Patient", {"_count": "100"}))
encounters = list(fhir_search("Encounter", {"_count":"100"}))
conditions = list(fhir_search("Condition", {"_count":"100"}))
procedures = list(fhir_search("Procedure", {"_count":"100"}))
observations = list(fhir_search("Observation", {"_count":"100"}))
medreqs = list(fhir_search("MedicationRequest", {"_count":"100"}))

print("Fetched counts:",
      f"Patient={len(patients)}",
      f"Encounter={len(encounters)}",
      f"Condition={len(conditions)}",
      f"Procedure={len(procedures)}",
      f"Observation={len(observations)}",
      f"MedicationRequest={len(medreqs)}", sep="\n  ")

# --- Stable surrogate keys
# OMOP wants integer ids. Our Patient.id are MD5-like strings.
# We build a stable mapping (sorted by Patient.id) -> 1..N
pat_ids = sorted([p.get("id") for p in patients if p.get("id")])
pat_id_to_person_id = {pid: i+1 for i, pid in enumerate(pat_ids)}

# Visit IDs from Encounter.id
enc_ids = sorted([e.get("id") for e in encounters if e.get("id")])
enc_id_to_visit_id = {eid: i+1 for i, eid in enumerate(enc_ids)}

def ref_id(ref):
    """Return (type, id) from 'Type/id' or (None,None)."""
    if not ref: return (None, None)
    if isinstance(ref, dict): ref = ref.get("reference")
    if not ref or "/" not in ref: return (None, None)
    t, i = ref.split("/", 1)
    return (t, i)

# --- Build OMOP tables (Python dict lists -> DuckDB)
person_rows = []
for p in patients:
    pid = p.get("id")
    if not pid: continue
    person_id = pat_id_to_person_id.get(pid)

    gender = (p.get("gender") or "").lower()
    # Without vocab: set gender_concept_id=0; keep source value
    year = month = day = None
    bdate = p.get("birthDate")
    if bdate and re.fullmatch(r"\d{4}-\d{2}-\d{2}", bdate):
        y,m,d = bdate.split("-")
        year,month,day = int(y), int(m), int(d)

    person_rows.append({
        "person_id": person_id,
        "gender_concept_id": 0,
        "year_of_birth": year,
        "month_of_birth": month,
        "day_of_birth": day,
        "birth_datetime": _ts(p.get("birthDate")) or (bdate+"T00:00:00" if bdate else None),
        "race_concept_id": 0,
        "ethnicity_concept_id": 0,
        "location_id": None,
        "provider_id": None,
        "care_site_id": None,
        "person_source_value": pid,
        "gender_source_value": gender,
        "gender_source_concept_id": 0,
        "race_source_value": None,
        "race_source_concept_id": 0,
        "ethnicity_source_value": None,
        "ethnicity_source_concept_id": 0,
    })

visit_rows = []
for e in encounters:
    eid = e.get("id")
    if not eid: continue
    vid = enc_id_to_visit_id[eid]

    typ, pid = ref_id((e.get("subject") or {}).get("reference") if isinstance(e.get("subject"), dict) else e.get("subject"))
    person_id = pat_id_to_person_id.get(pid) if pid else None

    start = None; end = None
    if e.get("period"):
        start = _dt(e["period"].get("start"))
        end   = _dt(e["period"].get("end"))

    # Minimal mapping — keep source in visit_source_value
    cls = (e.get("class") or {}).get("code") if isinstance(e.get("class"), dict) else None

    visit_rows.append({
        "visit_occurrence_id": vid,
        "person_id": person_id,
        "visit_concept_id": 0,
        "visit_start_date": start,
        "visit_start_datetime": None,
        "visit_end_date": end,
        "visit_end_datetime": None,
        "visit_type_concept_id": 0,
        "provider_id": None,
        "care_site_id": None,
        "visit_source_value": cls or "Encounter",
        "visit_source_concept_id": 0,
        "admitting_source_concept_id": 0,
        "admitting_source_value": None,
        "discharge_to_concept_id": 0,
        "discharge_to_source_value": None,
        "preceding_visit_occurrence_id": None
    })

cond_rows = []
cond_pk = 0
for c in conditions:
    rid = c.get("id")
    cond_pk += 1
    typ, pid = ref_id((c.get("subject") or {}).get("reference") if isinstance(c.get("subject"), dict) else c.get("subject"))
    person_id = pat_id_to_person_id.get(pid) if pid else None

    vref = c.get("encounter")
    visit_occurrence_id = None
    if vref:
        _, enc = ref_id(vref)
        visit_occurrence_id = enc_id_to_visit_id.get(enc)

    code = None
    if c.get("code") and c["code"].get("coding"):
        first = c["code"]["coding"][0]
        code = first.get("code") or first.get("display")

    start = _dt(c.get("onsetDateTime") or (c.get("onsetPeriod") or {}).get("start"))
    end   = _dt(c.get("abatementDateTime") or (c.get("abatementPeriod") or {}).get("end"))

    cond_rows.append({
        "condition_occurrence_id": cond_pk,
        "person_id": person_id,
        "condition_concept_id": 0,
        "condition_start_date": start,
        "condition_start_datetime": None,
        "condition_end_date": end,
        "condition_end_datetime": None,
        "condition_type_concept_id": 0,
        "stop_reason": None,
        "provider_id": None,
        "visit_occurrence_id": visit_occurrence_id,
        "condition_source_value": code,
        "condition_source_concept_id": 0
    })

proc_rows = []
proc_pk = 0
for p in procedures:
    proc_pk += 1
    typ, pid = ref_id((p.get("subject") or {}).get("reference") if isinstance(p.get("subject"), dict) else p.get("subject"))
    person_id = pat_id_to_person_id.get(pid) if pid else None

    vref = p.get("encounter")
    visit_occurrence_id = None
    if vref:
        _, enc = ref_id(vref)
        visit_occurrence_id = enc_id_to_visit_id.get(enc)

    code = None
    if p.get("code") and p["code"].get("coding"):
        first = p["code"]["coding"][0]
        code = first.get("code") or first.get("display")

    dt = _dt(p.get("performedDateTime") or (p.get("performedPeriod") or {}).get("start"))

    proc_rows.append({
        "procedure_occurrence_id": proc_pk,
        "person_id": person_id,
        "procedure_concept_id": 0,
        "procedure_date": dt,
        "procedure_datetime": None,
        "procedure_type_concept_id": 0,
        "modifier_concept_id": 0,
        "quantity": None,
        "provider_id": None,
        "visit_occurrence_id": visit_occurrence_id,
        "procedure_source_value": code,
        "procedure_source_concept_id": 0,
        "qualifier_source_value": None
    })

obs_rows = []
obs_pk = 0
for o in observations:
    obs_pk += 1
    typ, pid = ref_id((o.get("subject") or {}).get("reference") if isinstance(o.get("subject"), dict) else o.get("subject"))
    person_id = pat_id_to_person_id.get(pid) if pid else None

    vref = o.get("encounter")
    visit_occurrence_id = None
    if vref:
        _, enc = ref_id(vref)
        visit_occurrence_id = enc_id_to_visit_id.get(enc)

    code = None
    if o.get("code") and o["code"].get("coding"):
        first = o["code"]["coding"][0]
        code = first.get("code") or first.get("display")

    eff = _dt(o.get("effectiveDateTime") or (o.get("effectivePeriod") or {}).get("start"))

    value_as_number = None
    value_as_string = None
    value_as_concept_id = 0
    if "valueQuantity" in o and o["valueQuantity"] is not None:
        try:
            value_as_number = float(o["valueQuantity"].get("value"))
        except Exception:
            value_as_number = None
    elif "valueString" in o:
        value_as_string = o.get("valueString")
    elif "valueCodeableConcept" in o and o["valueCodeableConcept"].get("coding"):
        value_as_string = o["valueCodeableConcept"]["coding"][0].get("code")

    obs_rows.append({
        "observation_id": obs_pk,
        "person_id": person_id,
        "observation_concept_id": 0,
        "observation_date": eff,
        "observation_datetime": None,
        "observation_type_concept_id": 0,
        "value_as_number": value_as_number,
        "value_as_string": value_as_string,
        "value_as_concept_id": value_as_concept_id,
        "qualifier_concept_id": 0,
        "unit_concept_id": 0,
        "provider_id": None,
        "visit_occurrence_id": visit_occurrence_id,
        "observation_source_value": code,
        "observation_source_concept_id": 0,
        "unit_source_value": None,
        "qualifier_source_value": None
    })

drug_rows = []
drug_pk = 0
for m in medreqs:
    drug_pk += 1
    typ, pid = ref_id((m.get("subject") or {}).get("reference") if isinstance(m.get("subject"), dict) else m.get("subject"))
    person_id = pat_id_to_person_id.get(pid) if pid else None

    vref = m.get("encounter")
    visit_occurrence_id = None
    if vref:
        _, enc = ref_id(vref)
        visit_occurrence_id = enc_id_to_visit_id.get(enc)

    code = None
    medCodeable = m.get("medicationCodeableConcept")
    if medCodeable and medCodeable.get("coding"):
        first = medCodeable["coding"][0]
        code = first.get("code") or first.get("display")

    start = _dt(m.get("authoredOn")) or _dt((m.get("dispenseRequest") or {}).get("validityPeriod", {}).get("start"))

    drug_rows.append({
        "drug_exposure_id": drug_pk,
        "person_id": person_id,
        "drug_concept_id": 0,
        "drug_exposure_start_date": start,
        "drug_exposure_start_datetime": None,
        "drug_exposure_end_date": None,
        "drug_exposure_end_datetime": None,
        "verbatim_end_date": None,
        "drug_type_concept_id": 0,
        "stop_reason": None,
        "refills": None,
        "quantity": None,
        "days_supply": None,
        "sig": None,
        "route_concept_id": 0,
        "lot_number": None,
        "provider_id": None,
        "visit_occurrence_id": visit_occurrence_id,
        "drug_source_value": code,
        "drug_source_concept_id": 0,
        "route_source_value": None,
        "dose_unit_source_value": None
    })

# --- DuckDB: create tables + write Parquet
con = duckdb.connect(DB_PATH)
con.execute("PRAGMA threads=4")

def df_from_rows(rows):
    import pandas as pd
    return pd.DataFrame.from_records(rows) if rows else pd.DataFrame()

tables = {
  "person": person_rows,
  "visit_occurrence": visit_rows,
  "condition_occurrence": cond_rows,
  "procedure_occurrence": proc_rows,
  "observation": obs_rows,
  "drug_exposure": drug_rows,
}

import pandas as pd
for t, rows in tables.items():
    df = df_from_rows(rows)
    con.register(f"df_{t}", df)
    con.execute(f"CREATE OR REPLACE TABLE {t} AS SELECT * FROM df_{t}")
    out = os.path.join(OUT_DIR, f"{t}.parquet")
    con.execute(f"COPY {t} TO '{out}' (FORMAT PARQUET)")
    print(f"Wrote {t}: {len(df)} rows")

con.close()
print(f"DuckDB at: {DB_PATH}")

# --- Upload to MinIO
print("Uploading to MinIO…")
s3 = boto3.client(
    "s3",
    endpoint_url=MINIO_ENDPOINT,
    aws_access_key_id=MINIO_ACCESS_KEY,
    aws_secret_access_key=MINIO_SECRET_KEY,
    config=Config(signature_version="s3v4"),
    region_name="us-east-1",
)

# Ensure bucket
buckets = [b["Name"] for b in s3.list_buckets().get("Buckets",[])]
if OMOP_BUCKET not in buckets:
    s3.create_bucket(Bucket=OMOP_BUCKET)

def up(local_path, key):
    s3.upload_file(local_path, OMOP_BUCKET, key, ExtraArgs={"ContentType":"application/octet-stream"})
    print(f"↑ s3://{OMOP_BUCKET}/{key}")

# upload DB
up(DB_PATH, f"{OMOP_PREFIX}/omop.duckdb")

# upload parquet tables
for t in tables.keys():
    p = os.path.join(OUT_DIR, f"{t}.parquet")
    up(p, f"{OMOP_PREFIX}/parquet/{t}.parquet")

print("Done.")
