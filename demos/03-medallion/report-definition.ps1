<#
.SYNOPSIS
    Demo 3: exporta o recrea el reporte de Power BI sobre el modelo "Ventas Medallion".

.DESCRIPTION
    -Export   baja la definición (PBIR) del reporte del workspace a ./report/.
    (default) crea o actualiza el reporte en el workspace a partir de ./report/, enlazado al modelo
              "Ventas Medallion" del mismo workspace (el id del modelo se reemplaza al publicar).

.EXAMPLE
    ./report-definition.ps1 -Export
.EXAMPLE
    ./report-definition.ps1
#>
[CmdletBinding()]
param(
    [string] $WorkspaceName = 'OneLake 2026 - Demos',
    [string] $ReportName    = 'Medallion_Report',
    [string] $ModelName     = 'Ventas Medallion',
    [switch] $Export
)

$ErrorActionPreference = 'Stop'
$F   = 'https://api.fabric.microsoft.com'
$dir = Join-Path $PSScriptRoot 'report'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args[0..3] -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}
function Get-Fabric([string] $Path) {
    Invoke-Az rest --method get --url "$F/v1/$Path" --resource $F -o json | Out-String | ConvertFrom-Json
}
# Operación larga (202 + Location); devuelve el resultado si la operación lo tiene
function Invoke-FabricLro([string] $Path, $Body) {
    $tok = Invoke-Az account get-access-token --resource $F --query accessToken -o tsv
    $h = @{ Authorization = "Bearer $tok" }
    $json = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 20))
    $resp = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$F/v1/$Path" -Headers $h -ContentType 'application/json' -Body $json
    if ($resp.StatusCode -ne 202) {
        if ($resp.Content) { return [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()) | ConvertFrom-Json }
        return
    }
    $loc = $resp.Headers['Location']
    do {
        Start-Sleep -Seconds 3
        $op = Invoke-RestMethod -Uri $loc -Headers $h
    } while ($op.status -in 'NotStarted', 'Running')
    if ($op.status -ne 'Succeeded') { throw "Operación $($op.status): $($op.error.message)" }
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri "$loc/result" -Headers $h
        return [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
    } catch { return }
}

$ws = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
$rp = (Get-Fabric "workspaces/$($ws.id)/reports").value | Where-Object { $_.displayName -eq $ReportName }
$sm = (Get-Fabric "workspaces/$($ws.id)/semanticModels").value | Where-Object { $_.displayName -eq $ModelName }
$utf8 = New-Object Text.UTF8Encoding($false)

if ($Export) {
    if (-not $rp) { throw "No existe el reporte $ReportName" }
    $def = Invoke-FabricLro "workspaces/$($ws.id)/reports/$($rp.id)/getDefinition?format=PBIR" @{}
    if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
    foreach ($p in $def.definition.parts) {
        $file = Join-Path $dir $p.path
        New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
        $bytes = [Convert]::FromBase64String($p.payload)
        if ($p.path -eq 'definition.pbir') {
            # el id del modelo depende del entorno: se guarda como marcador
            $txt = [Text.Encoding]::UTF8.GetString($bytes) -replace [regex]::Escape($sm.id), '{{SEMANTIC_MODEL_ID}}'
            $bytes = $utf8.GetBytes($txt)
        }
        [IO.File]::WriteAllBytes($file, $bytes)
    }
    Write-Host "Exportadas $($def.definition.parts.Count) partes a $dir" -ForegroundColor Green
    return
}

if (-not $sm) { throw "No existe el modelo $ModelName (correr setup-semantic-model.ps1)" }
$parts = Get-ChildItem $dir -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($dir.Length + 1).Replace('\', '/')
    $bytes = [IO.File]::ReadAllBytes($_.FullName)
    if ($rel -eq 'definition.pbir') {
        $bytes = $utf8.GetBytes(([Text.Encoding]::UTF8.GetString($bytes) -replace '\{\{SEMANTIC_MODEL_ID\}\}', $sm.id))
    }
    @{ path = $rel; payloadType = 'InlineBase64'; payload = [Convert]::ToBase64String($bytes) }
}
$definition = @{ format = 'PBIR'; parts = @($parts) }
if ($rp) {
    Invoke-FabricLro "workspaces/$($ws.id)/reports/$($rp.id)/updateDefinition" @{ definition = $definition } | Out-Null
    Write-Host "Reporte actualizado: $($rp.id)"
} else {
    Invoke-FabricLro "workspaces/$($ws.id)/reports" @{ displayName = $ReportName; definition = $definition } | Out-Null
    $rp = (Get-Fabric "workspaces/$($ws.id)/reports").value | Where-Object { $_.displayName -eq $ReportName }
    Write-Host "Reporte creado: $($rp.id)"
}
Write-Host "Reporte: https://app.fabric.microsoft.com/groups/$($ws.id)/reports/$($rp.id)" -ForegroundColor Green
