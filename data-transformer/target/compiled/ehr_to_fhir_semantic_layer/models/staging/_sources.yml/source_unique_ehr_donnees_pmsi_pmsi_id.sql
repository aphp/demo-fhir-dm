
    
    

select
    pmsi_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."donnees_pmsi"
where pmsi_id is not null
group by pmsi_id
having count(*) > 1


