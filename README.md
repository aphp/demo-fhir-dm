parfait — en dev on peut écraser sans souci. Voici **comment tester que tout le pipeline marche** (end-to-end) et quoi vérifier à chaque étape.

---

# 1) Démarrer l’infra (si pas déjà up)

```bash
cd ~/guid_imp
docker compose --profile full up -d postgres hapi minio pgadmin
# attendre que Postgres = healthy et HAPI démarre (healthcheck peut rester "unhealthy" un moment)
```

> Astuce: si vous voulez repartir de zéro un jour :
> `RESET=true ./run_all_pipeline.sh` (ça droppe le volume Postgres).
> Sinon, ne mettez pas RESET.

---

# 2) Lancer le pipeline complet

Depuis la racine du repo :

```bash
chmod +x run_all_pipeline.sh
./run_all_pipeline.sh
```

Ce script fait, dans l’ordre :

1. **(Optionnel)** reset Postgres si `RESET=true`
2. **MinIO → NDJSON (minio_ndjson)** : exporte les NDJSON vers MinIO (peut écraser les mêmes clés)
3. **NDJSON → FHIR (minio_to_fhir)** : télécharge, fabrique les bundles, **upsert** sur HAPI
4. **HAPI → OMOP (phir_to_omop)** : lit HAPI, génère un **DuckDB** et l’**upload** dans MinIO

Comme on est en dev, **les objets MinIO sont réécrits**, HAPI crée juste une **nouvelle version** des mêmes ressources (pas de doublons).

---

# 3) Vérifications rapides (doivent passer)

### A. HAPI – Comptages

```bash
# Patients
docker run --rm --network health_data_platform_network curlimages/curl   -sS "http://172.26.0.4:8080/fhir/Patient?_summary=count"   -H "Accept: application/fhir+json" | jq .

# Vous pouvez vérifier d’autres ressources
for R in Encounter Condition Procedure Observation MedicationRequest; do
  echo "== $R =="
  docker run --rm --network health_data_platform_network curlimages/curl     -sS "http://172.26.0.4:8080/fhir/$R?_summary=count"     -H "Accept: application/fhir+json" | jq .
done
```

Vous aviez précédemment : Patient=10, Encounter≈10, Condition≈18, Procedure≈12, Observation≈88, MedicationRequest≈18 (± selon vos données).

### B. MinIO – OMOP DuckDB bien uploadé

```bash
NET=health_data_platform_network
MINIO=http://data-platform-minio-s3:9000
ACCESS=minioadmin
SECRET=minioadmin123
BUCKET=omop-export

docker run --rm --network "$NET"   --entrypoint /bin/sh minio/mc -lc "
    mc alias set minio '$MINIO' '$ACCESS' '$SECRET' >/dev/null &&
    mc ls minio/'$BUCKET'
  "
```

Vous devez voir un objet du style `omop.duckdb` (ou votre clé définie dans `.env` de `phir_to_omop`).

*(Optionnel)* Télécharger et interroger vite fait :

```bash
docker run --rm --network "$NET" -v "$PWD":/work -w /work minio/mc   cp "minio/$BUCKET/omop.duckdb" .

docker run --rm -v "$PWD":/work -w /work python:3.11-slim bash -lc "
  pip install duckdb==1.0.0 >/dev/null &&
  python - <<'PY'
import duckdb
con = duckdb.connect('omop.duckdb', read_only=True)
for t in ('person','visit_occurrence','condition_occurrence','procedure_occurrence','observation','drug_exposure'):
    try:
        c = con.execute(f'SELECT COUNT(*) FROM {t}').fetchone()[0]
        print(f'{t}:', c)
    except Exception as e:
        print(f'{t}: missing ({e})')
PY
"
```

Vous devez retrouver les mêmes ordres de grandeur (person=10, etc.).

---

# 4) Ce qui est « normal » si vous relancez

* **MinIO NDJSON / OMOP** : les objets sont **réécrits** si la clé est identique.
* **HAPI** : les `PUT` créent une **nouvelle version** des mêmes ressources (historisation), **pas de doublons**.
* **dbt** (si vous l’activez dans le script) : les seeds/tables sont **reconstruits**.

---

# 5) Points d’attention (si jamais ça coince)

* **HAPI_BASE_URL** doit avoir un **slash final** et pointer direct sur le conteneur (votre choix validé) :

  ```
  HAPI_BASE_URL=http://172.26.0.4:8080/fhir/
  HAPI_TLS_VERIFY=false
  ```
* **MinIO creds** dans `phir_to_omop/.env` :

  ```
  MINIO_ENDPOINT=http://data-platform-minio-s3:9000
  MINIO_ACCESS_KEY=minioadmin
  MINIO_SECRET_KEY=minioadmin123
  OMOP_EXPORT_BUCKET=omop-export
  ```
* Si `curl`/`jq` manquent sur l’hôte, utilisez les **containers** comme ci-dessus (on l’a fait dans les exemples).

---

Si tout ça vous convient, je fige le `run_all_pipeline.sh` et le **README.md** (FR) comme proposé. Vous n’aurez plus qu’à `git add/commit/push` et n’importe qui pourra cloner et exécuter `./run_all_pipeline.sh` pour rejouer l’ensemble en dev.
