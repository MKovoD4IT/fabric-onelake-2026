<#
.SYNOPSIS
    Ejecuta un archivo .sql en el SQL Server 2022 de la VM, vía Run Command (sin RDP).

.DESCRIPTION
    Corre sqlcmd dentro de la VM como el admin local (sysadmin en SQL Server, autenticación
    Windows), con -b para que un error corte la ejecución. El .sql viaja en base64 dentro del
    script generado: no hay problemas de comillas con az.cmd.
    Las variables de sqlcmd (-v) se pasan con -Variables.
    La VM tiene que estar encendida (az vm start).

    Contraseña del admin (fuera del repo): %USERPROFILE%\.fabric-onelake\<VmName>.txt

.EXAMPLE
    ./invoke-sql-on-vm.ps1 -SqlFile ..\sql\convert-alias-types.sql -Database AdventureWorks2022
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SqlFile,
    [string]    $Database      = 'AdventureWorks2022',
    [hashtable] $Variables     = @{},
    [string]    $ResourceGroup = 'rg-dev-centus-mk',
    [string]    $VmName        = 'vmsql22dev01',
    [string]    $AdminUser     = 'vmsql22dev01admin',
    [int]       $TimeoutSec    = 1800
)

$ErrorActionPreference = 'Stop'

$secretFile = Join-Path $env:USERPROFILE ".fabric-onelake\$VmName.txt"
$adminPw = ((Get-Content $secretFile) | Where-Object { $_ -like 'Password:*' }) -replace '^Password:\s*', ''

$sqlB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path $SqlFile)))
$vars   = ($Variables.GetEnumerator() | ForEach-Object { "'-v'; '$($_.Key)=$($_.Value -replace "'", "''")'" }) -join '; '

$vmScript = @"
`$ErrorActionPreference = 'Stop'
`$f = Join-Path `$env:TEMP ('run-' + [guid]::NewGuid() + '.sql')
[IO.File]::WriteAllBytes(`$f, [Convert]::FromBase64String('$sqlB64'))
try {
    `$a = @('-S', '.', '-E', '-d', '$Database', '-b', '-I', '-W', '-i', `$f)
    $(if ($vars) { "`$a += @($vars)" })
    & sqlcmd @a
    exit `$LASTEXITCODE
} finally {
    Remove-Item `$f -Force -ErrorAction SilentlyContinue
}
"@
$tmp = Join-Path ([IO.Path]::GetTempPath()) "invoke-sql-on-vm-$([guid]::NewGuid()).ps1"
Set-Content -Path $tmp -Value $vmScript -Encoding utf8

$rcName = 'invoke-sql-' + [IO.Path]::GetFileNameWithoutExtension($SqlFile).ToLower() -replace '[^a-z0-9-]', '-'
Write-Host "== $SqlFile en $VmName/$Database" -ForegroundColor Cyan
# En PS 5.1, con 'Stop' el stderr de az cortaría el script antes de mostrar el error del SQL
$ErrorActionPreference = 'Continue'
try {
    & az vm run-command create -g $ResourceGroup --vm-name $VmName --name $rcName `
        --script "@$tmp" --run-as-user $AdminUser --run-as-password $adminPw `
        --timeout-in-seconds $TimeoutSec -o none 2>$null
    $createExit = $LASTEXITCODE
    $view = & az vm run-command show -g $ResourceGroup --vm-name $VmName --name $rcName --instance-view `
        --query instanceView -o json | ConvertFrom-Json
} finally {
    Remove-Item $tmp -Force
    & az vm run-command delete -g $ResourceGroup --vm-name $VmName --name $rcName --yes -o none 2>$null
}

Write-Host $view.output
if ($view.error) { Write-Host $view.error -ForegroundColor Red }
if ($createExit -ne 0 -or $view.executionState -ne 'Succeeded' -or $view.exitCode -ne 0) {
    throw "Run Command terminó en estado $($view.executionState) (exit $($view.exitCode))"
}
