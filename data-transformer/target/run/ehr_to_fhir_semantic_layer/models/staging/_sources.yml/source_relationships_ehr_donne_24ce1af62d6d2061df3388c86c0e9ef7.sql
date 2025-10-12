select
      count(*) as failures,
      count(*) != 0 as should_warn,
      count(*) != 0 as should_error
    from (
      
        select *
        from "transform_layer"."dbt_dev_dbt_test_results"."source_relationships_ehr_donne_24ce1af62d6d2061df3388c86c0e9ef7"
    
      
    ) dbt_internal_test