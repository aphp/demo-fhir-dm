#!/usr/bin/env bash
set -euo pipefail

DB_CONT="health_data_platform_db_postgres"
SRC_DB="transform_layer"
SRC_SCHEMA="dbt_dev_fhir_semantic_layer"
TARGET_DB="semantic_layer"

say() { printf '\n==> %s\n' "$*"; }

say "Connectivity check"
docker exec -i "$DB_CONT" psql -U postgres -d "$TARGET_DB" -v ON_ERROR_STOP=1 -c "select 1;" >/dev/null

say "Create/refresh FDW in ${TARGET_DB} pointing to ${SRC_DB}.${SRC_SCHEMA}"
docker exec -i "$DB_CONT" psql -U postgres -d "$TARGET_DB" -v ON_ERROR_STOP=1 <<SQL
\\pset pager off
BEGIN;

CREATE EXTENSION IF NOT EXISTS postgres_fdw;

-- Recreate FDW server and mapping
DROP SERVER IF EXISTS transform_server CASCADE;
CREATE SERVER transform_server
  FOREIGN DATA WRAPPER postgres_fdw
  OPTIONS (host 'localhost', dbname '${SRC_DB}', port '5432');

DROP USER MAPPING IF EXISTS FOR CURRENT_USER SERVER transform_server;
CREATE USER MAPPING FOR CURRENT_USER SERVER transform_server;

DROP SCHEMA IF EXISTS src_fdw CASCADE;
CREATE SCHEMA src_fdw;

IMPORT FOREIGN SCHEMA ${SRC_SCHEMA}
  FROM SERVER transform_server
  INTO src_fdw;

COMMIT;

-- Show source counts
SELECT 'src_fdw.fhir_condition' AS tbl, count(*) FROM src_fdw.fhir_condition
UNION ALL SELECT 'src_fdw.fhir_encounter', count(*) FROM src_fdw.fhir_encounter
UNION ALL SELECT 'src_fdw.fhir_medication_administration', count(*) FROM src_fdw.fhir_medication_administration
UNION ALL SELECT 'src_fdw.fhir_medication_request', count(*) FROM src_fdw.fhir_medication_request
UNION ALL SELECT 'src_fdw.fhir_observation', count(*) FROM src_fdw.fhir_observation
UNION ALL SELECT 'src_fdw.fhir_observation_component', count(*) FROM src_fdw.fhir_observation_component
UNION ALL SELECT 'src_fdw.fhir_patient', count(*) FROM src_fdw.fhir_patient
UNION ALL SELECT 'src_fdw.fhir_procedure', count(*) FROM src_fdw.fhir_procedure
ORDER BY 1;
SQL

say "Delete in child->parent order, then insert in parent->child order (auto-aligned & type-safe)"
docker exec -i "$DB_CONT" psql -U postgres -d "$TARGET_DB" -v ON_ERROR_STOP=1 <<'SQL'
\pset pager off

DO $$
DECLARE
  del_order text[] := ARRAY[
    'fhir_observation_component',
    'fhir_observation',
    'fhir_medication_administration',
    'fhir_medication_request',
    'fhir_procedure',
    'fhir_condition',
    'fhir_encounter',
    'fhir_patient'
  ];

  ins_order text[] := ARRAY[
    'fhir_patient',
    'fhir_encounter',
    'fhir_condition',
    'fhir_procedure',
    'fhir_medication_request',
    'fhir_medication_administration',
    'fhir_observation'
    -- fhir_observation_component handled separately below
  ];

  tbl text;
  cols_target text;
  cols_select text;
  skipped_cnt bigint;
BEGIN
  -- DELETE children → parents
  FOREACH tbl IN ARRAY del_order LOOP
    IF EXISTS (SELECT 1 FROM information_schema.tables
               WHERE table_schema='public' AND table_name=tbl) THEN
      EXECUTE format('DELETE FROM public.%I;', tbl);
      RAISE INFO 'Deleted from %', tbl;
    END IF;
  END LOOP;

  -- INSERT parents → children (except component) with per-column casting
  FOREACH tbl IN ARRAY ins_order LOOP
    IF NOT EXISTS (SELECT 1 FROM information_schema.tables
                   WHERE table_schema='public' AND table_name=tbl) THEN
      CONTINUE;
    END IF;

    WITH tgt AS (
      SELECT a.attname AS col_name,
             format_type(a.atttypid, a.atttypmod) AS col_type
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid
      WHERE n.nspname='public'
        AND c.relname=tbl
        AND a.attnum > 0
        AND NOT a.attisdropped
      ORDER BY a.attnum
    ),
    src AS (
      SELECT
        column_name AS col_name,
        udt_name    AS src_udt,
        data_type   AS src_data_type
      FROM information_schema.columns
      WHERE table_schema='src_fdw'
        AND table_name=tbl
    ),
    mapped AS (
      SELECT
        t.col_name,
        t.col_type,
        s.src_udt,
        CASE
          -- SPECIAL OVERRIDE for fhir_encounter text constraints
          WHEN tbl = 'fhir_encounter' AND t.col_name IN ('admit_source_text','discharge_disposition_text')
            THEN format('NULL::%s', t.col_type)

          -- No source column -> NULL::target_type
          WHEN s.col_name IS NULL
            THEN format('NULL::%s', t.col_type)

          -- Target expects jsonb -> convert appropriately
          WHEN t.col_type = 'jsonb' THEN
            CASE
              WHEN s.src_udt IN ('json','jsonb') THEN format('(s.%I)::jsonb', t.col_name)
              ELSE format('to_jsonb(s.%I)', t.col_name)
            END

          -- Normal typed cast
          ELSE
            format('s.%I::%s', t.col_name, t.col_type)
        END AS select_expr
      FROM tgt t
      LEFT JOIN src s USING (col_name)
    )
    SELECT string_agg(format('%I', col_name), ',' ORDER BY col_name),
           string_agg(select_expr, ',' ORDER BY col_name)
      INTO cols_target, cols_select
    FROM mapped;

    IF EXISTS (SELECT 1 FROM information_schema.tables
               WHERE table_schema='src_fdw' AND table_name=tbl) THEN
      EXECUTE format(
        'INSERT INTO public.%I (%s) SELECT %s FROM src_fdw.%I s;',
        tbl, cols_target, cols_select, tbl
      );
      RAISE INFO 'Inserted into %', tbl;
    END IF;
  END LOOP;

  -- SPECIAL CASE: fhir_observation_component with FK-safe join (exact match)
  IF EXISTS (SELECT 1 FROM information_schema.tables
             WHERE table_schema='public' AND table_name='fhir_observation_component')
     AND EXISTS (SELECT 1 FROM information_schema.tables
                 WHERE table_schema='src_fdw' AND table_name='fhir_observation_component') THEN

    -- Orphans count using exact join key
    SELECT count(*) INTO skipped_cnt
    FROM src_fdw.fhir_observation_component c
    LEFT JOIN public.fhir_observation o
      ON o.id = c.observation_id
    WHERE o.id IS NULL;

    -- Build aligned column lists; override observation_id to o.id (type-safe)
    WITH tgt AS (
      SELECT a.attname AS col_name,
             format_type(a.atttypid, a.atttypmod) AS col_type
      FROM pg_class c2
      JOIN pg_namespace n ON n.oid = c2.relnamespace
      JOIN pg_attribute a ON a.attrelid = c2.oid
      WHERE n.nspname='public'
        AND c2.relname='fhir_observation_component'
        AND a.attnum > 0
        AND NOT a.attisdropped
      ORDER BY a.attnum
    ),
    src AS (
      SELECT
        column_name AS col_name,
        udt_name    AS src_udt
      FROM information_schema.columns
      WHERE table_schema='src_fdw'
        AND table_name='fhir_observation_component'
    ),
    mapped AS (
      SELECT
        t.col_name,
        t.col_type,
        s.src_udt,
        CASE
          WHEN t.col_name = 'observation_id'
            THEN format('o.id::%s', t.col_type)  -- ensure FK matches parent id type
          WHEN s.col_name IS NULL
            THEN format('NULL::%s', t.col_type)
          WHEN t.col_type = 'jsonb' THEN
            CASE
              WHEN s.src_udt IN ('json','jsonb') THEN format('(c.%I)::jsonb', t.col_name)
              ELSE format('to_jsonb(c.%I)', t.col_name)
            END
          ELSE
            format('c.%I::%s', t.col_name, t.col_type)
        END AS select_expr
      FROM tgt t
      LEFT JOIN src s USING (col_name)
    )
    SELECT string_agg(format('%I', col_name), ',' ORDER BY col_name),
           string_agg(select_expr, ',' ORDER BY col_name)
      INTO cols_target, cols_select
    FROM mapped;

    EXECUTE format(
      'INSERT INTO public.%I (%s)
       SELECT %s
       FROM src_fdw.%I c
       JOIN public.fhir_observation o
         ON o.id = c.observation_id;',
      'fhir_observation_component', cols_target, cols_select, 'fhir_observation_component'
    );

    RAISE INFO 'Inserted into fhir_observation_component (orphans skipped: %)', skipped_cnt;
  END IF;

END
$$;

-- Target counts
SELECT 'public.fhir_condition' AS tbl, count(*) FROM public.fhir_condition
UNION ALL SELECT 'public.fhir_encounter', count(*) FROM public.fhir_encounter
UNION ALL SELECT 'public.fhir_medication_administration', count(*) FROM public.fhir_medication_administration
UNION ALL SELECT 'public.fhir_medication_request', count(*) FROM public.fhir_medication_request
UNION ALL SELECT 'public.fhir_observation', count(*) FROM public.fhir_observation
UNION ALL SELECT 'public.fhir_observation_component', count(*) FROM public.fhir_observation_component
UNION ALL SELECT 'public.fhir_patient', count(*) FROM public.fhir_patient
UNION ALL SELECT 'public.fhir_procedure', count(*) FROM public.fhir_procedure
ORDER BY 1;
SQL

say "✅ Merge complete"
