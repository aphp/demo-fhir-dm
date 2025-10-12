
    
    

select
    patient_adresse_id as unique_field,
    count(*) as n_records

from "transform_layer"."ehr"."patient_adresse"
where patient_adresse_id is not null
group by patient_adresse_id
having count(*) > 1


