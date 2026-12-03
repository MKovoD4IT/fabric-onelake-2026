<#
.SYNOPSIS
    Crea (o actualiza) el rol de OneLake security de la Demo 2 en el mirror de AdventureWorksLT.

.DESCRIPTION
    Rol "VentasLinda" sobre AdventureWorksLT_AzureSQL:
      - SalesLT.Customer: RLS  SalesPerson = 'adventure-works\linda3'  (71 de 847 clientes)
                          CLS  sin EmailAddress, Phone, PasswordHash ni PasswordSalt
      - SalesLT.Product:  completa (sin RLS ni CLS)
      - Ninguna otra tabla: el analista no las ve.
    Miembro: el usuario de prueba (asignación directa: los cambios en grupos tardan hasta 1 h).

    El PUT de dataAccessRoles reemplaza la lista completa de roles del item: el script conserva
    los roles existentes (DefaultReader incluido) y solo agrega o reemplaza el suyo.
    Los cambios de roles tardan ~5 min en aplicarse en todos los motores.

.EXAMPLE
    ./setup-onelake-role.ps1
.EXAMPLE
    ./setup-onelake-role.ps1 -Remove     # quita el rol (deja los demás)
#>
[CmdletBinding()]
param(
    [string] $WorkspaceName = 'OneLake 2026 - Demos',
    [string] $MirrorName    = 'AdventureWorksLT_AzureSQL',
    [string] $RoleName      = 'VentasLinda',
    [string] $MemberUpn     = 'analista.demo@Data4IT.onmicrosoft.com',
    [switch] $Remove,
    # Por defecto se quita DefaultReader (Path *, para quien tenga ReadAll). Los roles se combinan por
    # unión: si el analista también cae en DefaultReader, ve todo y RLS/CLS no se notan.
    # La definición se guarda en default-reader.backup.json para restaurarla con -KeepDefaultReader.
    [switch] $KeepDefaultReader
)

$ErrorActionPreference = 'Stop'
$F = 'https://api.fabric.microsoft.com'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args[0..2] -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}
function Get-Fabric([string] $Path) {
    Invoke-Az rest --method get --url "$F/v1/$Path" --resource $F -o json | Out-String | ConvertFrom-Json
}

$ws = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
$md = (Get-Fabric "workspaces/$($ws.id)/mirroredDatabases").value | Where-Object { $_.displayName -eq $MirrorName }
if (-not $md) { throw "No existe el mirror $MirrorName" }
$rolesUrl = "workspaces/$($ws.id)/items/$($md.id)/dataAccessRoles"

$tenantId = Invoke-Az account show --query tenantId -o tsv
$memberId = Invoke-Az ad user show --id $MemberUpn --query id -o tsv

$customer = '/Tables/SalesLT/Customer'
$product  = '/Tables/SalesLT/Product'
$visibleCustomerCols = 'CustomerID', 'NameStyle', 'Title', 'FirstName', 'MiddleName', 'LastName', 'Suffix',
                       'CompanyName', 'SalesPerson', 'rowguid', 'ModifiedDate'

$role = [ordered]@{
    name          = $RoleName
    decisionRules = @(
        [ordered]@{
            effect      = 'Permit'
            permission  = @(
                @{ attributeName = 'Path';   attributeValueIncludedIn = @($customer, $product) }
                @{ attributeName = 'Action'; attributeValueIncludedIn = @('Read') }
            )
            constraints = [ordered]@{
                columns = @(
                    [ordered]@{ tablePath = $customer; columnNames = $visibleCustomerCols
                                columnEffect = 'Permit'; columnAction = @('Read') }
                )
                rows    = @(
                    [ordered]@{ tablePath = $customer
                                value     = "SELECT * FROM SalesLT.Customer WHERE SalesPerson = 'adventure-works\linda3'" }
                )
            }
        }
    )
    members       = @{ microsoftEntraMembers = @(@{ tenantId = $tenantId; objectId = $memberId }) }
}

# Roles actuales, sin los campos de solo lectura
$all = @((Get-Fabric $rolesUrl).value | Select-Object -Property * -ExcludeProperty id, etag, kind)
$backup = Join-Path $PSScriptRoot 'default-reader.backup.json'
$dr = $all | Where-Object { $_.name -eq 'DefaultReader' }
if ($dr) { $dr | ConvertTo-Json -Depth 20 | Set-Content -Encoding utf8 $backup }
$current = @($all | Where-Object { $_.name -ne $RoleName -and ($KeepDefaultReader -or $_.name -ne 'DefaultReader') })
if ($KeepDefaultReader -and -not $dr -and (Test-Path $backup)) {
    $current += Get-Content -Raw $backup | ConvertFrom-Json
}
$new = if ($Remove) { $current } else { $current + [pscustomobject]$role }

$tmp = New-TemporaryFile
try {
    [IO.File]::WriteAllText($tmp, (@{ value = @($new) } | ConvertTo-Json -Depth 20))
    Invoke-Az rest --method put --url "$F/v1/$rolesUrl" --resource $F `
        --headers 'Content-Type=application/json' --body "@$tmp" | Out-Null
} finally { Remove-Item $tmp }

$after = (Get-Fabric $rolesUrl).value
Write-Host "Roles en ${MirrorName}: $(($after.name) -join ', ')" -ForegroundColor Green
$r = $after | Where-Object { $_.name -eq $RoleName }
if ($r) {
    $r.decisionRules[0].constraints | ConvertTo-Json -Depth 10
    Write-Host "Miembro: $MemberUpn. Esperar ~5 min antes de probar." -ForegroundColor Cyan
}
