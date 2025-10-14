<# 
  run_all_pipeline.ps1
  Windows PowerShell-native pipeline (no Git Bash required)

  Steps:
    1) Infra (Postgres → MinIO + HAPI + pgAdmin)
    2) RAW EHR load (11 tables / 172 rows)
    3) Transform layer via FDW + snapshot
    4) dbt (debug → deps → build)
    5) Merge into semantic layer
    6) Export FHIR NDJSON to MinIO (minio_ndjson/run_export.sh)
    7) Download from MinIO → POST to HAPI (minio_to_fhir/run_all.sh) + sanity gate
    8) Export from HAPI → OMOP (phir_to_omop/omop_export_from_hapi.py)
#>

[CmdletBinding()]
param(
  [switch]$Reset
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ----- Paths & constants ------------------------------------------------------
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $Root

$Net          = 'health_data_platform_network'
$PostgresSvc  = 'postgres'
$PostgresCtn  = 'health_data_platform_db_postgres'
$MinioSvc     = 'minio'
$HapiSvc      = 'hapi'
$PgAdminSvc   = 'pgadmin'

$EhrDb        = $env:EHR_DB        ; if (-not $EhrDb)        { $EhrDb        = 'ehr' }
$TransformDb  = $env:TRANSFORM_DB  ; if (-not $TransformDb)  { $TransformDb  = 'transform_layer' }
$SemanticDb   = $env:SEMANTIC_DB   ; if (-not $SemanticDb)   { $SemanticDb   = 'semantic_layer' }

$HapiHost     = 'hapi'
$HapiPort     = 8080

Write-Host "🏁 starting (repo: $Root)"

# ----- Helpers ----------------------------------------------------------------
function Invoke-Dc { param([string[]]$Args) docker compose @Args }
function Invoke-Docker { param([string[]]$Args) docker @Args }

function Wait-PostgresHealthy {
  Write-Host "⏳ waiting Postgres health…"
  while ($true) {
    $status = (docker inspect -f '{{.State.Health.Status}}' $using:PostgresCtn 2>$null)
    if ($status -eq 'healthy') { break }
    Start-Sleep -Seconds 2
  }
  Write-Host "✅ Postgres is healthy."
}

function Wait-HapiHttp {
  Write-Host "⏳ waiting HAPI HTTP on $using:HapiHost`:$using:HapiPort … (probing /fhir/metadata then /metadata)"
  for ($i=0; $i -lt 60; $i++) {
    $ok1 = Invoke-Docker @('run','--rm',"--network",$using:Net,'curlimages/curl:8.10.1','-sfI',"http://$using:HapiHost`:$using:HapiPort/fhir/metadata") 2>$null
    if ($LASTEXITCODE -eq 0) { Write-Host "✅ HAPI is responding." ; return $true }
    $ok2 = Invoke-Docker @('run','--rm',"--network",$using:Net,'curlimages/curl:8.10.1','-sfI',"http://$using:HapiHost`:$using:HapiPort/metadata") 2>$null
    if ($LASTEXITCODE -eq 0) { Write-Host "✅ HAPI is responding." ; return $true }
    Start-Sleep -Seconds 5
  }
  return $false
}

function Psql-X {
  param([string]$Db, [string]$Sql)
  Invoke-Docker @('exec','-i',$using:PostgresCtn,'psql','-v','ON_ERROR_STOP=1','-U','postgres','-d',$Db,'-c',$Sql)
}

function Set-EnvLine {
  param([string]$File,[string]$Key,[string]$Value)
  if (-not (Test-Path $File)) { New-Item -ItemType File -Path $File -Force | Out-Null }
  $lines = Get-Content -LiteralPath $File -ErrorAction SilentlyContinue
  $found = $false
  for ($i=0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match "^\s*$([regex]::Escape($Key))\s*=") {
      $lines[$i] = "$Key=$Value"
      $found = $true
      break
    }
  }
  if (-not $found) { $lines += "$Key=$Value" }
  Set-Content -LiteralPath $File -Value $lines -Encoding UTF8
}

function Hapi-Count {
  param([string]$ResourceType)
  $raw = Invoke-Docker @('run','--rm','--network',$using:Net,'curlimages/curl','-s',("http://$using:HapiHost`:$using:HapiPort/fhir/$ResourceType?_summary=count"),'-H','Accept: application/fhir+json')
  try {
    ($raw | ConvertFrom-Json).total
  } catch { 0 }
}

function Check-Hapi-CoreCounts {
  param([string[]]$Types)
  $missing = @()
  foreach ($rt in $Types) {
    $n = [int](Hapi-Count $rt)
    '{0,-28} {1}' -f "$rt:" , $n
    if ($n -eq 0) { $missing += $rt }
  }
  if ($missing.Count -gt 0) {
    Write-Host "❌ Missing (zero) resources: $($missing -join ' ')"
    return $false
  }
  return $true
}

function Post-BundleOnce {
  param([string]$ResourceType)
  $bundlesDir = Join-Path $using:Root 'minio_to_fhir\_bundles_json'
  $file = Get-ChildItem -LiteralPath $bundlesDir -Filter "${ResourceType}_bundle_*.json" | Sort-Object Name | Select-Object -First 1
  if (-not $file) { Write-Host "ℹ️ No $ResourceType bundle found in $bundlesDir" ; return }
  Write-Host "→ Targeted POST: $($file.Name)"
  Invoke-Docker @(
    'run','--rm','--network',$using:Net,
    '-v',("$($file.Directory.FullName):/bundles"),'-w','/bundles',
    'curlimages/curl','-sS','-X','POST',"http://$using:HapiHost`:$using:HapiPort/fhir",
    '-H','Content-Type: application/fhir+json','--data-binary',("@$($file.Name)")
  ) | Out-Null
}

# ----- Optional reset ---------------------------------------------------------
if ($Reset) {
  Write-Host "⚠️  RESET requested → top-level compose down -v"
  Invoke-Dc @('down','-v','--remove-orphans') | Out-Null
}

# ----- Start infra ------------------------------------------------------------
Write-Host "🟢 starting Postgres…"
Invoke-Dc @('up','-d',$PostgresSvc) | Out-Null
Wait-PostgresHealthy

# Ensure network exists (idempotent)
try { docker network inspect $Net | Out-Null } catch { docker network create $Net | Out-Null }

Write-Host "🟢 starting MinIO + HAPI + pgAdmin…"
Invoke-Dc @('up','-d',$MinioSvc,$HapiSvc,$PgAdminSvc) | Out-Null
if (-not (Wait-HapiHttp)) {
  Write-Error "HAPI did not respond. Check: docker logs health_data_platform_hapi"
  exit 1
}

# ----- RAW EHR load -----------------------------------------------------------
$ehrCompose = Join-Path $Root 'raw-layer\ehr-docker\docker-compose.yml'
if (Test-Path $ehrCompose) {
  Write-Host "📥 loading EHR RAW (11 tables, 172 rows)…"
  Push-Location (Split-Path $ehrCompose)
  Invoke-Dc @('build','ehr_loader')
  Invoke-Dc @('run','--rm','ehr_loader')
  Pop-Location
} else {
  Write-Error "raw-layer/ehr-docker/docker-compose.yml not found."
  exit 1
}

Write-Host "🔎 RAW sanity (row counts in $EhrDb.public)"
Psql-X $EhrDb "SELECT '    • actes:         '||count(*) FROM public.actes;"
Psql-X $EhrDb "SELECT '    • administration: '||count(*) FROM public.administration;"
Psql-X $EhrDb "SELECT '    • biologie:       '||count(*) FROM public.biologie;"
Psql-X $EhrDb "SELECT '    • diagnostics:    '||count(*) FROM public.diagnostics;"
Psql-X $EhrDb "SELECT '    • patient:        '||count(*) FROM public.patient;"

# ----- Transform via FDW + snapshot ------------------------------------------
$xfCompose = Join-Path $Root 'transform-layer\docker-compose.yml'
if (Test-Path $xfCompose) {
  Write-Host "🔄 feeding Transform layer via FDW + snapshot…"
  Push-Location (Split-Path $xfCompose)
  Invoke-Dc @('run','--rm','transform_sync')
  Pop-Location
} else {
  Write-Error "transform-layer/docker-compose.yml not found."
  exit 1
}

Write-Host "🔎 Transform-layer sanity (row counts in $TransformDb.ehr)"
Psql-X $TransformDb "SELECT '    • ehr.actes:         '||count(*) FROM ehr.actes;"
Psql-X $TransformDb "SELECT '    • ehr.administration: '||count(*) FROM ehr.administration;"
Psql-X $TransformDb "SELECT '    • ehr.patient:        '||count(*) FROM ehr.patient;"

# ----- dbt --------------------------------------------------------------------
$dbtCompose = Join-Path $Root 'data-transformer\docker-compose.yml'
if (Test-Path $dbtCompose) {
  Write-Host "🧱 running dbt (debug → deps → build)…"
  Push-Location (Split-Path $dbtCompose)
  Invoke-Dc @('run','--rm','dbt','debug')
  Invoke-Dc @('run','--rm','dbt','deps')
  Invoke-Dc @('run','--rm','dbt','build')
  Pop-Location
} else {
  Write-Error "data-transformer/docker-compose.yml not found."
  exit 1
}

# ----- Merge into semantic layer ---------------------------------------------
$mergeScript = Join-Path $Root 'data-transformer\merge_data_into_semantic_layer\run_merge.sh'
if (Test-Path $mergeScript) {
  Write-Host "🫧 merging data into semantic layer…"
  Push-Location (Split-Path (Split-Path $mergeScript))
  # Run inside a Linux container to avoid requiring Bash on host
  $bind = (Resolve-Path .).Path
  Invoke-Docker @(
    'run','--rm','--network',$Net,'-v',("$bind:/app"),'-w','/app',
    'python:3.11-bullseye','bash','-lc','merge_data_into_semantic_layer/run_merge.sh'
  )
  Pop-Location
} else {
  Write-Error "merge_data_into_semantic_layer/run_merge.sh not found."
  exit 1
}

# ----- Export NDJSON to MinIO -------------------------------------------------
$ndjsonDir = Join-Path $Root 'minio_ndjson'
$ndjsonScript = Join-Path $ndjsonDir 'run_export.sh'
if (Test-Path $ndjsonScript) {
  Write-Host "📦 exporting NDJSON to MinIO…"
  $envFile = Join-Path $ndjsonDir '.env'
  Set-EnvLine -File $envFile -Key 'MINIO_ENDPOINT' -Value 'http://data-platform-minio-s3:9000'
  Set-EnvLine -File $envFile -Key 'S3_ENDPOINT'    -Value 'http://data-platform-minio-s3:9000'
  # Defaults if absent
  if (-not (Select-String -Path $envFile -Pattern '^MINIO_BUCKET=' -Quiet)) { Add-Content $envFile 'MINIO_BUCKET=mimic-fhir-demo' }
  if (-not (Select-String -Path $envFile -Pattern '^MINIO_PREFIX=' -Quiet)) { Add-Content $envFile 'MINIO_PREFIX=mimic-on-fhir-2.1.0/fhir' }

  # Ensure bucket exists via mc
  Invoke-Docker @(
    'run','--rm','--network',$Net,'--entrypoint','/bin/sh','minio/mc','-lc',
    'mc alias set minio http://data-platform-minio-s3:9000 minioadmin minioadmin123 >/dev/null &&
     mc mb -p minio/mimic-fhir-demo >/dev/null 2>&1 || true &&
     mc ls minio/mimic-fhir-demo >/dev/null 2>&1 || true'
  )

  $bind = (Resolve-Path $ndjsonDir).Path
  Invoke-Docker @(
    'run','--rm','--network',$Net,'-v',("$bind:/app"),'-w','/app',
    'python:3.11-bullseye','bash','-lc','chmod +x ./run_export.sh && ./run_export.sh'
  )
} else {
  Write-Error "minio_ndjson/run_export.sh not found."
  exit 1
}

# MinIO sanity (list buckets)
Write-Host "🧺 MinIO buckets (after NDJSON export)"
Invoke-Docker @(
  'run','--rm','--network',$Net,'--entrypoint','/bin/sh','minio/mc','-lc',
  'mc alias set minio http://data-platform-minio-s3:9000 minioadmin minioadmin123 >/dev/null && mc ls minio'
) | Out-Null

# ----- MinIO → HAPI (download, build bundles, upload) ------------------------
function Reupload-MinioToHapi {
  Push-Location (Join-Path $Root 'minio_to_fhir')
  $envFile = '.env'
  Set-EnvLine -File $envFile -Key 'MINIO_ENDPOINT' -Value 'http://data-platform-minio-s3:9000'
  Set-EnvLine -File $envFile -Key 'HAPI_BASE_URL'  -Value 'http://hapi:8080/fhir/'
  # Clear old bundles
  Remove-Item -ErrorAction SilentlyContinue '_bundles_json\*.json'
  $bind = (Resolve-Path .).Path
  Invoke-Docker @(
    'run','--rm','--network',$Net,'-v',("$bind:/app"),'-w','/app',
    'python:3.11-bullseye','bash','-lc','pip install -r requirements.txt && bash run_all.sh'
  )
  Pop-Location
}

Write-Host "⛽ pushing NDJSON from MinIO to HAPI…"
Reupload-MinioToHapi

# Sanity gate (re-upload once if needed; targeted Condition fix as last resort)
Write-Host "🩺 HAPI core resource counts (must be > 0)"
$core = @('Patient','Encounter','Condition','Procedure','Observation','MedicationRequest','MedicationAdministration')
if (-not (Check-Hapi-CoreCounts -Types $core)) {
  Write-Host "🔁 Re-uploading NDJSON → HAPI once more (to fix missing types)…"
  Reupload-MinioToHapi
  Write-Host "🩺 Re-checking HAPI counts…"
  if (-not (Check-Hapi-CoreCounts -Types $core)) {
    # If only Condition is missing, try targeted POST
    $missing = foreach ($t in $core) { if ((Hapi-Count $t) -eq 0) { $t } }
    if ($missing.Count -eq 1 -and $missing[0] -eq 'Condition') {
      Write-Host "🎯 Only Condition missing → targeted re-POST of Condition bundle…"
      Post-BundleOnce -ResourceType 'Condition'
      Start-Sleep -Seconds 2
      $cond = [int](Hapi-Count 'Condition')
      '{0,-28} {1}' -f 'Condition:', $cond
      if ($cond -eq 0) {
        Write-Error "Aborting before OMOP export: Condition is still empty in HAPI. Check HAPI logs and bundle JSON."
        exit 1
      }
    } else {
      Write-Error ("Aborting before OMOP export: missing resource types: " + ($missing -join ' '))
      exit 1
    }
  }
}

# ----- HAPI → OMOP export to MinIO -------------------------------------------
$omopDir = Join-Path $Root 'phir_to_omop'
$omopScript = Join-Path $omopDir 'omop_export_from_hapi.py'
if (Test-Path $omopScript) {
  Write-Host "🔁 exporting from HAPI to OMOP (MinIO)…"
  Push-Location $omopDir
  $envFile = '.env'
  Set-EnvLine -File $envFile -Key 'HAPI_BASE_URL'       -Value 'http://hapi:8080/fhir'
  Set-EnvLine -File $envFile -Key 'MINIO_ENDPOINT'      -Value 'http://data-platform-minio-s3:9000'
  if (-not (Select-String -Path $envFile -Pattern '^MINIO_BUCKET=' -Quiet))     { Add-Content $envFile 'MINIO_BUCKET=omop-export' }
  if (-not (Select-String -Path $envFile -Pattern '^AWS_ACCESS_KEY_ID=' -Quiet))    { Add-Content $envFile 'AWS_ACCESS_KEY_ID=minioadmin' }
  if (-not (Select-String -Path $envFile -Pattern '^AWS_SECRET_ACCESS_KEY=' -Quiet)){ Add-Content $envFile 'AWS_SECRET_ACCESS_KEY=minioadmin123' }
  if (-not (Select-String -Path $envFile -Pattern '^AWS_DEFAULT_REGION=' -Quiet))    { Add-Content $envFile 'AWS_DEFAULT_REGION=us-east-1' }
  if (-not (Select-String -Path $envFile -Pattern '^S3_FORCE_PATH_STYLE=' -Quiet))   { Add-Content $envFile 'S3_FORCE_PATH_STYLE=true' }

  # Ensure OMOP bucket
  Invoke-Docker @(
    'run','--rm','--network',$Net,'--entrypoint','/bin/sh','minio/mc','-lc',
    'mc alias set minio http://data-platform-minio-s3:9000 minioadmin minioadmin123 >/dev/null &&
     mc mb -p minio/omop-export >/dev/null 2>&1 || true &&
     mc ls minio/omop-export >/dev/null 2>&1 || true'
  )

  $bind = (Resolve-Path .).Path
  Invoke-Docker @(
    'run','--rm','--network',$Net,'--env-file','./.env',
    '-v',("$bind:/app"),'-w','/app','python:3.11-slim',
    'bash','-lc','pip install -r requirements-omop.txt && python omop_export_from_hapi.py'
  )
  Pop-Location
} else {
  Write-Host "ℹ️  phir_to_omop not found or missing omop_export_from_hapi.py → skipping OMOP export."
}

# List OMOP export objects (if any)
Write-Host "📦 MinIO objects in omop-export (if present)"
Invoke-Docker @(
  'run','--rm','--network',$Net,'--entrypoint','/bin/sh','minio/mc','-lc',
  'mc alias set minio http://data-platform-minio-s3:9000 minioadmin minioadmin123 >/dev/null && (mc ls minio/omop-export || true)'
) | Out-Null

# ----- Final banner -----------------------------------------------------------
Write-Host ""
Write-Host "🎉 Done:"
Write-Host "  • EHR (raw) chargé (11 tables, 172 lignes)"
Write-Host "  • Transform layer alimenté via FDW + snapshot"
Write-Host "  • dbt build completed"
Write-Host "  • Semantic layer merged"
Write-Host "  • NDJSON exported to MinIO"
Write-Host "  • NDJSON pushed to HAPI (transaction bundles, ordered fallback enabled)"
Write-Host "  • OMOP export written to MinIO (bucket: omop-export)"
Write-Host ""
Write-Host "UIs:"
Write-Host "  • pgAdmin → http://localhost:9090  (admin@ehr.local / admin123)"
Write-Host "  • MinIO   → http://localhost:9001 (minioadmin / minioadmin123)"
Write-Host "  • HAPI    → internal: http://$HapiHost`:$HapiPort/fhir/metadata"
Write-Host '              (expose in docker-compose if you want host access, e.g. ports: "8080:8080")'
