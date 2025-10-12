
    
    

select
    administration_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."administration"
where administration_id is not null
group by administration_id
having count(*) > 1


