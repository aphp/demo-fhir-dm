
    
    

select
    style_vie_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."style_vie"
where style_vie_id is not null
group by style_vie_id
having count(*) > 1


