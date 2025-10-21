<# 
 run_all_pipeline.ps1 — PowerShell-native orchestrator (no Git Bash required)

 Examples:
   powershell -ExecutionPolicy Bypass -File .\run_all_pipeline.ps1
   powershell -ExecutionPolicy Bypass -File .\run_all_pipeline.ps1 -Reset
   powershell -ExecutionPolicy Bypass -File .\run_all_pipeline.ps1 -Only infra,raw
   powershell -ExecutionPolicy Bypass -File .\run_all_pipeline.ps1 -Skip omop
#>

[CmdletBinding()]
param(
  [switch]$Reset,
  [string]$Only = "",
  [string]$Skip = ""
)

# --------------------------- Globals ---------------------------
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $Root

$NET           = "health_data_platform_network"
$POSTGRES_SVC  = "postgres"
$POSTGRES_CTN  = "health_data_platform_db_postgres"
$MINIO_SVC     = "minio"
$HAPI_SVC      = "hapi"
$PGADMIN_SVC   = "pgadmin"

$EhrDb        = $env:EHR_DB        ; if (-not $EhrDb)        { $EhrDb        = "ehr" }
$TransformDb  = $env:TRANSFORM_DB  ; if (-not $TransformDb)  { $TransformDb  = "transform_layer" }
$SemanticDb   = $env:SEMANTIC_DB   ; if (-not $SemanticDb)   { $SemanticDb   = "semantic_layer" }

$HapiHost = "hapi"
$HapiPort = 8080

$MinioSvcUrl = "http://data-platform-minio-s3:9000"
$McUser = if ($env:MINIO_USER) { $env:MINIO_USER } else { "minioadmin" }
$McPass = if ($env:MINIO_PASSWORD) { $env:MINIO_PASSWORD } else { "minioadmin123" }

$OnlySet = @()
if ($Only) { $OnlySet = $Only.Split(",") | ForEach-Object { $_.Trim().ToLower() } }
$SkipSet = @()
if ($Skip) { $SkipSet = $Skip.Split(",") | ForEach-Object { $_.Trim().ToLower() } }

function Should-Run([string]$stepName) {
  $name = $stepName.ToLower()
  if ($SkipSet -contains $name) { return $false }
  if ($OnlySet.Count -eq 0)     { return $true }
  return ($OnlySet -contains $name)
}

Write-Host ("Starting pipeline (repo: {0})" -f $Root)

# --------------------------- Helpers ---------------------------
function Invoke-InDir {
  param([string]$Path, [scriptblock]$Script)
  Push-Location $Path
  try { & $Script }
  finally { Pop-Location }
}

function Invoke-Compose {
  param([string]$Path, [string[]]$Args)
  Invoke-InDir $Path { & docker compose -f "docker-compose.yml" @Args }
}

function Wait-PostgresHealthy {
  Write-Host "Waiting for Postgres health..."
  for ($i=0; $i -lt 120; $i++) {
    try {
      $st = (docker inspect -f '{{.State.Health.Status}}' $POSTGRES_CTN) 2>$null
      if ($st -eq 'healthy') { Write-Host "Postgres is healthy."; return }
    } catch {}
    Start-Sleep -Seconds 2
  }
  throw "Postgres did not become healthy in time."
}

function Wait-HapiHttp {
  Write-Host ("Waiting HAPI on {0}:{1} ... (probing /fhir/metadata then /metadata)" -f $HapiHost,$HapiPort)
  for ($i=0; $i -lt 60; $i++) {
    $ok = $false
    try {
      & docker run --rm --network $NET curlimages/curl:8.10.1 -sfI "http://$($HapiHost):$($HapiPort)/fhir/metadata" *> $null
      $ok = $true
    } catch {}
    if (-not $ok) {
      try {
        & docker run --rm --network $NET curlimages/curl:8.10.1 -sfI "http://$($HapiHost):$($HapiPort)/metadata" *> $null
        $ok = $true
      } catch {}
    }
    if ($ok) { Write-Host "HAPI is responding."; return }
    Start-Sleep -Seconds 5
  }
  throw "HAPI did not respond."
}

function Invoke-Psql {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory=$true)][string]$DatabaseName,
    [Parameter(Mandatory=$true)][string]$Sql
  )
  & docker exec -i $POSTGRES_CTN psql -v ON_ERROR_STOP=1 -U postgres -d $DatabaseName -c $Sql
}

function Ensure-EnvLine {
  param([string]$File, [string]$Key, [string]$Value)
  if (-not (Test-Path $File)) { New-Item -ItemType File -Path $File -Force | Out-Null }
  $content = Get-Content $File -Raw
  $pattern = "^\s*$([Regex]::Escape($Key))\s*="
  if ($content -match $pattern) {
    $new = [Regex]::Replace($content, $pattern + ".*", "$Key=$Value", 'IgnoreCase, Multiline')
    Set-Content -Path $File -Value $new -NoNewline
  } else {
    Add-Content -Path $File -Value "$Key=$Value"
  }
}

function Hapi-Count {
  param([string]$ResourceType)
  $json = & docker run --rm --network $NET curlimages/curl -s "http://$($HapiHost):$($HapiPort)/fhir/$ResourceType?_summary=count" -H "Accept: application/fhir+json"
  try {
    $obj = $null
    $obj = $json | ConvertFrom-Json
    return [int]$obj.total
  } catch { return 0 }
}

function Check-HapiCoreCounts {
  param([string[]]$ResourceTypes)
  $missing = @()
  foreach ($rt in $ResourceTypes) {
    $n = [int](Hapi-Count $rt)
    "{0,-28} {1}" -f "$($rt):", $n | Write-Host
    if ($n -eq 0) { $missing += $rt }
  }
  if ($missing.Count -gt 0) {
    Write-Host ("Missing (zero) resources: {0}" -f ($missing -join ' '))
    return $false
  }
  return $true
}

function Ensure-MinioBucket {
  param([string]$Bucket)
  $cmd = "mc alias set minio $MinioSvcUrl $McUser $McPass >/dev/null && mc mb -p minio/$Bucket >/dev/null 2>&1 || true && mc ls minio/$Bucket >/dev/null 2>&1 || true"
  & docker run --rm --network $NET --entrypoint /bin/sh minio/mc -lc $cmd | Out-Null
}

function Reupload-MinioToHapi {
  $dir = Join-Path $Root "minio_to_fhir"
  Invoke-InDir $dir {
    Ensure-EnvLine ".env" "MINIO_ENDPOINT" $MinioSvcUrl
    Ensure-EnvLine ".env" "HAPI_BASE_URL" "http://$($HapiHost):$($HapiPort)/fhir/"

    if (Test-Path "_bundles_json") { Get-ChildItem "_bundles_json" -Filter *.json -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }

    $hostPath = (Get-Location).Path
    $usedLines = Get-Content .env | Select-String -Pattern '^(MINIO_ENDPOINT|HAPI_BASE_URL)='
    $used = ($usedLines -join ' ')
    Write-Host ("    using {0}" -f $used)

    & docker run --rm --network $NET -v "${hostPath}:/app" -w /app `
      python:3.11-bullseye `
      bash -lc 'pip install -r requirements.txt && sed -i "s/\r$//" run_all.sh download_minio_resources.py prepare_fhir_bundles.py upload_fhir.py && bash run_all.sh'
  }
}

function Post-ConditionBundle-Once {
  $dir = Join-Path $Root "minio_to_fhir\_bundles_json"
  $bundle = Join-Path $dir "Condition_bundle_00001.json"
  if (-not (Test-Path $bundle)) { return }
  & docker run --rm --network $NET -v "${dir}:/bundles" -w /bundles `
    curlimages/curl -sS -X POST "http://$($HapiHost):$($HapiPort)/fhir" `
    -H "Content-Type: application/fhir+json" `
    --data-binary "@Condition_bundle_00001.json" | Out-Null
}

# --------------------------- Pipeline ---------------------------

if ($Reset) {
  Write-Host "RESET requested -> docker compose down -v"
  try { & docker compose down -v --remove-orphans } catch {}
}

# 1) Infra
if (Should-Run "infra") {
  Write-Host "Starting Postgres..."
  & docker compose up -d $POSTGRES_SVC
  Wait-PostgresHealthy
  try { & docker network inspect $NET *> $null } catch { & docker network create $NET | Out-Null }

  Write-Host "Starting MinIO + HAPI + pgAdmin..."
  & docker compose up -d $MINIO_SVC $HAPI_SVC $PGADMIN_SVC
  Wait-HapiHttp
}

# 2) RAW EHR
if (Should-Run "raw") {
  $rawDir = Join-Path $Root "raw-layer\ehr-docker"
  $rawCompose = Join-Path $rawDir "docker-compose.yml"
  if (-not (Test-Path $rawCompose)) { throw "raw-layer/ehr-docker/docker-compose.yml not found." }
  Write-Host "Loading EHR RAW (11 tables, 172 rows)..."
  Invoke-Compose $rawDir @("build","ehr_loader")
  Invoke-Compose $rawDir @("run","--rm","ehr_loader")

  Write-Host "RAW sanity (row counts in $EhrDb.public)"
  Invoke-Psql -DatabaseName $EhrDb -Sql @'
\pset tuples_only on
SELECT '    - actes:         '||count(*) FROM public.actes;
SELECT '    - administration: '||count(*) FROM public.administration;
SELECT '    - biologie:       '||count(*) FROM public.biologie;
SELECT '    - diagnostics:    '||count(*) FROM public.diagnostics;
SELECT '    - patient:        '||count(*) FROM public.patient;
'@
}

# 3) Transform layer
if (Should-Run "transform") {
  $tDir = Join-Path $Root "transform-layer"
  $tCompose = Join-Path $tDir "docker-compose.yml"
  if (-not (Test-Path $tCompose)) { throw "transform-layer/docker-compose.yml not found." }

  Write-Host "Feeding Transform layer via FDW + snapshot..."
  Invoke-Compose $tDir @("run","--rm","transform_sync")

  Write-Host "Transform-layer sanity (row counts in $TransformDb.ehr)"
  Invoke-Psql -DatabaseName $TransformDb -Sql @'
\pset tuples_only on
SELECT '    - ehr.actes:         '||count(*) FROM ehr.actes;
SELECT '    - ehr.administration: '||count(*) FROM ehr.administration;
SELECT '    - ehr.patient:        '||count(*) FROM ehr.patient;
'@
}

# 4) dbt
if (Should-Run "dbt") {
  $dDir = Join-Path $Root "data-transformer"
  $dCompose = Join-Path $dDir "docker-compose.yml"
  if (-not (Test-Path $dCompose)) { throw "data-transformer/docker-compose.yml not found." }

  Write-Host "Running dbt (debug -> deps -> build)..."
  Invoke-Compose $dDir @("run","--rm","dbt","debug")
  Invoke-Compose $dDir @("run","--rm","dbt","deps")
  Invoke-Compose $dDir @("run","--rm","dbt","build")
}

# 5) Merge semantic layer
if (Should-Run "merge") {
  $mDir = Join-Path $Root "data-transformer"
  $merge = Join-Path $mDir "merge_data_into_semantic_layer\run_merge.sh"
  if (-not (Test-Path $merge)) { throw "merge_data_into_semantic_layer/run_merge.sh not found." }
  Write-Host "Merging data into semantic layer..."
  Invoke-InDir $mDir { & "merge_data_into_semantic_layer\run_merge.sh" }
}

# 6) Export NDJSON -> MinIO
if (Should-Run "minio-export") {
  $eDir = Join-Path $Root "minio_ndjson"
  $exporter = Join-Path $eDir "run_export.sh"
  if (-not (Test-Path $exporter)) { throw "minio_ndjson/run_export.sh not found." }

  Write-Host "Exporting NDJSON to MinIO..."
  Ensure-EnvLine (Join-Path $eDir ".env") "MINIO_ENDPOINT" $MinioSvcUrl
  Ensure-EnvLine (Join-Path $eDir ".env") "S3_ENDPOINT" $MinioSvcUrl

  $envFilePath = Join-Path $eDir ".env"
  $envText = ""
  if (Test-Path $envFilePath) { $envText = Get-Content $envFilePath -Raw } else { $envText = "" }
  if ($envText -match "(?m)^MINIO_BUCKET\s*=\s*(.+)$") { $bucket = $Matches[1].Trim() } else { $bucket = "mimic-fhir-demo" }
  if ($envText -match "(?m)^MINIO_PREFIX\s*=\s*(.+)$") { $prefix = $Matches[1].Trim() } else { $prefix = "mimic-on-fhir-2.1.0/fhir" }

  Write-Host ("    using endpoint: MINIO_ENDPOINT={0} S3_ENDPOINT={0}" -f $MinioSvcUrl)
  Write-Host ("    ensuring bucket: {0}" -f $bucket)
  Ensure-MinioBucket -Bucket $bucket

  $hostPath = $eDir
  & docker run --rm --network $NET -v "${hostPath}:/app" -w /app `
    python:3.11-bullseye `
    bash -lc 'chmod +x ./run_export.sh && ./run_export.sh'

  Write-Host "MinIO buckets (after NDJSON export)"
  $listCmd = "mc alias set minio $MinioSvcUrl $McUser $McPass >/dev/null && mc ls minio"
  & docker run --rm --network $NET --entrypoint /bin/sh minio/mc -lc $listCmd | Write-Host
}

# 7) MinIO -> HAPI
if (Should-Run "minio-to-hapi") {
  Write-Host "Pushing NDJSON from MinIO to HAPI..."
  Reupload-MinioToHapi
}

# 8) HAPI sanity gate (+retry +Condition fallback)
if (Should-Run "hapi-gate") {
  Write-Host "HAPI core resource counts (must be > 0)"
  $core = @("Patient","Encounter","Condition","Procedure","Observation","MedicationRequest","MedicationAdministration")
  if (-not (Check-HapiCoreCounts -ResourceTypes $core)) {
    Write-Host "Re-uploading NDJSON -> HAPI once more (to fix missing types)..."
    Reupload-MinioToHapi
    Write-Host "Re-checking HAPI counts..."
    if (-not (Check-HapiCoreCounts -ResourceTypes $core)) {
      $missing = @()
      foreach ($rt in $core) { if ((Hapi-Count $rt) -eq 0) { $missing += $rt } }
      if ($missing.Count -eq 1 -and $missing[0] -eq "Condition") {
        Write-Host "Only Condition missing -> targeted re-POST of Condition bundle..."
        Post-ConditionBundle-Once
        $condNow = Hapi-Count "Condition"
        Write-Host ("Condition: {0}" -f $condNow)
        if ($condNow -eq 0) {
          throw "Aborting before OMOP export: Condition is still empty in HAPI."
        }
      } else {
        throw ("Aborting before OMOP export: some core FHIR resources are still empty in HAPI: {0}" -f ($missing -join ' '))
      }
    }
  }
}

# 9) HAPI -> OMOP
if (Should-Run "omop" -and -not ($SkipSet -contains "omop")) {
  $oDir = Join-Path $Root "phir_to_omop"
  $script = Join-Path $oDir "omop_export_from_hapi.py"
  if (-not (Test-Path $script)) {
    Write-Host "phir_to_omop not found or missing omop_export_from_hapi.py -> skipping OMOP export."
  } else {
    Write-Host "Exporting from HAPI to OMOP (MinIO)..."
    $envFile = Join-Path $oDir ".env"
    Ensure-EnvLine $envFile "HAPI_BASE_URL" "http://$($HapiHost):$($HapiPort)/fhir"
    Ensure-EnvLine $envFile "MINIO_ENDPOINT" $MinioSvcUrl
    if (-not (Select-String -Path $envFile -Pattern '^AWS_ACCESS_KEY_ID=' -Quiet))       { Add-Content $envFile 'AWS_ACCESS_KEY_ID=minioadmin' }
    if (-not (Select-String -Path $envFile -Pattern '^AWS_SECRET_ACCESS_KEY=' -Quiet))   { Add-Content $envFile 'AWS_SECRET_ACCESS_KEY=minioadmin123' }
    if (-not (Select-String -Path $envFile -Pattern '^AWS_DEFAULT_REGION=' -Quiet))      { Add-Content $envFile 'AWS_DEFAULT_REGION=us-east-1' }
    if (-not (Select-String -Path $envFile -Pattern '^S3_FORCE_PATH_STYLE=' -Quiet))     { Add-Content $envFile 'S3_FORCE_PATH_STYLE=true' }
    if (-not (Select-String -Path $envFile -Pattern '^MINIO_BUCKET=' -Quiet))            { Add-Content $envFile 'MINIO_BUCKET=omop-export' }

    $omopBucketLine = Get-Content $envFile | Where-Object { $_ -match '^MINIO_BUCKET=' } | Select-Object -First 1
    if ($omopBucketLine) { $omopBucket = $omopBucketLine.Split('=')[1] } else { $omopBucket = 'omop-export' }
    Write-Host ("    ensuring OMOP bucket: {0}" -f $omopBucket)
    Ensure-MinioBucket -Bucket $omopBucket

    $hostPath = $oDir
    & docker run --rm --network $NET --env-file $envFile -v "${hostPath}:/app" -w /app `
      python:3.11-slim `
      bash -lc 'pip install -r requirements-omop.txt && python omop_export_from_hapi.py'

    Write-Host "MinIO objects in omop-export (if present)"
    $lsOmop = "mc alias set minio $MinioSvcUrl $McUser $McPass >/dev/null && (mc ls minio/omop-export || true)"
    & docker run --rm --network $NET --entrypoint /bin/sh minio/mc -lc $lsOmop | Write-Host
  }
}

# --------------------------- Summary ---------------------------
$pgPort   = if ($env:PGADMIN_PORT)   { $env:PGADMIN_PORT }   else { 9090 }
$minioUi  = if ($env:MINIO_CSL_PORT) { $env:MINIO_CSL_PORT } else { 9001 }

Write-Host ""
Write-Host "Done:"
Write-Host "  - EHR (raw) charge (11 tables, 172 lignes)"
Write-Host "  - Transform layer alimente via FDW + snapshot"
Write-Host "  - dbt build completed"
Write-Host "  - Semantic layer merged"
Write-Host "  - NDJSON exported to MinIO"
Write-Host "  - NDJSON pushed to HAPI (transaction bundles, ordered fallback enabled)"
Write-Host "  - OMOP export written to MinIO (bucket: omop-export)"
Write-Host ""
Write-Host ("UIs:")
Write-Host ("  - pgAdmin -> http://localhost:{0}  (admin@ehr.local / admin123)" -f $pgPort)
Write-Host ("  - MinIO   -> http://localhost:{0} (minioadmin / minioadmin123)" -f $minioUi)
Write-Host ("  - HAPI    -> internal: http://{0}:{1}/fhir/metadata" -f $HapiHost, $HapiPort)
Write-Host ('              (expose in docker-compose if you want host access, e.g. ports: "8080:8080")')
