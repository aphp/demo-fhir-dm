#!/usr/bin/env python3
# -*- coding: utf-8 -*-
import json
import os
import pathlib
from datetime import datetime, timezone
from typing import Dict, Any, List

IN_DIR = "_downloaded_ndjson"
OUT_DIR = "_bundles_json"
CHUNK_SIZE = 200  # tune to taste

# ---------- helpers ----------

def parse_any_dt(s: str) -> str:
    """
    Parse various timestamp shapes and return RFC3339 with timezone, e.g. 2025-10-10T08:49:07Z or +00:00
    We drop microseconds to be conservative with HAPI.
    """
    s = s.strip()
    # fix common bad shapes produced by earlier scripts
    s = s.replace(" ", "T")  # ensure 'T' separator
    if s.endswith("+00"):
        s = s + ":00"
    # Try several common layouts
    fmts = [
        "%Y-%m-%dT%H:%M:%S.%f%z",
        "%Y-%m-%dT%H:%M:%S%z",
        "%Y-%m-%d",
    ]
    for f in fmts:
        try:
            dt = datetime.strptime(s, f)
            # Normalize: second precision, keep timezone
            dt = dt.astimezone(dt.tzinfo or timezone.utc)
            return dt.strftime("%Y-%m-%dT%H:%M:%S%z")[:-2] + ":" + dt.strftime("%Y-%m-%dT%H:%M:%S%z")[-2:]
        except Exception:
            pass
    # last resort: try fromisoformat (Python 3.11 handles offsets)
    try:
        dt = datetime.fromisoformat(s.replace("Z", "+00:00"))
        return dt.astimezone(dt.tzinfo or timezone.utc).isoformat(timespec="seconds")
    except Exception:
        return s  # leave as-is; HAPI will complain if still invalid

def drop_keys(d: Dict[str, Any], preds) -> None:
    for k in list(d.keys()):
        if preds(k):
            d.pop(k, None)

def ensure_meta(d: Dict[str, Any]) -> Dict[str, Any]:
    m = d.get("meta") or {}
    d["meta"] = m
    return m

# ---------- Patient mapping ----------

def to_fhir_patient(src: Dict[str, Any]) -> Dict[str, Any]:
    """Map your custom Patient shape to a valid FHIR Patient."""
    dst: Dict[str, Any] = {"resourceType": "Patient"}

    # id
    if "id" in src:
        dst["id"] = src["id"]

    # meta.lastUpdated (from last_updated)
    lu = src.get("last_updated")
    if lu:
        meta = ensure_meta(dst)
        meta["lastUpdated"] = parse_any_dt(lu)

    # language
    if "resource_language" in src and src["resource_language"]:
        dst["language"] = src["resource_language"]

    # active
    if "active" in src:
        dst["active"] = bool(src["active"])

    # identifier(s)
    idents = []
    for it in (src.get("identifiers") or []):
        if not it:
            continue
        # Already very close to FHIR; just keep allowed keys
        keep = {k: it[k] for k in it.keys() & {"use", "type", "system", "value", "assigner", "period"}}
        if keep:
            idents.append(keep)

    # Optional extra business identifiers
    if src.get("nss_identifier"):
        idents.append({
            "system": "https://example.org/id/nss",
            "value": str(src["nss_identifier"])
        })
    if src.get("ins_nir_identifier"):
        idents.append({
            "system": "https://fhir.fr/identifier/ins-nir",
            "value": str(src["ins_nir_identifier"])
        })
    if idents:
        dst["identifier"] = idents

    # name(s)
    names = src.get("names") or []
    if names:
        # Keep allowed keys for HumanName
        dst["name"] = [{k: n[k] for k in n.keys() & {"use", "text", "family", "given", "prefix", "suffix", "period"}} for n in names]

    # gender
    if src.get("gender"):
        dst["gender"] = src["gender"]

    # birthDate
    if src.get("birth_date"):
        # birthDate is a date; keep as-is if valid shape
        dst["birthDate"] = str(src["birth_date"])

    # deceased[x]
    if isinstance(src.get("deceased_x"), dict):
        dx = src["deceased_x"]
        if "valueBoolean" in dx:
            dst["deceasedBoolean"] = bool(dx["valueBoolean"])
        elif "valueDateTime" in dx:
            dst["deceasedDateTime"] = parse_any_dt(str(dx["valueDateTime"]))
    elif src.get("deceased_date_time"):
        dst["deceasedDateTime"] = parse_any_dt(str(src["deceased_date_time"]))

    # maritalStatus (if provided already in FHIR shape)
    if isinstance(src.get("marital_status"), dict):
        dst["maritalStatus"] = src["marital_status"]

    # address (looks already FHIR-ish, keep only valid members)
    addrs = []
    for a in (src.get("address") or []):
        keep = {k: a[k] for k in a.keys() & {"use","type","text","line","city","district","state","postalCode","country","period","extension"}}
        if keep:
            addrs.append(keep)
    if addrs:
        dst["address"] = addrs

    # telecom (if any)
    if src.get("telecoms"):
        dst["telecom"] = src["telecoms"]

    # generalPractitioner / managingOrganization / contact — pass-through when already FHIR
    for k in ("general_practitioners","managing_organization","contacts","communications"):
        if src.get(k):
            # rename to FHIR if needed
            if k == "general_practitioners":
                dst["generalPractitioner"] = src[k]
            elif k == "managing_organization":
                dst["managingOrganization"] = src[k]
            elif k == "contacts":
                dst["contact"] = src[k]
            elif k == "communications":
                dst["communication"] = src[k]

    # remove any stray custom helper fields if we accidentally copied them
    drop_keys(dst, lambda kk: kk.startswith("address_extension_") or kk.endswith("_x") or "_" in kk and kk not in {"lastUpdated"})  # conservative
    return dst

# ---------- bundling ----------

def make_entry(resource: Dict[str, Any]) -> Dict[str, Any]:
    rtype = resource.get("resourceType")
    rid = resource.get("id")
    if rid:
        return {"request": {"method": "PUT", "url": f"{rtype}/{rid}"}, "resource": resource}
    return {"request": {"method": "POST", "url": rtype}, "resource": resource}

def write_bundle(path_base: str, idx: int, entries: List[Dict[str, Any]]) -> pathlib.Path:
    bundle = {"resourceType": "Bundle", "type": "transaction", "entry": entries}
    out = pathlib.Path(OUT_DIR, f"{path_base}_bundle_{idx:05d}.json")
    out.write_text(json.dumps(bundle, ensure_ascii=False))
    return out

def convert_one(file_path: pathlib.Path) -> int:
    base = file_path.stem  # e.g. "Patient"
    produced = 0
    entries: List[Dict[str, Any]] = []
    with file_path.open("rb") as f:
        for ln, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            obj = json.loads(line)
            # If resourceType is missing, infer from filename
            rtype = obj.get("resourceType") or base
            obj["resourceType"] = rtype

            # Fix last_updated -> meta.lastUpdated for *all* resources if present and not already in meta
            lu = obj.get("last_updated")
            if lu:
                meta = obj.get("meta") or {}
                meta["lastUpdated"] = parse_any_dt(str(lu))
                obj["meta"] = meta
                obj.pop("last_updated", None)

            # Patient-specific mapping from your custom keys to FHIR
            if rtype == "Patient":
                obj = to_fhir_patient(obj)

            # add entry
            entries.append(make_entry(obj))
            if len(entries) == CHUNK_SIZE:
                produced += 1
                write_bundle(base, produced, entries)
                entries = []

    if entries:
        produced += 1
        write_bundle(base, produced, entries)

    print(f"→ {file_path.name}: wrote {produced} bundle(s)")
    return produced

def main():
    pathlib.Path(OUT_DIR).mkdir(exist_ok=True)
    files = sorted(pathlib.Path(IN_DIR).glob("*.ndjson"))
    if not files:
        print(f"No NDJSON files in {IN_DIR}")
        return
    total = 0
    for p in files:
        total += convert_one(p)
    print(f"Done. {total} bundle file(s) created in {OUT_DIR}")

if __name__ == "__main__":
    main()
