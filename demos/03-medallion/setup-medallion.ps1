<#
.SYNOPSIS
    Demo 3: Lakehouse Medallion con bronze por shortcut, silver y gold como Materialized Lake Views (idempotente).

.DESCRIPTION
    Crea en el workspace de las demos:
      - Lakehouse "Medallion" con schemas.
      - Schema bronze = UN shortcut al schema SalesLT del mirror AdventureWorksLT_AzureSQL
        (las 12 tablas aparecen en bronze sin copiar datos).
      - Notebook "Medallion_MLV" (Spark SQL) con las MLV de silver y gold
        (notebooks/Medallion_MLV.py), con el Lakehouse como default.
    Con -Run ejecuta el notebook y espera el resultado (crea o reemplaza las MLV).
#>
[CmdletBinding()]
param(
    [string] $WorkspaceName = 'OneLake 2026 - Demos',
    [string] $MirrorName    = 'AdventureWorksLT_AzureSQL',
    [string] $LakehouseName = 'Medallion',
    [string] $NotebookName  = 'Medallion_MLV',
    [switch] $Run,
    [int]    $TimeoutSec    = 1200
)

$ErrorActionPreference = 'Stop'
$F = 'https://api.fabric.microsoft.com'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args[0..3] -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}
function Get-Fabric([string] $Path) {
    Invoke-Az rest --method get --url "$F/v1/$Path" --resource $F -o json | Out-String | ConvertFrom-Json
}
function Send-Fabric([string] $Method, [string] $Path, $Body) {
    $tmp = New-TemporaryFile
    try {
        [IO.File]::WriteAllText($tmp, ($Body | ConvertTo-Json -Depth 20))
        $out = Invoke-Az rest --method $Method --url "$F/v1/$Path" --resource $F `
            --headers 'Content-Type=application/json' --body "@$tmp" -o json | Out-String
        if ($out.Trim()) { return $out | ConvertFrom-Json }
    } finally { Remove-Item $tmp }
}
function Wait-Item([string] $WsId, [string] $Type, [string] $Name) {
    for ($i = 0; $i -lt 30; $i++) {
        $it = (Get-Fabric "workspaces/$WsId/items?type=$Type").value | Where-Object { $_.displayName -eq $Name }
        if ($it) { return $it }
        Start-Sleep -Seconds 5
    }
    throw "No apareció el $Type $Name"
}

$ws = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
$md = (Get-Fabric "workspaces/$($ws.id)/mirroredDatabases").value | Where-Object { $_.displayName -eq $MirrorName }
if (-not $md) { throw "No existe el mirror $MirrorName" }

# 1. Lakehouse con schemas (las MLV lo requieren)
$lh = (Get-Fabric "workspaces/$($ws.id)/lakehouses").value | Where-Object { $_.displayName -eq $LakehouseName }
if (-not $lh) {
    Send-Fabric post "workspaces/$($ws.id)/lakehouses" @{ displayName = $LakehouseName
        description = 'Demo 3: bronze por shortcut al mirror; silver y gold como Materialized Lake Views.'
        creationPayload = @{ enableSchemas = $true } } | Out-Null
    $lh = Wait-Item $ws.id 'Lakehouse' $LakehouseName
    Write-Host "Lakehouse creado: $($lh.id)"
}

# 2. Bronze: shortcut de schema (Tables/bronze -> Tables/SalesLT del mirror)
$sc = (Get-Fabric "workspaces/$($ws.id)/items/$($lh.id)/shortcuts").value |
    Where-Object { $_.path.TrimStart('/') -eq 'Tables' -and $_.name -eq 'bronze' }
if (-not $sc) {
    Send-Fabric post "workspaces/$($ws.id)/items/$($lh.id)/shortcuts?shortcutConflictPolicy=Abort" @{
        path = 'Tables'; name = 'bronze'
        target = @{ oneLake = @{ workspaceId = $ws.id; itemId = $md.id; path = 'Tables/SalesLT' } }
    } | Out-Null
    Write-Host "Shortcut Tables/bronze -> $MirrorName/Tables/SalesLT"
}

# 3. Notebook con las MLV
$nbFile = Join-Path $PSScriptRoot 'notebooks/Medallion_MLV.py'
$nbText = [IO.File]::ReadAllText($nbFile, [Text.Encoding]::UTF8).
    Replace('{{WORKSPACE_ID}}', $ws.id).Replace('{{LAKEHOUSE_ID}}', $lh.id).Replace('{{LAKEHOUSE_NAME}}', $LakehouseName)
$def = @{ format = 'fabricGitSource'; parts = @(@{ path = 'notebook-content.py'; payloadType = 'InlineBase64'
          payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($nbText)) }) }
$nb = (Get-Fabric "workspaces/$($ws.id)/notebooks").value | Where-Object { $_.displayName -eq $NotebookName }
if ($nb) {
    Send-Fabric post "workspaces/$($ws.id)/notebooks/$($nb.id)/updateDefinition" @{ definition = $def } | Out-Null
    Write-Host "Notebook actualizado"
} else {
    Send-Fabric post "workspaces/$($ws.id)/notebooks" @{ displayName = $NotebookName; definition = $def } | Out-Null
    $nb = Wait-Item $ws.id 'Notebook' $NotebookName
    Write-Host "Notebook creado: $($nb.id)"
}

# 4. Ejecutar el notebook (opcional)
if ($Run) {
    $start = Get-Date
    Write-Host "Ejecutando $NotebookName..." -ForegroundColor Cyan
    $jobsPath = "workspaces/$($ws.id)/items/$($nb.id)/jobs/instances"
    Invoke-Az rest --method post --url "$F/v1/$jobsPath`?jobType=RunNotebook" --resource $F `
        --headers 'Content-Type=application/json' --body '{}' | Out-Null
    # El POST devuelve 202 con la URL en el header Location, que az rest no expone: se toma la última ejecución
    $since = $start.ToUniversalTime().AddSeconds(-30)
    do {
        Start-Sleep -Seconds 15
        $job = (Get-Fabric $jobsPath).value |
            Where-Object { $_.startTimeUtc -and [datetime]::Parse($_.startTimeUtc).ToUniversalTime() -gt $since } |
            Sort-Object startTimeUtc -Descending | Select-Object -First 1
        if (-not $job) { $job = [pscustomobject]@{ status = 'NotStarted' } }
        Write-Host ("  {0,4} s  {1}" -f [int]((Get-Date) - $start).TotalSeconds, $job.status)
        if (((Get-Date) - $start).TotalSeconds -gt $TimeoutSec) { throw "Timeout esperando el notebook" }
    } while ($job.status -in 'NotStarted', 'InProgress')
    if ($job.status -ne 'Completed') { throw "El notebook terminó en $($job.status): $($job.failureReason | ConvertTo-Json -Compress)" }
    Write-Host "Notebook completado en $([int]((Get-Date) - $start).TotalSeconds) s" -ForegroundColor Green
}

Write-Host "Lakehouse: https://app.fabric.microsoft.com/groups/$($ws.id)/lakehouses/$($lh.id)" -ForegroundColor Green
