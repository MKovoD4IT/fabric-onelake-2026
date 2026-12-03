<#
.SYNOPSIS
    Crea la capacidad Fabric (F SKU) y el workspace de demo de la charla.

.DESCRIPTION
    - Capacidad Microsoft.Fabric/capacities en la misma región que las fuentes (Central US)
      y el mismo tenant de Entra (requisito de Mirroring), con el usuario actual como admin.
    - Si la capacidad existe y está pausada, la reanuda.
    - Workspace de demo asignado a esa capacidad (API REST de Fabric).
    Idempotente: se puede volver a correr.

    Costo: la capacidad cobra por hora mientras está activa (F4 ≈ USD 0,72/h PAYG).
    Pausarla con capacity-control.ps1 -Action Suspend cuando no se use.
    Mientras está pausada, el mirroring se detiene y los items no se pueden abrir.

    SKU: F4 como mínimo. En F2, Spark con OneLake security (RLS/CLS) falla con
    OneSecurityContextAllocationException: no queda capacidad para el contexto de sistema que
    aplica los filtros junto a la sesión del notebook (Demo 2, 2026-12-03).
    Para el día del evento conviene escalar (por ejemplo F8) para que Spark y Direct Lake respondan sin esperas:
      ./capacity-control.ps1 -Action Scale -Sku F8

    Requiere: az CLI con sesión en el tenant de Fabric (data4it).

.EXAMPLE
    ./deploy-fabric-capacity.ps1
.EXAMPLE
    ./deploy-fabric-capacity.ps1 -Sku F4 -WorkspaceName 'OneLake 2026 - Ensayo'
#>
[CmdletBinding()]
param(
    [string] $ResourceGroup = 'rg-dev-centus-fabric01',
    [string] $Location      = 'centralus',
    # Solo minúsculas y números, empezando por letra (regla de Microsoft.Fabric)
    [ValidatePattern('^[a-z][a-z0-9]{2,62}$')]
    [string] $CapacityName  = 'fconelake2026',
    [ValidateSet('F2', 'F4', 'F8', 'F16', 'F32', 'F64')]
    [string] $Sku           = 'F4',
    [string] $WorkspaceName = 'OneLake 2026 - Demos'
)

$ErrorActionPreference = 'Stop'

$ApiVersion = '2023-11-01'
$FabricApi  = 'https://api.fabric.microsoft.com'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}

# az rest con el body en un archivo temporal (evita problemas de comillas con az.cmd)
function Invoke-AzRest([string] $Method, [string] $Url, $Body, [string] $Resource) {
    $restArgs = @('rest', '--method', $Method, '--url', $Url, '-o', 'json')
    if ($Resource) { $restArgs += @('--resource', $Resource) }
    $tmp = $null
    if ($null -ne $Body) {
        $tmp = New-TemporaryFile
        $Body | ConvertTo-Json -Depth 10 | Set-Content -Path $tmp -Encoding utf8
        $restArgs += @('--headers', 'Content-Type=application/json', '--body', "@$tmp")
    }
    try {
        $out = Invoke-Az @restArgs
        if ($out) { return ($out | Out-String | ConvertFrom-Json) }
    } finally {
        if ($tmp) { Remove-Item $tmp -Force }
    }
}

Write-Host "== Cuenta de Azure" -ForegroundColor Cyan
$account = Invoke-Az account show -o json | ConvertFrom-Json
Write-Host "Suscripción: $($account.name) ($($account.id))"
Write-Host "Tenant:      $($account.tenantId)"
$me = Invoke-Az ad signed-in-user show -o json | ConvertFrom-Json
Write-Host "Admin:       $($me.userPrincipalName)"

Write-Host "== Proveedor Microsoft.Fabric" -ForegroundColor Cyan
if ((Invoke-Az provider show -n Microsoft.Fabric --query registrationState -o tsv) -ne 'Registered') {
    Write-Host "Registrando (puede tardar unos minutos)..."
    Invoke-Az provider register -n Microsoft.Fabric --wait -o none
}
Write-Host "Registrado."

Write-Host "== Resource group $ResourceGroup ($Location)" -ForegroundColor Cyan
if ((Invoke-Az group exists -n $ResourceGroup) -eq 'true') {
    Write-Host "Ya existe; se usa tal cual."
} else {
    Invoke-Az group create -n $ResourceGroup -l $Location --tags proyecto=fabric-onelake-2026 -o none
}

$capUrl = "https://management.azure.com/subscriptions/$($account.id)/resourceGroups/$ResourceGroup" +
          "/providers/Microsoft.Fabric/capacities/$($CapacityName)?api-version=$ApiVersion"

Write-Host "== Capacidad $CapacityName ($Sku)" -ForegroundColor Cyan
$existing = Invoke-Az resource list -g $ResourceGroup --resource-type Microsoft.Fabric/capacities `
    --query "[?name=='$CapacityName'] | length(@)" -o tsv
if ($existing -eq '0') {
    $check = Invoke-AzRest POST ("https://management.azure.com/subscriptions/$($account.id)/providers/" +
        "Microsoft.Fabric/locations/$Location/checkNameAvailability?api-version=$ApiVersion") `
        @{ name = $CapacityName; type = 'Microsoft.Fabric/capacities' }
    if (-not $check.nameAvailable) { throw "Nombre de capacidad no disponible: $($check.message)" }

    Invoke-AzRest PUT $capUrl @{
        location   = $Location
        sku        = @{ name = $Sku; tier = 'Fabric' }
        tags       = @{ proyecto = 'fabric-onelake-2026' }
        properties = @{ administration = @{ members = @($me.userPrincipalName) } }
    } | Out-Null
    Write-Host "Creando..."
} else {
    Write-Host "Ya existe; no se cambia el SKU (usar capacity-control.ps1 -Action Scale)."
}

do {
    $cap = Invoke-AzRest GET $capUrl
    if ($cap.properties.provisioningState -notin 'Succeeded', 'Failed') { Start-Sleep -Seconds 10 }
} while ($cap.properties.provisioningState -notin 'Succeeded', 'Failed')
if ($cap.properties.provisioningState -eq 'Failed') { throw "La capacidad quedó en estado Failed." }

if ($cap.properties.state -eq 'Paused') {
    Write-Host "Está pausada; reanudando..."
    Invoke-AzRest POST ($capUrl -replace '\?', '/resume?') | Out-Null
    do {
        Start-Sleep -Seconds 10
        $cap = Invoke-AzRest GET $capUrl
    } while ($cap.properties.state -ne 'Active')
}
Write-Host "Estado: $($cap.properties.state), SKU $($cap.sku.name)"

Write-Host "== Workspace '$WorkspaceName'" -ForegroundColor Cyan
# La capacidad puede tardar un poco en aparecer en la API de Fabric
$fabricCap = $null
for ($i = 0; $i -lt 18 -and -not $fabricCap; $i++) {
    $fabricCap = (Invoke-AzRest GET "$FabricApi/v1/capacities" -Resource $FabricApi).value |
        Where-Object { $_.displayName -eq $CapacityName }
    if (-not $fabricCap) { Start-Sleep -Seconds 10 }
}
if (-not $fabricCap) { throw "La capacidad no aparece en la API de Fabric. Reintentar en unos minutos." }

$ws = (Invoke-AzRest GET "$FabricApi/v1/workspaces" -Resource $FabricApi).value |
    Where-Object { $_.displayName -eq $WorkspaceName }
if (-not $ws) {
    $ws = Invoke-AzRest POST "$FabricApi/v1/workspaces" @{
        displayName = $WorkspaceName
        description = 'Demos de la charla "Del transaccional y el DW tradicional a OneLake"'
        capacityId  = $fabricCap.id
    } -Resource $FabricApi
    Write-Host "Creado."
} elseif ($ws.capacityId -ne $fabricCap.id) {
    Invoke-AzRest POST "$FabricApi/v1/workspaces/$($ws.id)/assignToCapacity" @{ capacityId = $fabricCap.id } `
        -Resource $FabricApi | Out-Null
    Write-Host "Ya existía; asignado a $CapacityName."
} else {
    Write-Host "Ya existe y está en $CapacityName."
}

Write-Host ""
Write-Host "Listo." -ForegroundColor Green
Write-Host "Capacidad: $CapacityName ($($cap.sku.name), $Location) - id Fabric $($fabricCap.id)"
Write-Host "Workspace: https://app.fabric.microsoft.com/groups/$($ws.id)"
Write-Host ""
Write-Host "Pausar cuando no se use:  ./capacity-control.ps1 -Action Suspend" -ForegroundColor Yellow
