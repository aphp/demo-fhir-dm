#!/usr/bin/env bash
set -euo pipefail

# FDW setup with quoted psql variables
psql -v ON_ERROR_STOP=1 \
  -h "$PGHOST" -p "$PGPORT" -U "$ADMIN_USER" -d "$TRANSFORM_DB" \
  -v EHR_HOST="'$EHR_HOST'" -v EHR_DB="'$EHR_DB'" -v EHR_PORT="'$EHR_PORT'" \
  -v EHR_USER="'$EHR_USER'" -v EHR_PASSWORD="'$EHR_PASSWORD'" \
  -f /sql/10_fdw_setup.sql

# Copy/refresh the 11 tables into transform_layer.ehr
psql -v ON_ERROR_STOP=1 \
  -h "$PGHOST" -p "$PGPORT" -U "$ADMIN_USER" -d "$TRANSFORM_DB" \
  -f /sql/20_sync_ehr.sql
