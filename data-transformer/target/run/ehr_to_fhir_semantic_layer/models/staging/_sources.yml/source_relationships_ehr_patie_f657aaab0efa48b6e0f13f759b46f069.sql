select
      count(*) as failures,
      count(*) != 0 as should_warn,
      count(*) != 0 as should_error
    from (
      
        select *
        from "transform_layer"."dbt_dev_dbt_test_results"."source_relationships_ehr_patie_f657aaab0efa48b6e0f13f759b46f069"
    
      
    ) dbt_internal_test