<#
.SYNOPSIS
    Espera el commit Delta de un cambio en el mirror y fuerza la sincronización del SQL analytics endpoint.

.DESCRIPTION
    El mirroring deja el cambio en OneLake en ~10-40 s, pero el SQL analytics endpoint sincroniza su
    metadata por su cuenta y puede tardar 1,5-2,5 min más en verlo (medido el 2026-12-02).
    Este script:
      1. Espera un commit nuevo en Tables/<schema>/<tabla>/_delta_log del mirror (posterior a -Since).
      2. Llama a refreshMetadata del SQL analytics endpoint de ese mirror.
    Con eso el cambio se ve en T-SQL ~20-30 s después del commit en origen.

    Alternativa manual: en el portal, SQL analytics endpoint > botón de refresh de metadata.

.EXAMPLE
    ./refresh-endpoint.ps1 -Mirror AdventureWorksLT_AzureSQL -Table SalesLT.Product
.EXAMPLE
    ./refresh-endpoint.ps1 -Mirror AdventureWorks2022_SQLServer -Table Production.Product -Since (Get-Date).AddMinutes(-2)
.EXAMPLE
    ./refresh-endpoint.ps1 -Mirror AdventureWorksLT_AzureSQL    # solo refresh, sin esperar commit
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('AdventureWorksLT_AzureSQL', 'AdventureWorks2022_SQLServer')]
    [string]   $Mirror,
    # schema.tabla del mirror. Si se omite, no espera commit: solo fuerza el refresh.
    [string]   $Table,
    # Commits posteriores a este momento (por defecto, hace 2 min: cubre el cambio recién hecho,
    # también el de la VM, cuyo Run Command vuelve 30-60 s después del commit)
    [datetime] $Since         = (Get-Date).AddSeconds(-120),
    [string]   $WorkspaceName = 'OneLake 2026 - Demos',
    [int]      $TimeoutSec    = 300
)

$ErrorActionPreference = 'Stop'
$F = 'https://api.fabric.microsoft.com'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}
function Get-Fabric([string] $Path) {
    Invoke-Az rest --method get --url "$F/v1/$Path" --resource $F -o json | Out-String | ConvertFrom-Json
}

$ws = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
$md = (Get-Fabric "workspaces/$($ws.id)/mirroredDatabases").value | Where-Object { $_.displayName -eq $Mirror }
$sqlEp = (Get-Fabric "workspaces/$($ws.id)/mirroredDatabases/$($md.id)").properties.sqlEndpointProperties.id

$start = Get-Date
if ($Table) {
    $tok = Invoke-Az account get-access-token --resource https://storage.azure.com --query accessToken -o tsv
    $h = @{ Authorization = "Bearer $tok"; 'x-ms-version' = '2023-11-03' }
    $dir = "$($md.id)/Tables/$($Table -replace '\.', '/')/_delta_log"
    $sinceUtc = $Since.ToUniversalTime()
    Write-Host "Esperando el commit Delta de $Table en OneLake..." -ForegroundColor Cyan
    while ($true) {
        $commit = (Invoke-RestMethod -Headers $h -Uri ("https://onelake.dfs.fabric.microsoft.com/$($ws.id)" +
                    "?resource=filesystem&recursive=false&directory=$dir")).paths |
            Where-Object { $_.name -like '*.json' -and [datetime]::Parse($_.lastModified).ToUniversalTime() -gt $sinceUtc } |
            Select-Object -First 1
        if ($commit) { break }
        if (((Get-Date) - $start).TotalSeconds -gt $TimeoutSec) { throw "No llegó ningún commit en $TimeoutSec s." }
        Start-Sleep -Seconds 2
    }
    $commitUtc = [datetime]::Parse($commit.lastModified).ToUniversalTime()
    Write-Host ("Commit $(($commit.name -split '/')[-1]) en OneLake a las $($commitUtc.ToString('HH:mm:ss')) UTC " +
                "(se esperó $([math]::Round(((Get-Date) - $start).TotalSeconds)) s).")
}

Write-Host "Sincronizando el SQL analytics endpoint..." -ForegroundColor Cyan
$r = Invoke-Az rest --method post --url "$F/v1/workspaces/$($ws.id)/sqlEndpoints/$sqlEp/refreshMetadata" `
    --resource $F --headers 'Content-Type=application/json' --body '{}' -o json | Out-String | ConvertFrom-Json
$failed = $r.value | Where-Object { $_.status -eq 'Failure' }
if ($failed) { $failed | ForEach-Object { Write-Warning "$($_.tableName): $($_.error.message)" } }
if ($Table) {
    $t = $r.value | Where-Object { $_.tableName -eq $Table }
    Write-Host "$Table : $($t.status)"
}
Write-Host "Listo en $([math]::Round(((Get-Date) - $start).TotalSeconds)) s. Ya se puede consultar." -ForegroundColor Green
