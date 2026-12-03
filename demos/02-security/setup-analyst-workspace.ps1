<#
.SYNOPSIS
    Workspace del analista para la parte Spark de la Demo 2 (idempotente).

.DESCRIPTION
    Un Viewer no puede correr notebooks en el workspace de las demos. El analista trabaja en su propio
    workspace, con un Lakehouse cuyas tablas son shortcuts al mirror de AdventureWorksLT. El shortcut no
    copia datos ni permisos: cuando el analista lee, OneLake aplica el rol del item de origen
    (RLS y CLS incluidos). Es el "la seguridad viaja con el dato".

    Crea:
      - Workspace "OneLake 2026 - Analista" en la capacidad de las demos, con el analista como Contributor.
      - Lakehouse "Analista" con schemas, y shortcuts SalesLT.Customer y SalesLT.Product al mirror.
      - Notebook "Demo2_Spark" con las consultas de la demo (notebooks/Demo2_Spark.py).
#>
[CmdletBinding()]
param(
    [string] $SourceWorkspace = 'OneLake 2026 - Demos',
    [string] $MirrorName      = 'AdventureWorksLT_AzureSQL',
    [string] $WorkspaceName   = 'OneLake 2026 - Analista',
    [string] $LakehouseName   = 'Analista',
    [string] $NotebookName    = 'Demo2_Spark',
    [string] $AnalystUpn      = 'analista.demo@Data4IT.onmicrosoft.com',
    [string] $CapacityName    = 'fconelake2026',
    [string] $SparkRuntime    = '1.3',
    [string[]] $Tables        = @('SalesLT/Customer', 'SalesLT/Product')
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

$src   = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $SourceWorkspace }
$md    = (Get-Fabric "workspaces/$($src.id)/mirroredDatabases").value | Where-Object { $_.displayName -eq $MirrorName }
$cap   = (Get-Fabric 'capacities').value | Where-Object { $_.displayName -eq $CapacityName }
$analystId = Invoke-Az ad user show --id $AnalystUpn --query id -o tsv

# 1. Workspace
$ws = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
if (-not $ws) {
    $ws = Send-Fabric post 'workspaces' @{ displayName = $WorkspaceName; capacityId = $cap.id
        description = 'Demo 2: el analista lee el mirror por shortcut; OneLake security aplica el rol de origen.' }
    Write-Host "Workspace creado: $($ws.id)"
}
$ra = (Get-Fabric "workspaces/$($ws.id)/roleAssignments").value | Where-Object { $_.principal.id -eq $analystId }
if (-not $ra) {
    Send-Fabric post "workspaces/$($ws.id)/roleAssignments" @{ principal = @{ id = $analystId; type = 'User' }; role = 'Contributor' } | Out-Null
    Write-Host "Analista agregado como Contributor"
}

# Runtime de Spark: OneLake security (RLS/CLS en Spark) requiere runtime 1.3; los workspaces nuevos
# vienen con 2.0 y la lectura del shortcut falla con Py4JJavaError.
#
# Starter Pool de 1 nodo: con RLS/CLS, cada consulta levanta además un "contexto de sistema"
# (SparkSecurityControl) que necesita vCores propios. El Starter Pool por defecto puede ocupar todo
# el límite de Spark de la capacidad (F4: 3 nodos x 8 = 24 vCores) y el contexto de sistema falla con
# OneSecurityContextAllocationException / CapacityLimitExceeded (430).
$spark = Get-Fabric "workspaces/$($ws.id)/spark/settings"
if ($spark.environment.runtimeVersion -ne $SparkRuntime -or
    $spark.pool.starterPool.maxNodeCount -ne 1 -or $spark.pool.starterPool.maxExecutors -ne 1) {
    Send-Fabric patch "workspaces/$($ws.id)/spark/settings" @{
        environment = @{ runtimeVersion = $SparkRuntime }
        pool        = @{ starterPool = @{ maxNodeCount = 1; maxExecutors = 1 } }
    } | Out-Null
    Write-Host ("Spark: runtime $($spark.environment.runtimeVersion) -> $SparkRuntime; Starter Pool " +
                "$($spark.pool.starterPool.maxNodeCount) -> 1 nodo")
}

# 2. Lakehouse con schemas
$lh = (Get-Fabric "workspaces/$($ws.id)/lakehouses").value | Where-Object { $_.displayName -eq $LakehouseName }
if (-not $lh) {
    Send-Fabric post "workspaces/$($ws.id)/lakehouses" @{ displayName = $LakehouseName
        creationPayload = @{ enableSchemas = $true } } | Out-Null
    $lh = Wait-Item $ws.id 'Lakehouse' $LakehouseName
    Write-Host "Lakehouse creado: $($lh.id)"
}

# 3. Shortcuts a las tablas del mirror
$existing = @((Get-Fabric "workspaces/$($ws.id)/items/$($lh.id)/shortcuts").value |
    ForEach-Object { "$($_.path.TrimStart('/'))/$($_.name)" })   # la API devuelve path = "/Tables/SalesLT"
foreach ($t in $Tables) {
    $schema, $table = $t -split '/'
    if ("Tables/$schema/$table" -in $existing) { continue }
    Send-Fabric post "workspaces/$($ws.id)/items/$($lh.id)/shortcuts?shortcutConflictPolicy=Abort" @{
        path = "Tables/$schema"; name = $table
        target = @{ oneLake = @{ workspaceId = $src.id; itemId = $md.id; path = "Tables/$schema/$table" } }
    } | Out-Null
    Write-Host "Shortcut Tables/$schema/$table -> $MirrorName"
}

# 4. Notebook (formato .py de Fabric), con el Lakehouse como default
$nbFile = Join-Path $PSScriptRoot 'notebooks/Demo2_Spark.py'
# ReadAllText con UTF8 explícito: Get-Content en PS 5.1 lee los archivos sin BOM como ANSI y rompe los acentos
$nbText = [IO.File]::ReadAllText($nbFile, [Text.Encoding]::UTF8).Replace('{{WORKSPACE_ID}}', $ws.id).Replace('{{LAKEHOUSE_ID}}', $lh.id).Replace('{{LAKEHOUSE_NAME}}', $LakehouseName)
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

Write-Host "Listo: https://app.fabric.microsoft.com/groups/$($ws.id)" -ForegroundColor Green
