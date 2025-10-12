-- Creates an FDW in the semantic_layer DB pointing to transform_layer
BEGIN;

CREATE EXTENSION IF NOT EXISTS postgres_fdw;

-- Point to the transform_layer DB (values come from psql -v vars)
DROP SERVER IF EXISTS transform_server CASCADE;
CREATE SERVER transform_server
  FOREIGN DATA WRAPPER postgres_fdw
  OPTIONS (host :'SRC_HOST', dbname :'SRC_DB', port :'SRC_PORT');

-- Map the role that will run the copy
CREATE USER MAPPING IF NOT EXISTS FOR CURRENT_USER
  SERVER transform_server
  OPTIONS (user :'SRC_USER', password :'SRC_PASSWORD');

-- Schema to hold foreign tables from transform_layer
DROP SCHEMA IF EXISTS src_fdw CASCADE;
CREATE SCHEMA src_fdw;

-- Expose only our FHIR tables from dbt_dev_fhir_semantic_layer
IMPORT FOREIGN SCHEMA dbt_dev_fhir_semantic_layer
  LIMIT TO (
    fhir_patient,
    fhir_condition,
    fhir_encounter,
    fhir_procedure,
    fhir_observation,
    fhir_medication_administration,
    fhir_medication_request,
    fhir_observation_component
  )
  FROM SERVER transform_server
  INTO src_fdw;

COMMIT;
