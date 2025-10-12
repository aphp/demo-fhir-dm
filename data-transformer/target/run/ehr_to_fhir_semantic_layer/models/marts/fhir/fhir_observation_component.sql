
  
    

  create  table "transform_layer"."dbt_dev_fhir_semantic_layer"."fhir_observation_component__dbt_tmp"
  
  
    as
  
  (
    

with src as (
  select
      -- MUST MATCH the parent lifestyle Observation id recipe
      ('lifestyle-' || fhir_observation_id)        as observation_id,

      -- stable component id (any deterministic recipe is fine)
      md5(
        coalesce('lifestyle-' || fhir_observation_id,'') || '|' ||
        coalesce(loinc_code,'')                          || '|' ||
        coalesce(lifestyle_value,'')
      )                                               as id,

      loinc_code                                      as code,
      loinc_display                                   as code_text,

      lifestyle_value                                 as value_x,
      null::numeric                                   as value_quantity_value,
      null::text                                      as value_quantity_unit,

      null::text                                      as data_absent_reason,
      null::text                                      as interpretations,
      null::text                                      as reference_ranges,
      null::text                                      as reference_ranges_value,

      now()                                           as created_at,
      now()                                           as updated_at
  from "transform_layer"."dbt_dev_intermediate"."int_lifestyle_observations_split"
)
select * from src
  );
  