-- Run the refresh as transform_user so FDW mapping applies
SET ROLE transform_user;

DO $$ DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'patient','patient_adresse','donnees_pmsi','diagnostics','actes','biologie',
    'prescription','posologie','administration','dossier_soins','style_vie'
  ]
  LOOP
    -- create local table the first time (owned by transform_user)
    IF to_regclass('ehr.' || t) IS NULL THEN
      EXECUTE format('CREATE TABLE ehr.%I AS TABLE ehr_fdw.%I WITH NO DATA;', t, t);
    END IF;

    -- refresh data
    EXECUTE format('TRUNCATE TABLE ehr.%I;', t);
    EXECUTE format('INSERT INTO ehr.%I SELECT * FROM ehr_fdw.%I;', t, t);
  END LOOP;
END $$;

-- optional: grant read access to others (keep if needed)
GRANT SELECT ON ALL TABLES IN SCHEMA ehr TO transform_user;
ALTER DEFAULT PRIVILEGES IN SCHEMA ehr GRANT SELECT ON TABLES TO transform_user;

RESET ROLE;
