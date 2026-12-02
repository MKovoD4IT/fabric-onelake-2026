# Validación de Mirroring: AdventureWorks2022 en SQL Server 2022 (VM)

Resultado de `../sql/validate-mirroring-eligibility.sql` sobre AdventureWorks2022 (OLTP completo),
restaurada en la VM con SQL Server 2022 Developer, 2026-11-11. Contrastado con el mirror real el 2026-12-02 (ver abajo).

CDC quedó habilitado en la base y en las 71 tablas, con los jobs `cdc.AdventureWorks2022_capture` y
`cdc.AdventureWorks2022_cleanup`. Como CDC ya está configurado, `fabric_login` solo tiene CONNECT SQL y
CONNECT/SELECT en la base: **no necesita sysadmin**.

## Tablas

71 tablas, todas con PK.

| Veredicto | Tablas |
| --- | --- |
| Completa | 55 |
| Parcial (faltan columnas) | 14 |
| No se espeja | 2: `Production.Document` y `Production.ProductDocument` |

Las dos tablas excluidas tienen la PK sobre `DocumentNode`, de tipo **hierarchyid**: una tabla cuya clave
usa un tipo no soportado no se puede espejar.

## Qué no llega al lago (slide)

| Motivo | Columnas |
| --- | --- |
| **xml** (8) | dbo.DatabaseLog.XmlEvent · HumanResources.JobCandidate.Resume · Person.Person.AdditionalContactInfo, Demographics · Production.Illustration.Diagram · Production.ProductModel.CatalogDescription, Instructions · Sales.Store.Demographics |
| **Calculadas** (10) | HumanResources.Employee.OrganizationLevel · Production.Document.DocumentLevel · Production.WorkOrder.StockedQty · Purchasing.PurchaseOrderDetail.LineTotal, StockedQty · Purchasing.PurchaseOrderHeader.TotalDue · Sales.Customer.AccountNumber · Sales.SalesOrderDetail.LineTotal · Sales.SalesOrderHeader.SalesOrderNumber, TotalDue |
| **geography** (1) | Person.Address.SpatialLocation |
| **hierarchyid en la PK** | Production.Document y Production.ProductDocument completas |

## Advertencias

- **hierarchyid fuera de la PK:** `HumanResources.Employee.OrganizationNode`. La documentación no lo lista como columna no soportada; confirmar en el mirror.
- **Pérdida de precisión:** `HumanResources.Shift.StartTime` y `EndTime` son `time(7)`; Delta guarda 6 dígitos.
- **Truncamiento a 1 MB:** dbo.DatabaseLog.TSQL, Production.Document.DocumentSummary y Document, Production.ProductPhoto.ThumbNailPhoto y LargePhoto.
- **Alias types:** Fabric no espeja columnas con alias types; desaparecen sin error (confirmado en el mirror
  de AdventureWorksLT, ver `../azure-sql/validacion-adventureworkslt.md`). Ya convertidas, ver abajo.

## Conversión de alias types (2026-11-30)

Antes de crear el mirror se corrió `../sql/convert-alias-types.sql` en la VM:

    ./invoke-sql-on-vm.ps1 -SqlFile ..\sql\convert-alias-types.sql

42 columnas de tabla en 28 tablas pasaron a su tipo base (`Name` → nvarchar(50), `Flag`/`NameStyle` → bit,
`Phone` → nvarchar(25), `AccountNumber` → nvarchar(15), `OrderNumber` → nvarchar(25)), entre ellas
`Person.Person.FirstName/LastName`, `Production.Product.Name`, `Sales.Store.Name` y `Sales.SalesTerritory.Name`.

Verificado después: 0 alias types en tablas y vistas; las 71 capture instances de CDC recreadas (net changes,
mismo índice) y los 2 jobs de CDC intactos; las 2 vistas indexadas y los 18 índices sobre `Name` recreados.
Se perdió el historial de cambios capturado antes de la conversión (no había mirror todavía).

Si se reconstruye la VM: correr la conversión después de `setup-sql2022-demo.ps1` y antes de crear el mirror.

## Contraste con el mirror real (2026-12-02)

Mirror `AdventureWorks2022_SQLServer` creado desde el portal (gateway `gw-vmsql22dev01` en la VM,
login `fabric_login`). 69 tablas en `Replicating`; las 2 con hierarchyid en la PK no aparecen, como se esperaba.
Comparación de columnas de tabla entre la base y el SQL analytics endpoint: **486 en origen, 459 en el lago**.

**Faltan 27, todas previstas:**

| Motivo | Columnas |
| --- | --- |
| Tablas excluidas (hierarchyid en la PK) | Production.Document (15) y Production.ProductDocument (3) |
| Calculadas (8) | HumanResources.Employee.OrganizationLevel · Production.WorkOrder.StockedQty · Purchasing.PurchaseOrderDetail.LineTotal, StockedQty · Purchasing.PurchaseOrderHeader.TotalDue · Sales.Customer.AccountNumber · Sales.SalesOrderDetail.LineTotal · Sales.SalesOrderHeader.SalesOrderNumber, TotalDue |
| geography (1) | Person.Address.SpatialLocation |

(La predicción contaba 10 calculadas; `Production.Document.DocumentLevel` queda adentro de la tabla excluida.)

**Diferencias con la predicción — llegan, pero como texto:**

| Origen | En el lago | Ejemplo |
| --- | --- | --- |
| xml (8 columnas) | varchar con el XML completo | `Person.Person.Demographics`: 19.972 de 19.972 filas con valor |
| hierarchyid fuera de la PK | varchar con la ruta | `HumanResources.Employee.OrganizationNode`: `/1/`, `/1/1/` (el NULL del CEO también es NULL en origen) |
| time(7) | datetime2 anclado al 1970-01-01 | `HumanResources.Shift.StartTime`: `1970-01-01 07:00:00.000000` |

Ojo para la slide: en Azure SQL el xml (`SalesLT.ProductModel.CatalogDescription`) **no** llegó; en SQL Server 2022
vía CDC + gateway sí llega como texto. Mismo tipo, distinto comportamiento según el mecanismo.

**Conversiones de tipo** (columnas): datetime → datetime2 (104) · nvarchar → varchar (74) · money → decimal (33) ·
uniqueidentifier → varchar (28) · nchar → varchar (20) · tinyint → smallint (12) · xml → varchar (8) ·
smallmoney → decimal (4) · time → datetime2 (2) · hierarchyid → varchar (1). Los acentos llegan bien (`Sánchez`).

Las columnas que eran alias types (ver arriba) llegan todas.

## Comparación con AdventureWorksLT (Azure SQL)

| | AdventureWorksLT | AdventureWorks2022 |
| --- | --- | --- |
| Tablas | 12 | 71 |
| No se espejan | 0 | 2 (hierarchyid en la PK) |
| Parciales (real) | 3 | 8 |
| Columnas que no llegan (real) | 4 (xml + 3 calculadas) | 9 (8 calculadas + geography) |
| xml | No llega | Llega como varchar |
| Mecanismo | Change feed nativo de Azure SQL | CDC + on-premises data gateway |
