<#
.SYNOPSIS
    Refresca las Materialized Lake Views del Lakehouse Medallion, espera el resultado y muestra las
    métricas de calidad del último refresh (dbo.sys_dq_metrics).

.DESCRIPTION
    En la demo el refresh se lanza desde el lineage (Lakehouse > Materialized lake views > Manage > Run).
    Este script es el plan B y la forma de ensayar: usa el job RefreshMaterializedLakeViews de la API de Fabric.
    Con -Reframe, después refresca el modelo Direct Lake (reframing) y muestra los productos y las ventas.

.EXAMPLE
    ./refresh-mlv.ps1
.EXAMPLE
    ./refresh-mlv.ps1 -Reframe
#>
[CmdletBinding()]
param(
    [string] $WorkspaceName = 'OneLake 2026 - Demos',
    [string] $LakehouseName = 'Medallion',
    [string] $ModelName     = 'Ventas Medallion',
    [switch] $Reframe,
    [int]    $TimeoutSec    = 900
)

$ErrorActionPreference = 'Stop'
$F  = 'https://api.fabric.microsoft.com'
$PB = 'https://analysis.windows.net/powerbi/api'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args[0..3] -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}
function Get-Fabric([string] $Path) {
    Invoke-Az rest --method get --url "$F/v1/$Path" --resource $F -o json | Out-String | ConvertFrom-Json
}

$ws = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
$lh = (Get-Fabric "workspaces/$($ws.id)/lakehouses").value | Where-Object { $_.displayName -eq $LakehouseName }
$lhFull = Get-Fabric "workspaces/$($ws.id)/lakehouses/$($lh.id)"

# 1. Job de refresh de las MLV
$tok = Invoke-Az account get-access-token --resource $F --query accessToken -o tsv
$h = @{ Authorization = "Bearer $tok" }
$start = Get-Date
Write-Host "Refrescando las materialized lake views de $LakehouseName..." -ForegroundColor Cyan
$resp = Invoke-WebRequest -UseBasicParsing -Method Post -Headers $h -ContentType 'application/json' -Body '{}' `
    -Uri "$F/v1/workspaces/$($ws.id)/lakehouses/$($lh.id)/jobs/instances?jobType=RefreshMaterializedLakeViews"
$jobUrl = $resp.Headers['Location']
do {
    Start-Sleep -Seconds 10
    $job = Invoke-RestMethod -Uri $jobUrl -Headers $h
    Write-Host ("  {0,4} s  {1}" -f [int]((Get-Date) - $start).TotalSeconds, $job.status)
    if (((Get-Date) - $start).TotalSeconds -gt $TimeoutSec) { throw "Timeout esperando el refresh" }
} while ($job.status -in 'NotStarted', 'InProgress')
if ($job.status -ne 'Completed') { throw "Refresh $($job.status): $($job.failureReason | ConvertTo-Json -Compress)" }
Write-Host "MLV refrescadas en $([int]((Get-Date) - $start).TotalSeconds) s" -ForegroundColor Green

# 2. Métricas de calidad del último refresh (vía SQL endpoint del Lakehouse)
$ep = $lhFull.properties.sqlEndpointProperties
Invoke-Az rest --method post --url "$F/v1/workspaces/$($ws.id)/sqlEndpoints/$($ep.id)/refreshMetadata" --resource $F `
    --headers 'Content-Type=application/json' --body '{}' | Out-Null
$q = @"
SET NOCOUNT ON;
WITH ult AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY Namespace, MLVName ORDER BY RefreshTimestamp DESC) AS rn
    FROM dbo.sys_dq_metrics)
SELECT Namespace, MLVName, RefreshPolicy, TotalRowsProcessed AS procesadas, TotalRowsDropped AS descartadas,
       ViolationsPerConstraint AS violaciones
FROM ult WHERE rn = 1 ORDER BY Namespace DESC, MLVName;
"@
sqlcmd -S $ep.connectionString -d $LakehouseName --authentication-method ActiveDirectoryDefault -W -Q $q |
    Where-Object { $_ -and $_ -notlike 'Statement ID*' }

# 3. Reframing del modelo Direct Lake (opcional)
if ($Reframe) {
    $sm = (Get-Fabric "workspaces/$($ws.id)/semanticModels").value | Where-Object { $_.displayName -eq $ModelName }
    $pbi = "https://api.powerbi.com/v1.0/myorg/groups/$($ws.id)/datasets/$($sm.id)"
    $pbiTok = Invoke-Az account get-access-token --resource $PB --query accessToken -o tsv
    $ph = @{ Authorization = "Bearer $pbiTok" }
    Invoke-RestMethod -Method Post -Uri "$pbi/refreshes" -Headers $ph -ContentType 'application/json' -Body '{"type":"full"}' | Out-Null
    do { Start-Sleep -Seconds 3; $r = (Invoke-RestMethod -Uri "$pbi/refreshes?`$top=1" -Headers $ph).value[0] } while ($r.status -eq 'Unknown')
    Write-Host "Reframing: $($r.status)" -ForegroundColor Green
    $dax = 'EVALUATE ROW("Productos", [Productos], "Ventas", [Ventas])'
    $body = @{ queries = @(@{ query = $dax }) } | ConvertTo-Json -Depth 5
    (Invoke-RestMethod -Method Post -Uri "$pbi/executeQueries" -Headers $ph -ContentType 'application/json' -Body $body).results[0].tables[0].rows |
        Format-Table -AutoSize
}
