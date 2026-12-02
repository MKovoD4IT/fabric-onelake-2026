/*
    Demo 1 · Fuente 2: SQL Server 2022 en la VM (AdventureWorks2022), mirroring vía CDC + gateway

    El puerto 1433 de la VM no está expuesto: se ejecuta con Run Command desde la notebook,
    como el admin local (sysadmin), sin RDP. Tarda ~30-60 s en volver; usar esa espera para
    explicar el mecanismo (CDC → gateway → OneLake):

      ../sql-server-vm/invoke-sql-on-vm.ps1 -SqlFile .\02-fuente-sql-server.sql

    Por eso este archivo hace todo de una vez (UPDATE + INSERT). RESET va aparte:

      ../sql-server-vm/invoke-sql-on-vm.ps1 -SqlFile .\02-reset-sql-server.sql
*/
SET NOCOUNT ON;

-- UPDATE: mismo producto que en Azure SQL, pero bajando el precio 10%
UPDATE Production.Product
SET    ListPrice    = ListPrice * 0.90,
       ModifiedDate = SYSUTCDATETIME()
WHERE  ProductID = 680;   -- HL Road Frame - Black, 58

-- INSERT: un departamento nuevo
IF NOT EXISTS (SELECT 1 FROM HumanResources.Department WHERE Name = N'OneLake 2026 Demo')
    INSERT HumanResources.Department (Name, GroupName, ModifiedDate)
    VALUES (N'OneLake 2026 Demo', N'Data Platform', SYSUTCDATETIME());

SELECT ProductID, Name, ListPrice, ModifiedDate FROM Production.Product WHERE ProductID = 680;
SELECT DepartmentID, Name, GroupName, ModifiedDate FROM HumanResources.Department WHERE Name = N'OneLake 2026 Demo';
