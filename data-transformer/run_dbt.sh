#!/usr/bin/env bash
set -euo pipefail

# Always run from this folder
cd "$(dirname "$0")"

# Ensure writable dirs for the container
mkdir -p target logs dbt_packages

echo "==> dbt debug"
docker compose run --rm dbt debug

echo "==> dbt deps"
docker compose run --rm dbt deps

echo "==> dbt seed --full-refresh"
docker compose run --rm dbt seed --full-refresh

echo "==> dbt run"
docker compose run --rm dbt run

echo "==> dbt test"
docker compose run --rm dbt test

# Optional: generate docs (comment out if you don’t need them)
# echo "==> dbt docs generate"
# docker compose run --rm dbt docs generate

echo "✅ All dbt steps completed."
