/*
    Demo 1 · El lago: SQL analytics endpoint del workspace "OneLake 2026 - Demos"
    Servidor: xifpq246xi2uhf27aa2swxbth4-bkz77icg47burfxbxsujdchzxq.datawarehouse.fabric.microsoft.com
    Base: AdventureWorksLT_AzureSQL (cualquiera de los dos mirrors sirve: están en el mismo endpoint)

    Mensaje: dos motores de origen distintos, dos mecanismos de replicación distintos,
    un solo lago y una sola consulta T-SQL.
*/

-- A) El mismo producto en las dos fuentes, en una sola consulta (nombres de 3 partes)
--    Antes de la demo: 1431.50 en ambas. Después: +10% en Azure SQL, -10% en SQL Server.
SELECT 'Azure SQL Database' AS fuente, p.ProductID, p.Name, p.ListPrice, p.ModifiedDate
FROM   AdventureWorksLT_AzureSQL.SalesLT.Product AS p
WHERE  p.ProductID = 680
UNION ALL
SELECT 'SQL Server 2022 (VM)', p.ProductID, p.Name, p.ListPrice, p.ModifiedDate
FROM   AdventureWorks2022_SQLServer.Production.Product AS p
WHERE  p.ProductID = 680;


-- B) Las filas nuevas
SELECT CustomerID, FirstName, LastName, CompanyName, ModifiedDate
FROM   AdventureWorksLT_AzureSQL.SalesLT.Customer
WHERE  CompanyName = 'OneLake 2026 Demo';

SELECT DepartmentID, Name, GroupName, ModifiedDate
FROM   AdventureWorks2022_SQLServer.HumanResources.Department
WHERE  Name = 'OneLake 2026 Demo';


-- C) Cuánto tardó: diferencia entre el commit en origen (ModifiedDate, UTC) y ahora
SELECT 'Azure SQL Database' AS fuente,
       DATEDIFF(SECOND, MAX(ModifiedDate), SYSUTCDATETIME()) AS segundos_desde_el_cambio
FROM   AdventureWorksLT_AzureSQL.SalesLT.Product WHERE ProductID = 680
UNION ALL
SELECT 'SQL Server 2022 (VM)', DATEDIFF(SECOND, MAX(ModifiedDate), SYSUTCDATETIME())
FROM   AdventureWorks2022_SQLServer.Production.Product WHERE ProductID = 680;


-- D) Qué cambió en los tipos (para la slide "qué no llega al lago")
SELECT TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, DATA_TYPE
FROM   AdventureWorks2022_SQLServer.INFORMATION_SCHEMA.COLUMNS
WHERE  TABLE_SCHEMA = 'Person' AND TABLE_NAME = 'Person'
ORDER BY ORDINAL_POSITION;
