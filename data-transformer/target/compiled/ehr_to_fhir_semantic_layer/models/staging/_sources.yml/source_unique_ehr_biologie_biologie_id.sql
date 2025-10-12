
    
    

select
    biologie_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."biologie"
where biologie_id is not null
group by biologie_id
having count(*) > 1


