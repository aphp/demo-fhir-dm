
    
    

select
    soin_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."dossier_soins"
where soin_id is not null
group by soin_id
having count(*) > 1


