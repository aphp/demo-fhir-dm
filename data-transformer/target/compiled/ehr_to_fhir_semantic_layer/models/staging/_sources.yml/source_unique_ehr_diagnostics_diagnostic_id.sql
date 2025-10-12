
    
    

select
    diagnostic_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."diagnostics"
where diagnostic_id is not null
group by diagnostic_id
having count(*) > 1


