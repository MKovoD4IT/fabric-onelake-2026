# Validación de Mirroring: AdventureWorksLT en Azure SQL Database

Resultado de `../sql/validate-mirroring-eligibility.sql` sobre el sample AdventureWorksLT
(General Purpose serverless, Gen5 2 vCores), 2026-11-11. Pendiente de contrastar con el mirror real en Fabric.

## Tablas

12 tablas, todas con PK. Ninguna queda afuera del mirror.

| Veredicto | Tablas |
| --- | --- |
| Completa | dbo.BuildVersion, dbo.ErrorLog, SalesLT.Address, Customer, CustomerAddress, Product, ProductCategory, ProductDescription, ProductModelProductDescription |
| Parcial | SalesLT.ProductModel, SalesOrderDetail, SalesOrderHeader |

## Qué no llega al lago (slide)

| Tabla | Columna | Motivo | Cómo se resuelve |
| --- | --- | --- | --- |
| SalesLT.ProductModel | CatalogDescription | xml | Extraer los atributos necesarios en Silver o ignorar |
| SalesLT.SalesOrderDetail | LineTotal | Columna calculada | Recalcular en Silver: `UnitPrice * (1 - UnitPriceDiscount) * OrderQty` |
| SalesLT.SalesOrderHeader | SalesOrderNumber | Columna calculada | Recalcular en Silver: `N'SO' + CONVERT(nvarchar(23), SalesOrderID)` |
| SalesLT.SalesOrderHeader | TotalDue | Columna calculada | Recalcular en Silver: `SubTotal + TaxAmt + Freight` |

## Advertencias

- **Truncamiento a 1 MB:** `SalesLT.Product.ThumbNailPhoto` (varbinary(max)) y `SalesLT.SalesOrderHeader.Comment` (nvarchar(max)). En el sample ningún valor llega a 1 MB.
- ~~Alias types a confirmar en el mirror~~ → confirmado en Fabric: **no se espejan** (ver abajo).

## Contraste con el mirror real (2026-11-30)

Mirror `AdventureWorksLT_AzureSQL` (creado con `create-mirror-azure-sql.ps1`), 12 tablas en
`Replicating`, filas iguales al origen. Comparación de `INFORMATION_SCHEMA.COLUMNS` entre la base
y el SQL analytics endpoint: 109 columnas de tabla en origen, 91 en el lago. Las vistas no se espejan.

**Las columnas con alias types desaparecen en silencio:** la tabla figura `Replicating`, sin error,
pero la columna no existe en el lago. No se convierten a su tipo base.

| Tabla | Columnas que faltan (alias type) |
| --- | --- |
| SalesLT.Address | StateProvince, CountryRegion (`Name`) |
| SalesLT.Customer | FirstName, MiddleName, LastName (`Name`), NameStyle (`NameStyle`), Phone (`Phone`) |
| SalesLT.CustomerAddress | AddressType (`Name`) |
| SalesLT.Product | Name (`Name`) |
| SalesLT.ProductCategory | Name (`Name`) |
| SalesLT.ProductModel | Name (`Name`) |
| SalesLT.SalesOrderHeader | AccountNumber (`AccountNumber`), PurchaseOrderNumber (`OrderNumber`), OnlineOrderFlag (`Flag`) |

Más las 4 previstas: `ProductModel.CatalogDescription` (xml), `SalesOrderDetail.LineTotal`,
`SalesOrderHeader.SalesOrderNumber` y `TotalDue` (calculadas).

**Conversiones de tipo en el lago** (SQL analytics endpoint):

| Origen | Lago |
| --- | --- |
| nvarchar / nchar | varchar (UTF-8) |
| uniqueidentifier | varchar |
| money | decimal |
| datetime | datetime2 |
| tinyint | smallint |

## Solución aplicada: alias types → tipo base

Para que las demos tengan nombres de clientes, productos y regiones, las 14 columnas se convirtieron
a su tipo base en el origen con `../sql/convert-alias-types.sql` (mirror detenido, conversión,
mirror reiniciado con reseed). Se recrearon 6 índices (incluido el de la vista indexada
`vProductAndDescription`), 2 defaults y 2 vistas schema-bound.

Resultado: 109 columnas en origen, 105 en el lago. Solo faltan las 4 previstas (xml y calculadas).

Para la slide: el hallazgo original se cuenta igual ("las columnas con alias types desaparecen
sin error"), con la conversión como la corrección que hubo que hacer en el OLTP.
