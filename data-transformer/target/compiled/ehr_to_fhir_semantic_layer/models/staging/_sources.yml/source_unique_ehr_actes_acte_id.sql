
    
    

select
    acte_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."actes"
where acte_id is not null
group by acte_id
having count(*) > 1


