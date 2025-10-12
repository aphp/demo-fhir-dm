BEGIN;

CREATE SCHEMA IF NOT EXISTS ehr_fdw;
CREATE SCHEMA IF NOT EXISTS ehr;

CREATE EXTENSION IF NOT EXISTS postgres_fdw;

-- Always recreate the server
DROP SERVER IF EXISTS ehr_server CASCADE;

CREATE SERVER ehr_server
  FOREIGN DATA WRAPPER postgres_fdw
  OPTIONS (host :EHR_HOST, dbname :EHR_DB, port :EHR_PORT);

-- Mapping for transform_user (DO NOT wrap :vars in quotes here)
DROP USER MAPPING IF EXISTS FOR transform_user SERVER ehr_server;

CREATE USER MAPPING FOR transform_user
  SERVER ehr_server
  OPTIONS (user :EHR_USER, password :EHR_PASSWORD, password_required 'false');

-- Grants so transform_user can create foreign tables in ehr_fdw
GRANT USAGE ON FOREIGN SERVER ehr_server TO transform_user;
GRANT USAGE, CREATE ON SCHEMA ehr_fdw TO transform_user;
GRANT USAGE, CREATE ON SCHEMA ehr TO transform_user; 

-- Do the drops + import AS transform_user (so ownership matches)
SET ROLE transform_user;

DO $$ DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'patient','patient_adresse','donnees_pmsi','diagnostics','actes','biologie',
    'prescription','posologie','administration','dossier_soins','style_vie'
  ]
  LOOP
    EXECUTE format('DROP FOREIGN TABLE IF EXISTS ehr_fdw.%I CASCADE;', t);
  END LOOP;
END $$;

IMPORT FOREIGN SCHEMA public
  LIMIT TO (patient, patient_adresse, donnees_pmsi, diagnostics, actes, biologie,
            prescription, posologie, administration, dossier_soins, style_vie)
  FROM SERVER ehr_server INTO ehr_fdw;

RESET ROLE;

-- transform schema usage for transform_user (local copies are created in step 20)
GRANT USAGE ON SCHEMA ehr TO transform_user;

COMMIT;
