#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

NET="health_data_platform_network"
POSTGRES_SVC="health_data_platform_db_postgres"
HAPI_SVC="health_data_platform_hapi"
MINIO_SVC="health_data_platform_minio_s3"

# ---- Options -------
RESET="${RESET:-false}"          # RESET=true pour réinitialiser Postgres
SKIP_DBT="${SKIP_DBT:-false}"    # SKIP_DBT=true pour sauter la partie dbt
# --------------------

echo "🏁 Démarrage pipeline depuis: $ROOT"

cd "$ROOT"

# --------------------------------------------------------------------
# 0) (optionnel) RESET des volumes Postgres (perte de données)
# --------------------------------------------------------------------
if [[ "$RESET" == "true" ]]; then
  echo "⚠️  RESET demandé: arrêt des services & purge du volume Postgres"
  docker compose --profile full down -v --remove-orphans || true
  docker volume rm health_data_platform_postgres_data 2>/dev/null || true
fi

# Assurer les scripts d’init Postgres exécutables (si présents)
chmod +x init/*.sh 2>/dev/null || true

# --------------------------------------------------------------------
# 1) Démarrer Postgres seul et attendre l’init
# --------------------------------------------------------------------
echo "🟢 Démarrage Postgres…"
docker compose up -d postgres
echo "⏳ Attente init Postgres (regarder les logs quelques secondes)…"
# On attend quelques lignes d’initialisation
docker logs --since=5s -f "$POSTGRES_SVC" & sleep 10 || true
pkill -f "docker logs -f $POSTGRES_SVC" 2>/dev/null || true

# --------------------------------------------------------------------
# 2) Démarrer HAPI + MinIO + pgAdmin
# --------------------------------------------------------------------
echo "🟢 Démarrage HAPI + MinIO + pgAdmin…"
docker compose --profile full up -d pgadmin hapi minio

# Attendre que HAPI réponde sur /fhir/metadata via le réseau de compose
echo "⏳ Vérification santé HAPI…"
tries=0
until docker run --rm --network "$NET" curlimages/curl -sSf \
  "http://health_data_platform_hapi:8080/fhir/metadata" >/dev/null 2>&1; do
  tries=$((tries+1))
  if (( tries > 30 )); then
    echo "❌ HAPI ne répond pas sur health_data_platform_hapi:8080/fhir/metadata"
    echo "   Vérifiez 'docker compose ps' et les logs HAPI."
    exit 1
  fi
  sleep 5
done
echo "✅ HAPI est joignable."

# --------------------------------------------------------------------
# 3) (optionnel) Étape dbt pour construire la semantic_layer
# --------------------------------------------------------------------
if [[ "$SKIP_DBT" != "true" ]]; then
  echo "🧱 Étape dbt (semantic layer)…"
  pushd "$ROOT/data-transformer" >/dev/null

  # Pré-requis dbt (vous avez déjà docker-compose.yml et scripts dbt ici)
  docker compose run --rm dbt deps
  docker compose run --rm dbt seed --full-refresh
  docker compose run --rm dbt build

  # Merge SQLs vers semantic_layer (FDW + sync) si vous utilisez vos scripts
  if [[ -x merge_data_into_semantic_layer/run_merge.sh ]]; then
    merge_data_into_semantic_layer/run_merge.sh
  fi
  popd >/dev/null
else
  echo "⏭  Étape dbt SKIPPED (SKIP_DBT=true)."
fi

# --------------------------------------------------------------------
# 4) Export NDJSON vers MinIO (bucket source)
# --------------------------------------------------------------------
echo "🗃  Export NDJSON -> MinIO…"
pushd "$ROOT/minio_ndjson" >/dev/null

# Petit helper MinIO (facultatif) pour créer/voir le bucket
if [[ -f .env ]]; then
  # si vous souhaitez créer le bucket automatiquement :
  source .env
  MC_HOST="http://$MINIO_USER:$MINIO_PASSWORD@${MINIO_ENDPOINT#http://}"
  docker run --rm --network "$NET" \
    -e MC_HOST_minio="$MC_HOST" \
    --entrypoint /bin/sh minio/mc -lc "
      mc alias set minio '$MINIO_ENDPOINT' '$MINIO_USER' '$MINIO_PASSWORD' >/dev/null &&
      mc mb --ignore-existing minio/'$MINIO_BUCKET' &&
      mc ls minio
    " || true
fi

# L’export Python (votre script)
docker run --rm --network "$NET" -v "$PWD":/app -w /app \
  python:3.11-bullseye bash -lc '
    ./run_export.sh
  '
popd >/dev/null

# --------------------------------------------------------------------
# 5) minio_to_fhir : télécharger NDJSON, construire bundles, charger dans HAPI
# --------------------------------------------------------------------
echo "🏥 Injection NDJSON -> FHIR (HAPI)…"
pushd "$ROOT/minio_to_fhir" >/dev/null

# On s’assure des fins de ligne & permissions (utile si clone depuis Windows)
sed -i 's/\r$//' run_all.sh download_minio_resources.py prepare_fhir_bundles.py upload_fhir.py
chmod +x run_all.sh

# Ajuster HAPI_BASE_URL si besoin : on tente d’abord le DNS compose
# (health_data_platform_hapi:8080/fhir/). Si ça échoue, on bascule vers l’IP vue par nginx.
if grep -q '^HAPI_BASE_URL=' .env; then
  perl -pi -e 's/^HAPI_BASE_URL\s*=.*/HAPI_BASE_URL=http:\/\/health_data_platform_hapi:8080\/fhir\//' .env
fi

# Lancement pipeline Python dans un conteneur
set +e
docker run --rm \
  --network "$NET" \
  --env-file ./.env \
  -v "$PWD":/app -w /app \
  python:3.11-slim bash -lc '
    pip install -r requirements.txt &&
    python download_minio_resources.py &&
    python prepare_fhir_bundles.py &&
    python upload_fhir.py
  '
rc=$?
set -e

# Si échec sur l’URL DNS, on retente avec l’IP directe (fallback)
if [[ $rc -ne 0 ]]; then
  echo "⚠️  Retente avec IP HAPI directe (fallback)…"
  # Remplacez 172.26.0.4 par l’IP réelle du conteneur HAPI si besoin.
  perl -pi -e 's/^HAPI_BASE_URL\s*=.*/HAPI_BASE_URL=http:\/\/172.26.0.4:8080\/fhir\//' .env
  docker run --rm \
    --network "$NET" \
    --env-file ./.env \
    -v "$PWD":/app -w /app \
    python:3.11-slim bash -lc '
      pip install -r requirements.txt &&
      python download_minio_resources.py &&
      python prepare_fhir_bundles.py &&
      python upload_fhir.py
    '
fi

# Sanity check Patients
docker run --rm --network "$NET" curlimages/curl \
  -sS "http://health_data_platform_hapi:8080/fhir/Patient?_summary=count" \
  -H "Accept: application/fhir+json" | sed -n '1,120p'
popd >/dev/null

# --------------------------------------------------------------------
# 6) phir_to_omop : lire HAPI, créer OMOP (DuckDB) et pousser dans MinIO
# --------------------------------------------------------------------
echo "📦 OMOP (DuckDB) -> MinIO…"
pushd "$ROOT/phir_to_omop" >/dev/null

# S’assurer des credentials MinIO S3 pour boto3 (via .env du dossier)
if ! grep -q '^AWS_ACCESS_KEY_ID=' .env 2>/dev/null; then
  {
    echo 'AWS_ACCESS_KEY_ID=minioadmin'
    echo 'AWS_SECRET_ACCESS_KEY=minioadmin123'
    echo 'AWS_DEFAULT_REGION=us-east-1'
    echo 'S3_FORCE_PATH_STYLE=true'
  } >> .env
fi
# HAPI URL (par défaut via DNS compose)
if ! grep -q '^HAPI_BASE_URL=' .env 2>/dev/null; then
  echo 'HAPI_BASE_URL=http://health_data_platform_hapi:8080/fhir' >> .env
fi
# MINIO endpoint/bucket défaut si absents
grep -q '^MINIO_ENDPOINT=' .env || echo 'MINIO_ENDPOINT=http://data-platform-minio-s3:9000' >> .env
grep -q '^MINIO_BUCKET=' .env   || echo 'MINIO_BUCKET=omop-export' >> .env

docker run --rm \
  --network "$NET" \
  --env-file ./.env \
  -v "$PWD":/app -w /app \
  python:3.11-slim bash -lc '
    pip install -r requirements-omop.txt &&
    python omop_export_from_hapi.py
  '
popd >/dev/null

echo "🎉 Pipeline terminée avec succès."
echo "   - FHIR dispos dans HAPI (comptez vos ressources via /_summary=count)"
echo "   - OMOP (DuckDB) chargé dans MinIO (bucket omop-export par défaut)."
