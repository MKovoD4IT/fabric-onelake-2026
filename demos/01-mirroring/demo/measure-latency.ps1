<#
.SYNOPSIS
    Mide la latencia real del mirroring: inserta una fila marcada en la fuente y espera a verla
    en el SQL analytics endpoint de Fabric.

.DESCRIPTION
    - Azure SQL (AdventureWorksLT): INSERT en SalesLT.Customer con CompanyName = <marca>.
    - SQL Server 2022 (VM, AdventureWorks2022): INSERT en HumanResources.Department con
      Name = <marca>, vía Run Command (../sql-server-vm/invoke-sql-on-vm.ps1). Se lanza en
      paralelo con el sondeo porque Run Command tarda en volver.
    Latencia = momento en que la fila aparece en el lago − ModifiedDate de la fila (UTC, puesto
    por la fuente). La resolución es el intervalo de sondeo (5 s).
    Al final borra las filas de prueba (eso también se replica), salvo -KeepRows.

    Requiere: capacidad activa, mirrors corriendo y, para SqlServer, la VM encendida.

.EXAMPLE
    ./measure-latency.ps1                  # ambas fuentes
.EXAMPLE
    ./measure-latency.ps1 -Source AzureSql -Runs 3
#>
[CmdletBinding()]
param(
    [ValidateSet('AzureSql', 'SqlServer', 'Both')]
    [string] $Source       = 'Both',
    [int]    $Runs         = 1,
    [string] $Endpoint     = 'xifpq246xi2uhf27aa2swxbth4-bkz77icg47burfxbxsujdchzxq.datawarehouse.fabric.microsoft.com',
    [string] $AzureSqlFqdn = 'sql-onelake-demo-30249.database.windows.net',
    [string] $MirrorLT     = 'AdventureWorksLT_AzureSQL',
    [string] $MirrorAW     = 'AdventureWorks2022_SQLServer',
    [int]    $PollSec      = 5,
    [int]    $TimeoutSec   = 900,
    [switch] $KeepRows
)

$ErrorActionPreference = 'Stop'
$vmSql = Join-Path $PSScriptRoot '..\sql-server-vm\invoke-sql-on-vm.ps1'

function Invoke-Lake([string] $Db, [string] $Query) {
    $out = sqlcmd -S $Endpoint -d $Db --authentication-method ActiveDirectoryDefault -h -1 -W -b `
        -Q "SET NOCOUNT ON; $Query"
    if ($LASTEXITCODE -ne 0) { throw "Consulta al endpoint falló: $out" }
    ($out | Where-Object { $_ -and $_ -notmatch '^Statement ID' } | Select-Object -First 1)
}

function Wait-InLake([string] $Db, [string] $Query, [string] $Label) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $r = Invoke-Lake $Db $Query
        if ($r) { return @{ seenUtc = (Get-Date).ToUniversalTime(); sourceUtc = [datetime]::Parse($r) } }
        Start-Sleep -Seconds $PollSec
    }
    throw "Timeout: $Label no apareció en $TimeoutSec s"
}

function Measure-AzureSql([string] $tag) {
    # La base serverless puede estar pausada: la primera conexión falla mientras se reanuda
    # En PS 5.1, con 'Stop' el stderr redirigido de sqlcmd cortaría el script antes de reintentar
    $ErrorActionPreference = 'Continue'
    for ($i = 1; ; $i++) {
        sqlcmd -S $AzureSqlFqdn -d AdventureWorksLT --authentication-method ActiveDirectoryDefault -b -l 60 -Q @"
SET NOCOUNT ON;
INSERT SalesLT.Customer (FirstName, LastName, CompanyName, PasswordHash, PasswordSalt, ModifiedDate)
VALUES (N'OneLake', N'Latencia', N'$tag', 'x', 'x', SYSUTCDATETIME());
"@ 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { break }
        if ($i -ge 8) { throw "INSERT en Azure SQL falló" }
        Write-Host "Azure SQL no disponible (¿reanudándose?), reintento en 15 s..."
        Start-Sleep -Seconds 15
    }
    $r = Wait-InLake $MirrorLT ("SELECT CONVERT(varchar(30), ModifiedDate, 126) FROM SalesLT.Customer " +
                                "WHERE CompanyName = '$tag'") 'Azure SQL'
    if (-not $KeepRows) {
        sqlcmd -S $AzureSqlFqdn -d AdventureWorksLT --authentication-method ActiveDirectoryDefault -b `
            -Q "DELETE SalesLT.Customer WHERE CompanyName = N'$tag'" | Out-Null
    }
    $r
}

function Measure-SqlServer([string] $tag) {
    $f = Join-Path ([IO.Path]::GetTempPath()) "latency-$tag.sql"
    Set-Content $f -Encoding utf8 -Value @"
SET NOCOUNT ON;
INSERT HumanResources.Department (Name, GroupName, ModifiedDate)
VALUES (N'$tag', N'OneLake 2026', SYSUTCDATETIME());
"@
    # Run Command tarda ~30-60 s en volver: se lanza en paralelo y se sondea el lago mientras tanto
    $job = Start-Job -ScriptBlock {
        param($script, $sql)
        & powershell -NoProfile -ExecutionPolicy Bypass -File $script -SqlFile $sql 2>&1
        if ($LASTEXITCODE -ne 0) { throw "invoke-sql-on-vm falló" }
    } -ArgumentList $vmSql, $f
    try {
        $r = Wait-InLake $MirrorAW ("SELECT CONVERT(varchar(30), ModifiedDate, 126) FROM HumanResources.Department " +
                                    "WHERE Name = '$tag'") 'SQL Server'
    } finally {
        $job | Wait-Job | Receive-Job -ErrorAction Continue | Out-Null
        Remove-Job $job -Force
    }
    if (-not $KeepRows) {
        Set-Content $f -Encoding utf8 -Value "DELETE HumanResources.Department WHERE Name = N'$tag';"
        & powershell -NoProfile -ExecutionPolicy Bypass -File $vmSql -SqlFile $f | Out-Null
    }
    Remove-Item $f -Force
    $r
}

$results = foreach ($i in 1..$Runs) {
    foreach ($src in @('AzureSql', 'SqlServer') | Where-Object { $Source -in $_, 'Both' }) {
        $tag = "lat-$src-$((Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss'))"
        Write-Host "== $src, corrida $i ($tag)" -ForegroundColor Cyan
        $r = if ($src -eq 'AzureSql') { Measure-AzureSql $tag } else { Measure-SqlServer $tag }
        $lat = [math]::Round(($r.seenUtc - $r.sourceUtc).TotalSeconds)
        Write-Host "Commit en origen $($r.sourceUtc.ToString('HH:mm:ss')) UTC, visible en el lago $($r.seenUtc.ToString('HH:mm:ss')) UTC: $lat s"
        [pscustomobject]@{ Fuente = $src; Corrida = $i; LatenciaSeg = $lat }
    }
}

Write-Host ""
$results | Format-Table -AutoSize
Write-Host "Resolución: ±$PollSec s (intervalo de sondeo)."
