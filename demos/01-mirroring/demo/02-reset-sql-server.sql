/*
    Demo 1 · RESET de la fuente 2 (SQL Server 2022 en la VM). Correr después de la demo:

      ../sql-server-vm/invoke-sql-on-vm.ps1 -SqlFile .\02-reset-sql-server.sql
*/
SET NOCOUNT ON;

UPDATE Production.Product SET ListPrice = 1431.50, ModifiedDate = SYSUTCDATETIME() WHERE ProductID = 680;
DELETE HumanResources.Department WHERE Name = N'OneLake 2026 Demo';

SELECT ProductID, Name, ListPrice FROM Production.Product WHERE ProductID = 680;
SELECT COUNT(*) AS departamentos_demo FROM HumanResources.Department WHERE Name = N'OneLake 2026 Demo';
