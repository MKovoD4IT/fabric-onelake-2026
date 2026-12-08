<#
.SYNOPSIS
    Demo 3: modelo semántico Direct Lake (on OneLake) sobre gold del Lakehouse Medallion (idempotente).

.DESCRIPTION
    Genera la definición TMDL (estrella fact_sales + dim_customer + dim_product, medidas en español)
    y crea o actualiza el modelo "Ventas Medallion" en el workspace de las demos.
    Direct Lake on OneLake: el modelo lee los Delta de gold directamente desde OneLake, sin importar
    datos ni pasar por el SQL endpoint.
    Al final hace un refresh (en Direct Lake es un "reframing": solo relee el último commit Delta)
    y valida con una consulta DAX.
#>
[CmdletBinding()]
param(
    [string] $WorkspaceName = 'OneLake 2026 - Demos',
    [string] $LakehouseName = 'Medallion',
    [string] $ModelName     = 'Ventas Medallion'
)

$ErrorActionPreference = 'Stop'
$F  = 'https://api.fabric.microsoft.com'
$PB = 'https://analysis.windows.net/powerbi/api'

function Invoke-Az {
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args[0..3] -join ' ') falló (exit $LASTEXITCODE)" }
    return $out
}
function Get-Fabric([string] $Path) {
    Invoke-Az rest --method get --url "$F/v1/$Path" --resource $F -o json | Out-String | ConvertFrom-Json
}
function Send-Rest([string] $Method, [string] $Url, [string] $Resource, $Body) {
    $tmp = New-TemporaryFile
    try {
        [IO.File]::WriteAllText($tmp, ($Body | ConvertTo-Json -Depth 20))
        $out = Invoke-Az rest --method $Method --url $Url --resource $Resource `
            --headers 'Content-Type=application/json' --body "@$tmp" -o json | Out-String
        if ($out.Trim()) { return $out | ConvertFrom-Json }
    } finally { Remove-Item $tmp }
}

$ws = (Get-Fabric 'workspaces').value | Where-Object { $_.displayName -eq $WorkspaceName }
$lh = (Get-Fabric "workspaces/$($ws.id)/lakehouses").value | Where-Object { $_.displayName -eq $LakehouseName }
if (-not $lh) { throw "No existe el Lakehouse $LakehouseName (correr setup-medallion.ps1)" }

# ---------- Definición del modelo ----------
$TAB = "`t"   # ojo: no llamarla $T, PowerShell no distingue $T de $t
$money = '\$ #,0.00'

# tabla -> columnas: nombre, tipo, formato (opcional)
$tables = [ordered]@{
    fact_sales   = @(
        @('SalesOrderID', 'int64'), @('SalesOrderDetailID', 'int64'), @('SalesOrderNumber', 'string'),
        @('OrderDate', 'dateTime', 'dd/mm/yyyy'), @('CustomerID', 'int64'), @('ProductID', 'int64'),
        @('OrderQty', 'int64', '#,0'), @('UnitPrice', 'decimal', $money), @('SalesAmount', 'decimal', $money),
        @('Cost', 'decimal', $money), @('Margin', 'decimal', $money))
    dim_customer = @(
        @('CustomerID', 'int64'), @('CustomerName', 'string'), @('CompanyName', 'string'), @('SalesPerson', 'string'),
        @('City', 'string'), @('StateProvince', 'string'), @('CountryRegion', 'string'))
    dim_product  = @(
        @('ProductID', 'int64'), @('Product', 'string'), @('ProductNumber', 'string'), @('Color', 'string'),
        @('Category', 'string'), @('ParentCategory', 'string'),
        @('ListPrice', 'decimal', $money), @('StandardCost', 'decimal', $money))
}
$measures = @{
    fact_sales = @(
        @('Ventas',    'SUM(fact_sales[SalesAmount])',              $money),
        @('Costo',     'SUM(fact_sales[Cost])',                     $money),
        @('Margen',    'SUM(fact_sales[Margin])',                   $money),
        @('Margen %',  'DIVIDE([Margen], [Ventas])',                '0.0 %'),
        @('Unidades',  'SUM(fact_sales[OrderQty])',                 '#,0'),
        @('Pedidos',   'DISTINCTCOUNT(fact_sales[SalesOrderID])',   '#,0'))
    # coma unaria: sin ella PowerShell aplana una lista de un solo elemento
    dim_product = @(,
        @('Productos', 'COUNTROWS(dim_product)',                    '#,0'))
}
$hidden = 'fact_sales.CustomerID', 'fact_sales.ProductID', 'fact_sales.SalesOrderDetailID',
          'fact_sales.SalesAmount', 'fact_sales.Cost', 'fact_sales.Margin', 'fact_sales.OrderQty'

$parts = @{}
$parts['definition.pbism'] = '{ "version": "4.0", "settings": {} }'
$parts['definition/database.tmdl'] = "database`n${TAB}compatibilityLevel: 1604`n"
$parts['definition/model.tmdl'] = (@(
    'model Model', "${TAB}culture: es-ES", "${TAB}defaultPowerBIDataSourceVersion: powerBI_V3",
    "${TAB}sourceQueryCulture: es-ES", '') + ($tables.Keys | ForEach-Object { "ref table $_" }) + '') -join "`n"
$parts['definition/expressions.tmdl'] = @(
    "expression 'DirectLake - Medallion' =",
    "${TAB}${TAB}let",
    "${TAB}${TAB}${TAB}Source = AzureStorage.DataLake(""https://onelake.dfs.fabric.microsoft.com/$($ws.id)/$($lh.id)"", [HierarchicalNavigation=true])",
    "${TAB}${TAB}in",
    "${TAB}${TAB}${TAB}Source", '') -join "`n"

foreach ($t in $tables.Keys) {
    $l = @("table $t", '')
    foreach ($m in $measures[$t]) {
        $l += "${TAB}measure '$($m[0])' = $($m[1])", "${TAB}${TAB}formatString: $($m[2])", ''
    }
    foreach ($c in $tables[$t]) {
        $l += "${TAB}column $($c[0])", "${TAB}${TAB}dataType: $($c[1])"
        if ($c.Count -gt 2) { $l += "${TAB}${TAB}formatString: $($c[2])" }
        if ("$t.$($c[0])" -in $hidden) { $l += "${TAB}${TAB}isHidden" }
        $l += "${TAB}${TAB}summarizeBy: none", "${TAB}${TAB}sourceColumn: $($c[0])", ''
    }
    $l += "${TAB}partition $t = entity", "${TAB}${TAB}mode: directLake", "${TAB}${TAB}source",
          "${TAB}${TAB}${TAB}entityName: $t", "${TAB}${TAB}${TAB}schemaName: gold",
          "${TAB}${TAB}${TAB}expressionSource: 'DirectLake - Medallion'", ''
    $parts["definition/tables/$t.tmdl"] = $l -join "`n"
}
$parts['definition/relationships.tmdl'] = @(
    'relationship fact_sales_customer', "${TAB}fromColumn: fact_sales.CustomerID", "${TAB}toColumn: dim_customer.CustomerID", '',
    'relationship fact_sales_product',  "${TAB}fromColumn: fact_sales.ProductID",  "${TAB}toColumn: dim_product.ProductID", '') -join "`n"

$definition = @{ parts = @($parts.GetEnumerator() | ForEach-Object {
    @{ path = $_.Key; payloadType = 'InlineBase64'; payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_.Value)) } }) }

# ---------- Crear o actualizar ----------
# Operación larga (202 + Location). az rest no expone el header, así que se usa Invoke-WebRequest
# para poder leer el error real (por ejemplo, errores de parseo del TMDL).
function Invoke-FabricLro([string] $Path, $Body) {
    $tok = Invoke-Az account get-access-token --resource $F --query accessToken -o tsv
    $h = @{ Authorization = "Bearer $tok" }
    $json = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 20))
    $resp = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$F/v1/$Path" -Headers $h -ContentType 'application/json' -Body $json
    if ($resp.StatusCode -ne 202) { return }
    do {
        Start-Sleep -Seconds 3
        $op = Invoke-RestMethod -Uri $resp.Headers['Location'] -Headers $h
    } while ($op.status -in 'NotStarted', 'Running')
    if ($op.status -ne 'Succeeded') { throw "Operación $($op.status): $($op.error.message)" }
}

$sm = (Get-Fabric "workspaces/$($ws.id)/semanticModels").value | Where-Object { $_.displayName -eq $ModelName }
if ($sm) {
    Invoke-FabricLro "workspaces/$($ws.id)/semanticModels/$($sm.id)/updateDefinition" @{ definition = $definition }
    Write-Host "Modelo actualizado: $($sm.id)"
} else {
    Invoke-FabricLro "workspaces/$($ws.id)/semanticModels" @{ displayName = $ModelName; definition = $definition }
    $sm = (Get-Fabric "workspaces/$($ws.id)/semanticModels").value | Where-Object { $_.displayName -eq $ModelName }
    Write-Host "Modelo creado: $($sm.id)"
}

# ---------- Reframing y validación ----------
$pbi = "https://api.powerbi.com/v1.0/myorg/groups/$($ws.id)/datasets/$($sm.id)"
Send-Rest post "$pbi/refreshes" $PB @{ type = 'full' } | Out-Null
do {
    Start-Sleep -Seconds 5
    $r = (Invoke-Az rest --method get --url "$pbi/refreshes?`$top=1" --resource $PB -o json | Out-String | ConvertFrom-Json).value[0]
} while ($r.status -eq 'Unknown')
if ($r.status -ne 'Completed') { throw "Refresh $($r.status): $($r.serviceExceptionJson)" }
Write-Host "Reframing completado" -ForegroundColor Green

$dax = 'EVALUATE SUMMARIZECOLUMNS(dim_product[ParentCategory], "Ventas", [Ventas], "Margen %", [Margen %])'
$res = Send-Rest post "$pbi/executeQueries" $PB @{ queries = @(@{ query = $dax }) }
$res.results[0].tables[0].rows | Format-Table -AutoSize
Write-Host "Modelo: https://app.fabric.microsoft.com/groups/$($ws.id)/datasets/$($sm.id)" -ForegroundColor Green
