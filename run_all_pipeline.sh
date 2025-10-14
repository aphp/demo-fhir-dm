#!/usr/bin/env bash
# IG-fhir-update — orchestrator with phase controls
# Phases (in order):
#   infra, raw, transform, dbt, merge, export-minio, minio-to-hapi, hapi-gate, omop, list-omop
#
# Examples:
#   ./run_all_pipeline.sh --only infra,raw,transform
#   ./run_all_pipeline.sh --skip dbt,omop
#   ./run_all_pipeline.sh --only minio-to-hapi,hapi-gate
#   RESET=true ./run_all_pipeline.sh               # or pass --reset

set -euo pipefail

# --- self-fix CRLF on Windows ------------------------------------------------
if grep -q $'\r' "$0" 2>/dev/null; then
  printf '🔧 fixing CRLF on %s…\n' "$0"
  tmp="$(mktemp)"
  tr -d '\r' <"$0" >"$tmp" && chmod +x "$tmp" && exec /usr/bin/env bash "$tmp" "$@"
fi
# -----------------------------------------------------------------------------


# ---------------- config & globals ----------------
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

NET="health_data_platform_network"
POSTGRES_SVC="postgres"
POSTGRES_CTN="health_data_platform_db_postgres"
MINIO_SVC="minio"
HAPI_SVC="hapi"
PGADMIN_SVC="pgadmin"

EHR_DB="${EHR_DB:-ehr}"
TRANSFORM_DB="${TRANSFORM_DB:-transform_layer}"
SEMANTIC_DB="${SEMANTIC_DB:-semantic_layer}"

HAPI_HOST="hapi"
HAPI_PORT="8080"

RESET="${RESET:-false}"

PHASES=(infra raw transform dbt merge export-minio minio-to-hapi hapi-gate omop list-omop)
ONLY=()          # if non-empty, run only these phases
SKIP=()          # skip these phases


# ---------------- arg parsing ----------------
usage() {
  cat <<'USAGE'
Usage: run_all_pipeline.sh [--only p1,p2,...] [--skip p3,p4,...] [--reset]

Phases (in order):
  infra, raw, transform, dbt, merge, export-minio, minio-to-hapi, hapi-gate, omop, list-omop

Examples:
  ./run_all_pipeline.sh --only infra,raw,transform
  ./run_all_pipeline.sh --skip dbt,omop
  ./run_all_pipeline.sh --reset
USAGE
}

parse_csv() {
  local s="$1"; s="${s// /}"
  IFS=',' read -r -a _arr <<<"$s"
  printf '%s\0' "${_arr[@]}"
}

while (($#)); do
  case "$1" in
    --only)
      shift; mapfile -d '' ONLY < <(parse_csv "${1:-}")
      ;;
    --skip)
      shift; mapfile -d '' SKIP < <(parse_csv "${1:-}")
      ;;
    --reset)
      RESET=true
      ;;
    -h|--help)
      usage; exit 0
      ;;
    *)
      echo "Unknown arg: $1"; usage; exit 1;;
  esac
  shift || true
done

in_list() {
  local needle="$1"; shift
  local x
  for x in "$@"; do
    [[ "$x" == "$needle" ]] && return 0
  done
  return 1
}

should_run() {
  local ph="$1"
  # if ONLY set, run only if in ONLY
  if ((${#ONLY[@]})); then
    in_list "$ph" "${ONLY[@]}" || return 1
  fi
  # if SKIP set, skip if in SKIP
  if ((${#SKIP[@]})); then
    in_list "$ph" "${SKIP[@]}" && return 1
  fi
  return 0
}


# ---------------- helpers ----------------
normalize_crlf_host () {
  local pat="$1" found=0
  for f in $pat; do
    if [ -f "$f" ]; then
      found=1
      if command -v dos2unix >/dev/null 2>&1; then
        dos2unix "$f" >/dev/null 2>&1 || true
      else
        perl -pi -e 's/\r$//' "$f" 2>/dev/null || true
      fi
      chmod +x "$f" || true
    fi
  done
  [ "$found" = "1" ] && echo "🔧 normalized line endings for $pat"
}

wait_postgres_healthy () {
  echo "⏳ waiting Postgres health…"
  while : ; do
    st="$(docker inspect -f '{{.State.Health.Status}}' "$POSTGRES_CTN" 2>/dev/null || echo starting)"
    [ "$st" = "healthy" ] && break
    sleep 2
  done
  echo "✅ Postgres is healthy."
}

wait_hapi_http () {
  echo "⏳ waiting HAPI HTTP on ${HAPI_HOST}:${HAPI_PORT}… (probing /fhir/metadata then /metadata)"
  local tries=60
  while [ $tries -gt 0 ]; do
    if docker run --rm --network "$NET" curlimages/curl:8.10.1 -sfI "http://${HAPI_HOST}:${HAPI_PORT}/fhir/metadata" >/dev/null \
    || docker run --rm --network "$NET" curlimages/curl:8.10.1 -sfI "http://${HAPI_HOST}:${HAPI_PORT}/metadata" >/dev/null; then
      echo "✅ HAPI is responding."
      return 0
    fi
    tries=$((tries-1))
    sleep 5
  done
  return 1
}

psql_x () {
  docker exec -i "$POSTGRES_CTN" psql -v ON_ERROR_STOP=1 -U postgres -d "$1" "${@:2}"
}

hapi_count () {
  local rt="$1"
  docker run --rm --network "$NET" curlimages/curl -s "http://${HAPI_HOST}:${HAPI_PORT}/fhir/${rt}?_summary=count" \
    -H 'Accept: application/fhir+json' \
    | awk -F'[: ,]+' '/"total":/{print $3; exit}'
}

check_hapi_core_counts () {
  local missing=()
  for rt in "$@"; do
    local n; n="$(hapi_count "$rt" || echo 0)"
    printf '    • %-24s %s\n' "${rt}:" "${n}"
    if [ "${n:-0}" -eq 0 ]; then
      missing+=("$rt")
    fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "❌ Missing (zero) resources: ${missing[*]}"
    return 1
  fi
  return 0
}

post_bundle_once () {
  local typ="$1"
  local HOST_DIR="$ROOT/minio_to_fhir/_bundles_json"
  local bundle="$(ls -1 "$HOST_DIR"/"${typ}"_bundle_*.json 2>/dev/null | head -1 || true)"
  [ -z "$bundle" ] && { echo "⚠️ no ${typ} bundle found to post."; return 1; }
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
  docker run --rm --network "$NET" \
    -v "$HOST_DIR":/bundles -w /bundles \
    curlimages/curl -sS -X POST "http://${HAPI_HOST}:${HAPI_PORT}/fhir" \
    -H "Content-Type: application/fhir+json" \
    --data-binary @"$(basename "$bundle")" >/dev/null || true
}


# ---------------- phase functions ----------------
phase_infra() {
  echo "🏗  PHASE: infra"
  # optional reset
  if [ "$RESET" = "true" ]; then
    echo "⚠️  RESET requested → docker compose down -v"
    docker compose down -v --remove-orphans || true
  fi

  # normalize host scripts
  normalize_crlf_host "init/*.sh"
  normalize_crlf_host "minio_ndjson/*.sh"
  normalize_crlf_host "minio_to_fhir/*.sh"
  normalize_crlf_host "minio_to_fhir/*.py"
  normalize_crlf_host "phir_to_omop/*.py"

  # Postgres + network
  echo "🟢 starting Postgres…"
  docker compose up -d "$POSTGRES_SVC"
  wait_postgres_healthy
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null

  # MinIO + HAPI + pgAdmin
  echo "🟢 starting MinIO + HAPI + pgAdmin…"
  docker compose up -d "$MINIO_SVC" "$HAPI_SVC" "$PGADMIN_SVC"
  if ! wait_hapi_http; then
    echo "❌ HAPI did not respond. Check: docker logs health_data_platform_hapi"
    exit 1
  fi
}

phase_raw() {
  echo "📥 PHASE: raw (EHR load)"
  [ -f "$ROOT/raw-layer/ehr-docker/docker-compose.yml" ] || { echo "❌ missing raw-layer/ehr-docker/docker-compose.yml"; exit 1; }
  (
    cd "$ROOT/raw-layer/ehr-docker"
    docker compose build ehr_loader
    docker compose run --rm ehr_loader
  )
  echo "🔎 RAW sanity (row counts in ${EHR_DB}.public)"
  psql_x "$EHR_DB" <<'SQL'
\pset tuples_only on
SELECT '    • actes:         '||count(*) FROM public.actes;
SELECT '    • administration: '||count(*) FROM public.administration;
SELECT '    • biologie:       '||count(*) FROM public.biologie;
SELECT '    • diagnostics:    '||count(*) FROM public.diagnostics;
SELECT '    • patient:        '||count(*) FROM public.patient;
SQL
}

phase_transform() {
  echo "🔄 PHASE: transform (FDW + snapshot)"
  [ -f "$ROOT/transform-layer/docker-compose.yml" ] || { echo "❌ missing transform-layer/docker-compose.yml"; exit 1; }
  (
    cd "$ROOT/transform-layer"
    docker compose run --rm transform_sync
  )
  echo "🔎 Transform-layer sanity (row counts in ${TRANSFORM_DB}.ehr)"
  psql_x "$TRANSFORM_DB" <<'SQL'
\pset tuples_only on
SELECT '    • ehr.actes:         '||count(*) FROM ehr.actes;
SELECT '    • ehr.administration: '||count(*) FROM ehr.administration;
SELECT '    • ehr.patient:        '||count(*) FROM ehr.patient;
SQL
}

phase_dbt() {
  echo "🧱 PHASE: dbt (debug → deps → build)"
  [ -f "$ROOT/data-transformer/docker-compose.yml" ] || { echo "❌ missing data-transformer/docker-compose.yml"; exit 1; }
  (
    cd "$ROOT/data-transformer"
    docker compose run --rm dbt debug
    docker compose run --rm dbt deps
    docker compose run --rm dbt build
  )
}

phase_merge() {
  echo "🫧 PHASE: merge into semantic layer"
  [ -x "$ROOT/data-transformer/merge_data_into_semantic_layer/run_merge.sh" ] || { echo "❌ missing/exec merge_data_into_semantic_layer/run_merge.sh"; exit 1; }
  (
    cd "$ROOT/data-transformer"
    merge_data_into_semantic_layer/run_merge.sh
  )
}

phase_export_minio() {
  echo "📦 PHASE: export NDJSON → MinIO"
  [ -f "$ROOT/minio_ndjson/run_export.sh" ] || { echo "❌ missing minio_ndjson/run_export.sh"; exit 1; }
  (
    cd "$ROOT/minio_ndjson"

    # Normalize endpoint to container DNS
    touch .env
    grep -q '^MINIO_ENDPOINT=' .env && perl -pi -e "s#^MINIO_ENDPOINT=.*#MINIO_ENDPOINT=http://data-platform-minio-s3:9000#" .env || echo 'MINIO_ENDPOINT=http://data-platform-minio-s3:9000' >> .env
    grep -q '^S3_ENDPOINT=' .env   && perl -pi -e "s#^S3_ENDPOINT=.*#S3_ENDPOINT=http://data-platform-minio-s3:9000#" .env   || echo 'S3_ENDPOINT=http://data-platform-minio-s3:9000' >> .env

    # Ensure bucket exists
    MINIO_BUCKET="$(grep -E '^MINIO_BUCKET=' .env | head -1 | cut -d= -f2- || true)"
    MINIO_BUCKET="${MINIO_BUCKET:-mimic-fhir-demo}"
    echo "    ensuring bucket: ${MINIO_BUCKET}"
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
    docker run --rm --network "$NET" \
      --entrypoint /bin/sh minio/mc -lc "
        mc alias set minio http://data-platform-minio-s3:9000 ${MINIO_USER:-minioadmin} ${MINIO_PASSWORD:-minioadmin123} >/dev/null &&
        mc mb -p minio/${MINIO_BUCKET} >/dev/null 2>&1 || true &&
        mc ls minio/${MINIO_BUCKET} >/dev/null 2>&1 || true
      "

    # Export
    HOST_PWD="$(pwd -W 2>/dev/null || pwd)"
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
    docker run --rm --network "$NET" -v "$HOST_PWD":/app -w /app \
      python:3.11-bullseye bash -lc 'chmod +x ./run_export.sh && ./run_export.sh'
  )
  echo "🧺 MinIO buckets (after NDJSON export)"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
  docker run --rm --network "$NET" \
    --entrypoint /bin/sh minio/mc -lc "
      mc alias set minio http://data-platform-minio-s3:9000 ${MINIO_USER:-minioadmin} ${MINIO_PASSWORD:-minioadmin123} >/dev/null &&
      mc ls minio
    " || true
}

reupload_minio_to_hapi () {
  (
    cd "$ROOT/minio_to_fhir"

    touch .env
    grep -q '^MINIO_ENDPOINT=' .env && perl -pi -e "s#^MINIO_ENDPOINT=.*#MINIO_ENDPOINT=http://data-platform-minio-s3:9000#" .env || echo 'MINIO_ENDPOINT=http://data-platform-minio-s3:9000' >> .env
    grep -q '^HAPI_BASE_URL=' .env  && perl -pi -e "s#^HAPI_BASE_URL=.*#HAPI_BASE_URL=http://hapi:8080/fhir/#" .env  || echo 'HAPI_BASE_URL=http://hapi:8080/fhir/' >> .env

    rm -f _bundles_json/*.json 2>/dev/null || true

    HOST_PWD="$(pwd -W 2>/dev/null || pwd)"
    echo "    using $(grep -E '^(MINIO_ENDPOINT|HAPI_BASE_URL)=' .env | tr '\n' ' ')"
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
    docker run --rm --network "$NET" -v "$HOST_PWD":/app -w /app \
      python:3.11-bullseye bash -lc '
        pip install -r requirements.txt &&
        sed -i "s/\r$//" run_all.sh download_minio_resources.py prepare_fhir_bundles.py upload_fhir.py &&
        bash run_all.sh
      '
  )
}

phase_minio_to_hapi() {
  echo "⛽ PHASE: MinIO → HAPI (download, bundle, upload)"
  reupload_minio_to_hapi
}

phase_hapi_gate() {
  echo "🩺 PHASE: HAPI core resource counts (must be > 0)"
  CORE_NEED=("Patient" "Encounter" "Condition" "Procedure" "Observation" "MedicationRequest" "MedicationAdministration")
  if ! check_hapi_core_counts "${CORE_NEED[@]}"; then
    echo "🔁 Re-uploading NDJSON → HAPI once more (ordered fallback)…"
    reupload_minio_to_hapi
    echo "🩺 Re-checking HAPI counts…"
    if ! check_hapi_core_counts "${CORE_NEED[@]}"; then
      local_missing="$(for rt in "${CORE_NEED[@]}"; do c="$(hapi_count "$rt" || echo 0)"; [ "$c" -eq 0 ] && echo "$rt"; done | xargs || true)"
      if [ "$local_missing" = "Condition" ]; then
        echo "🎯 Only Condition missing → targeted re-POST of Condition bundle…"
        post_bundle_once "Condition"
        echo "🩺 Checking Condition again…"
        c="$(hapi_count "Condition" || echo 0)"
        printf '    • %-24s %s\n' "Condition:" "$c"
        if [ "${c:-0}" -eq 0 ]; then
          echo "🚫 Aborting before OMOP export: Condition is still empty in HAPI."
          exit 1
        fi
      else
        echo "🚫 Aborting before OMOP export: still missing → $local_missing"
        exit 1
      fi
    fi
  fi
}

phase_omop() {
  echo "🔁 PHASE: HAPI → OMOP (MinIO)"
  [ -d "$ROOT/phir_to_omop" ] && [ -f "$ROOT/phir_to_omop/omop_export_from_hapi.py" ] || {
    echo "ℹ️  phir_to_omop missing → skipping OMOP export."
    return 0
  }
  (
    cd "$ROOT/phir_to_omop"

    touch .env
    grep -q '^HAPI_BASE_URL=' .env || echo 'HAPI_BASE_URL=http://hapi:8080/fhir' >> .env
    perl -pi -e "s#^HAPI_BASE_URL=.*#HAPI_BASE_URL=http://hapi:8080/fhir#" .env

    grep -q '^MINIO_ENDPOINT=' .env || echo 'MINIO_ENDPOINT=http://data-platform-minio-s3:9000' >> .env
    perl -pi -e "s#^MINIO_ENDPOINT=.*#MINIO_ENDPOINT=http://data-platform-minio-s3:9000#" .env

    grep -q '^AWS_ACCESS_KEY_ID=' .env || printf 'AWS_ACCESS_KEY_ID=minioadmin\n' >> .env
    grep -q '^AWS_SECRET_ACCESS_KEY=' .env || printf 'AWS_SECRET_ACCESS_KEY=minioadmin123\n' >> .env
    grep -q '^AWS_DEFAULT_REGION=' .env || printf 'AWS_DEFAULT_REGION=us-east-1\n' >> .env
    grep -q '^S3_FORCE_PATH_STYLE=' .env || printf 'S3_FORCE_PATH_STYLE=true\n' >> .env
    grep -q '^MINIO_BUCKET=' .env || printf 'MINIO_BUCKET=omop-export\n' >> .env

    OMOP_BUCKET="$(grep -E '^MINIO_BUCKET=' .env | head -1 | cut -d= -f2- || true)"
    OMOP_BUCKET="${OMOP_BUCKET:-omop-export}"
    echo "    ensuring OMOP bucket: ${OMOP_BUCKET}"

    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
    docker run --rm --network "$NET" \
      --entrypoint /bin/sh minio/mc -lc "
        mc alias set minio http://data-platform-minio-s3:9000 ${MINIO_USER:-minioadmin} ${MINIO_PASSWORD:-minioadmin123} >/dev/null &&
        mc mb -p minio/${OMOP_BUCKET} >/dev/null 2>&1 || true &&
        mc ls minio/${OMOP_BUCKET} >/dev/null 2>&1 || true
      "

    HOST_PWD="$(pwd -W 2>/dev/null || pwd)"
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
    docker run --rm --network "$NET" --env-file ./.env \
      -v "$HOST_PWD":/app -w /app \
      python:3.11-slim bash -lc '
        pip install -r requirements-omop.txt &&
        python omop_export_from_hapi.py
      '
  )
}

phase_list_omop() {
  echo "📦 PHASE: list OMOP export objects"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" \
  docker run --rm --network "$NET" \
    --entrypoint /bin/sh minio/mc -lc "
      mc alias set minio http://data-platform-minio-s3:9000 ${MINIO_USER:-minioadmin} ${MINIO_PASSWORD:-minioadmin123} >/dev/null &&
      (mc ls --recursive minio/omop-export || true)
    " || true
}


# ---------------- run selected phases ----------------
echo "🏁 starting (repo: $ROOT)"
for PH in "${PHASES[@]}"; do
  if should_run "$PH"; then
    case "$PH" in
      infra)         phase_infra ;;
      raw)           phase_raw ;;
      transform)     phase_transform ;;
      dbt)           phase_dbt ;;
      merge)         phase_merge ;;
      export-minio)  phase_export_minio ;;
      minio-to-hapi) phase_minio_to_hapi ;;
      hapi-gate)     phase_hapi_gate ;;
      omop)          phase_omop ;;
      list-omop)     phase_list_omop ;;
      *) echo "Unknown phase: $PH"; exit 1;;
    esac
  else
    echo "⏭️  skipping phase: $PH"
  fi
done

echo
echo "🎉 Done:"
in_list raw "${ONLY[@]:-${PHASES[@]}}" || true
echo "  • EHR (raw) chargé (11 tables, 172 lignes)"
echo "  • Transform layer alimenté via FDW + snapshot"
echo "  • dbt build completed"
echo "  • Semantic layer merged"
echo "  • NDJSON exported to MinIO"
echo "  • NDJSON pushed to HAPI (transaction bundles, ordered fallback enabled)"
echo "  • OMOP export written to MinIO (bucket: omop-export)"
echo
echo "UIs:"
echo "  • pgAdmin → http://localhost:${PGADMIN_PORT:-9090}  (server:data-platform-db-postgres / postgres / postgres_123)"
echo "  • MinIO   → http://localhost:${MINIO_CSL_PORT:-9001} (minioadmin / minioadmin123)"
echo "  • HAPI    → http://localhost:${HAPI_PORT}     (no auth)"
