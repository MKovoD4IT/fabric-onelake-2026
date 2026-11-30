<#
.SYNOPSIS
    Pausa, reanuda, escala o consulta la capacidad Fabric de la charla.

.DESCRIPTION
    Una capacidad activa cobra por hora aunque nadie la use. Pausarla al terminar de trabajar.
    Mientras está pausada, el mirroring se detiene (retoma al reanudar) y los items no se abren.

.EXAMPLE
    ./capacity-control.ps1 -Action Status
.EXAMPLE
    ./capacity-control.ps1 -Action Suspend
.EXAMPLE
    ./capacity-control.ps1 -Action Scale -Sku F8
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Status', 'Suspend', 'Resume', 'Scale')]
    [string] $Action,
    [ValidateSet('F2', 'F4', 'F8', 'F16', 'F32', 'F64')]
    [string] $Sku,
    [string] $ResourceGroup = 'rg-dev-centus-fabric01',
    [string] $CapacityName  = 'fconelake2026'
)

$ErrorActionPreference = 'Stop'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}

$sub = Invoke-Az account show --query id -o tsv
$url = "https://management.azure.com/subscriptions/$sub/resourceGroups/$ResourceGroup" +
       "/providers/Microsoft.Fabric/capacities/$CapacityName"
$api = '?api-version=2023-11-01'

function Get-Capacity { Invoke-Az rest --method get --url "$url$api" -o json | Out-String | ConvertFrom-Json }

switch ($Action) {
    'Suspend' { Invoke-Az rest --method post --url "$url/suspend$api" -o none }
    'Resume'  { Invoke-Az rest --method post --url "$url/resume$api" -o none }
    'Scale' {
        if (-not $Sku) { throw "Indicar -Sku para escalar." }
        $tmp = New-TemporaryFile
        try {
            @{ sku = @{ name = $Sku; tier = 'Fabric' } } | ConvertTo-Json | Set-Content $tmp -Encoding utf8
            Invoke-Az rest --method patch --url "$url$api" --headers 'Content-Type=application/json' `
                --body "@$tmp" -o none
        } finally { Remove-Item $tmp -Force }
    }
}

if ($Action -in 'Suspend', 'Resume') {
    $target = if ($Action -eq 'Suspend') { 'Paused' } else { 'Active' }
    do { Start-Sleep -Seconds 5; $cap = Get-Capacity } while ($cap.properties.state -ne $target)
} else {
    $cap = Get-Capacity
}
Write-Host "$CapacityName : $($cap.properties.state), SKU $($cap.sku.name)"
