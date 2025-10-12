
    
    

select
    posologie_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."posologie"
where posologie_id is not null
group by posologie_id
having count(*) > 1


