-- Copies from src_fdw.* into semantic_layer.public.*, matching columns by name.
-- If a target column doesn't exist in source, inserts NULL::target_type.

DO $$
DECLARE
  src_schema   text := 'src_fdw';
  dest_schema  text := 'public';
  t            text;
  rec          record;
  cols         text;
  select_list  text;
  tables text[] := ARRAY[
    'fhir_patient',
    'fhir_condition',
    'fhir_encounter',
    'fhir_procedure',
    'fhir_observation',
    'fhir_medication_administration',
    'fhir_medication_request',
    'fhir_observation_component'
  ];
BEGIN
  FOREACH t IN ARRAY tables LOOP
    -- empty target (full refresh)
    EXECUTE format('TRUNCATE %I.%I', dest_schema, t);

    cols := '';
    select_list := '';

    FOR rec IN
      SELECT d.column_name,
             -- fully qualified type (domain/udt safe)
             CASE WHEN d.domain_schema IS NOT NULL THEN
                    format('%I.%I', d.domain_schema, d.domain_name)
                  WHEN d.udt_schema IS NOT NULL THEN
                    format('%I.%I', d.udt_schema, d.udt_name)
                  ELSE d.data_type
             END AS qtype,
             (s.column_name IS NOT NULL) AS has_src
      FROM information_schema.columns d
      LEFT JOIN information_schema.columns s
        ON s.table_schema = src_schema
       AND s.table_name   = t
       AND s.column_name  = d.column_name
      WHERE d.table_schema = dest_schema
        AND d.table_name   = t
      ORDER BY d.ordinal_position
    LOOP
      cols := cols || format('%I,', rec.column_name);
      IF rec.has_src THEN
        select_list := select_list || format('%I,', rec.column_name);
      ELSE
        select_list := select_list || format('NULL::%s,', rec.qtype);
      END IF;
    END LOOP;

    cols := trim(trailing ',' FROM cols);
    select_list := trim(trailing ',' FROM select_list);

    EXECUTE format(
      'INSERT INTO %I.%I (%s) SELECT %s FROM %I.%I',
      dest_schema, t, cols, select_list, src_schema, t
    );

    RAISE INFO 'Synced table %', t;
  END LOOP;
END$$;
