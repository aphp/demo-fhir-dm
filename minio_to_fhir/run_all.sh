#!/usr/bin/env bash
set -euo pipefail

echo "==> Step 1: download from MinIO"
python3 download_minio_resources.py

echo "==> Step 2: build FHIR bundles"
python3 prepare_fhir_bundles.py

echo "==> Step 3: upload bundles to HAPI"
python3 upload_fhir.py
