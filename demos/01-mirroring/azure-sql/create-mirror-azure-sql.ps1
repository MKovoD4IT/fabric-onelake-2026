<#
.SYNOPSIS
    Crea el mirror de AdventureWorksLT (Azure SQL Database) en el workspace de demo de Fabric.

.DESCRIPTION
    1. Habilita la identidad del workspace (Workspace identity) si no existe.
    2. Crea en la base el usuario de esa identidad con permisos mínimos
       (../sql/fabric-principal-azure-sql.sql).
    2b. Convierte las columnas con alias types a su tipo base (../sql/convert-alias-types.sql):
       Fabric no las espeja.
    3. Crea la conexión de Fabric al servidor, autenticada con la identidad del workspace
       (el servidor es solo Entra: sin logins SQL ni secretos).
    4. Crea el mirrored database (todas las tablas).
    5. Da a la identidad administrada del servidor rol Contributor en el workspace
       (vía API no se otorga solo, a diferencia del portal) y arranca la replicación.
    6. Muestra el estado por tabla.
    Idempotente: se puede volver a correr; también sirve para ver el estado.

    Requiere: capacidad Fabric activa (infra/fabric/capacity-control.ps1 -Action Resume),
    az CLI con sesión en el tenant de Fabric (admin del workspace y admin Entra del servidor),
    sqlcmd (go-sqlcmd) y la IP del cliente en el firewall del servidor.

.EXAMPLE
    ./create-mirror-azure-sql.ps1
#>
[CmdletBinding()]
param(
    [string] $SqlServer     = 'sql-onelake-demo-30249',
    [string] $SqlResourceGroup = 'rg-dev-centus-mk',
    [string] $DatabaseName  = 'AdventureWorksLT',
    [string] $WorkspaceName = 'OneLake 2026 - Demos',
    [string] $MirrorName    = 'AdventureWorksLT_AzureSQL',
    [string] $ConnectionName = 'Azure SQL sql-onelake-demo AdventureWorksLT (workspace identity)'
)

$ErrorActionPreference = 'Stop'
$F    = 'https://api.fabric.microsoft.com'
$fqdn = "$SqlServer.database.windows.net"

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}

# API de Fabric vía az rest; el body va en un archivo temporal (evita problemas de comillas con az.cmd)
function Invoke-Fabric([string] $Method, [string] $Path, $Body) {
    $restArgs = @('rest', '--method', $Method, '--url', "$F/v1/$Path", '--resource', $F, '-o', 'json')
    $tmp = $null
    if ($null -ne $Body) {
        $tmp = New-TemporaryFile
        $Body | ConvertTo-Json -Depth 20 | Set-Content -Path $tmp -Encoding utf8
        $restArgs += @('--headers', 'Content-Type=application/json', '--body', "@$tmp")
    }
    try {
        $out = Invoke-Az @restArgs
        if ($out) { return ($out | Out-String | ConvertFrom-Json) }
    } finally {
        if ($tmp) { Remove-Item $tmp -Force }
    }
}

function Wait-Until([scriptblock] $Probe, [string] $What, [int] $TimeoutSec = 300) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        $r = & $Probe
        if ($r) { return $r }
        if ((Get-Date) -gt $deadline) { throw "Timeout esperando: $What" }
        Start-Sleep -Seconds 10
    }
}

Write-Host "== Workspace '$WorkspaceName'" -ForegroundColor Cyan
$ws = (Invoke-Fabric GET 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
if (-not $ws) { throw "No existe el workspace. Correr infra/fabric/deploy-fabric-capacity.ps1." }
Write-Host "Id: $($ws.id)"

Write-Host "== Identidad del workspace" -ForegroundColor Cyan
$identity = (Invoke-Fabric GET "workspaces/$($ws.id)").workspaceIdentity
if (-not $identity) {
    Invoke-Fabric POST "workspaces/$($ws.id)/provisionIdentity" | Out-Null
    $identity = Wait-Until { (Invoke-Fabric GET "workspaces/$($ws.id)").workspaceIdentity } 'identidad del workspace'
    Write-Host "Creada."
}
Write-Host "App id: $($identity.applicationId)"

Write-Host "== Usuario de la identidad en $DatabaseName" -ForegroundColor Cyan
# Una base serverless pausada rechaza la primera conexión mientras se reanuda
$sqlFile = Join-Path $PSScriptRoot '..\sql\fabric-principal-azure-sql.sql'
for ($i = 1; ; $i++) {
    sqlcmd -S $fqdn -d $DatabaseName --authentication-method ActiveDirectoryDefault -b -W `
        -v "WorkspaceIdentityName=$WorkspaceName" -i $sqlFile
    if ($LASTEXITCODE -eq 0) { break }
    if ($i -ge 8) { throw "sqlcmd falló (¿firewall o base no disponible?)" }
    Write-Host "Reintentando (la base puede estar reanudándose)..."
    Start-Sleep -Seconds 15
}

Write-Host "== Alias types a tipo base en $DatabaseName" -ForegroundColor Cyan
# Fabric no espeja columnas con alias types (Name, Phone, Flag...): desaparecen sin error.
# No hace nada si ya están convertidas; si el mirror está corriendo y quedan alias, aborta.
sqlcmd -S $fqdn -d $DatabaseName --authentication-method ActiveDirectoryDefault -b -W `
    -i (Join-Path $PSScriptRoot '..\sql\convert-alias-types.sql')
if ($LASTEXITCODE -ne 0) { throw "convert-alias-types.sql falló. Si el mirror está activo: detenerlo, convertir y volver a correr." }

Write-Host "== Conexión de Fabric" -ForegroundColor Cyan
$conn = (Invoke-Fabric GET 'connections').value | Where-Object { $_.displayName -eq $ConnectionName }
if (-not $conn) {
    $conn = Invoke-Fabric POST 'connections' @{
        connectivityType  = 'ShareableCloud'
        displayName       = $ConnectionName
        privacyLevel      = 'Organizational'
        connectionDetails = @{
            type           = 'SQL'
            creationMethod = 'Sql'
            parameters     = @(
                @{ dataType = 'Text'; name = 'server';   value = $fqdn }
                @{ dataType = 'Text'; name = 'database'; value = $DatabaseName }
            )
        }
        credentialDetails = @{
            singleSignOnType     = 'None'
            connectionEncryption = 'Encrypted'
            skipTestConnection   = $false
            credentials          = @{ credentialType = 'WorkspaceIdentity' }
        }
    }
    Write-Host "Creada."
}
Write-Host "Id: $($conn.id)"

Write-Host "== Mirrored database '$MirrorName'" -ForegroundColor Cyan
$findMirror = { (Invoke-Fabric GET "workspaces/$($ws.id)/mirroredDatabases").value |
                Where-Object { $_.displayName -eq $MirrorName } }
$mirror = & $findMirror
if (-not $mirror) {
    # Sin mountedTables = se espejan todas las tablas soportadas (y las nuevas)
    $definition = @{
        properties = @{
            source = @{
                type           = 'AzureSqlDatabase'
                typeProperties = @{ connection = $conn.id; database = $DatabaseName }
            }
            target = @{
                type           = 'MountedRelationalDatabase'
                typeProperties = @{ defaultSchema = 'dbo'; format = 'Delta' }
            }
        }
    }
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($definition | ConvertTo-Json -Depth 20)))
    Invoke-Fabric POST "workspaces/$($ws.id)/mirroredDatabases" @{
        displayName = $MirrorName
        description = "Demo 1: mirror de $DatabaseName desde Azure SQL Database ($SqlServer)"
        definition  = @{ parts = @(@{ path = 'mirroring.json'; payload = $payload; payloadType = 'InlineBase64' }) }
    } | Out-Null
    $mirror = Wait-Until $findMirror 'creación del mirrored database'
    Write-Host "Creado."
}
Write-Host "Id: $($mirror.id)"

Write-Host "== Permiso de la identidad del servidor en el workspace" -ForegroundColor Cyan
# La SAMI del servidor escribe los cambios en la landing zone del mirror y necesita Read+Write
# sobre el item. El portal lo otorga solo; vía API hay que hacerlo explícito, si no la base
# registra el error 22736 "Error occurred while interacting with landing zone" y las tablas
# quedan en Initialized. Se usa el rol Contributor del workspace (la API no expone permisos por item).
$samiId = Invoke-Az sql server show -g $SqlResourceGroup -n $SqlServer --query identity.principalId -o tsv
if (-not $samiId) { throw "El servidor $SqlServer no tiene System Assigned Managed Identity." }
$hasRole = (Invoke-Fabric GET "workspaces/$($ws.id)/roleAssignments").value |
    Where-Object { $_.principal.id -eq $samiId }
if (-not $hasRole) {
    Invoke-Fabric POST "workspaces/$($ws.id)/roleAssignments" @{
        principal = @{ id = $samiId; type = 'ServicePrincipal' }
        role      = 'Contributor'
    } | Out-Null
    Write-Host "Contributor otorgado a $SqlServer ($samiId)."
} else {
    Write-Host "$SqlServer ya tiene rol $($hasRole.role)."
}

# Recién creado pasa por Initializing antes de quedar en Initialized: esperar a un estado estable
$status = Wait-Until {
    $s = Invoke-Fabric POST "workspaces/$($ws.id)/mirroredDatabases/$($mirror.id)/getMirroringStatus"
    if ($s.status -notin 'Initializing', 'Stopping') { $s }
} 'inicialización del mirror'
Write-Host "Estado actual: $($status.status)"
if ($status.status -in 'Initialized', 'Stopped') {
    Write-Host "Arrancando la replicación..."
    Invoke-Fabric POST "workspaces/$($ws.id)/mirroredDatabases/$($mirror.id)/startMirroring" | Out-Null
}

Write-Host "== Estado" -ForegroundColor Cyan
$status = Wait-Until {
    $s = Invoke-Fabric POST "workspaces/$($ws.id)/mirroredDatabases/$($mirror.id)/getMirroringStatus"
    if ($s.status -in 'Running', 'Failed', 'Stopped') { $s }
} 'estado del mirror' 600
Write-Host "Mirror: $($status.status)"

$tables = (Invoke-Fabric POST "workspaces/$($ws.id)/mirroredDatabases/$($mirror.id)/getTablesMirroringStatus").data
$tables | Sort-Object sourceSchemaName, sourceTableName | Format-Table `
    @{ n = 'Tabla'; e = { "$($_.sourceSchemaName).$($_.sourceTableName)" } },
    status,
    @{ n = 'Filas'; e = { $_.metrics.processedRows } },
    @{ n = 'Última sync'; e = { $_.metrics.lastSyncDateTime } },
    @{ n = 'Error'; e = { $_.errorMessage } } -AutoSize

Write-Host "Mirror: https://app.fabric.microsoft.com/groups/$($ws.id)/mirroreddatabases/$($mirror.id)"
Write-Host "La carga inicial puede tardar unos minutos: volver a correr el script para ver el avance."
