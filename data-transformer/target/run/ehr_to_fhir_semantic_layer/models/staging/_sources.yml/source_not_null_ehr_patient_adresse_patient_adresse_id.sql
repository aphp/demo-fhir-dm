select
      count(*) as failures,
      count(*) != 0 as should_warn,
      count(*) != 0 as should_error
    from (
      
        select *
        from "transform_layer"."dbt_dev_dbt_test_results"."source_not_null_ehr_patient_adresse_patient_adresse_id"
    
      
    ) dbt_internal_test