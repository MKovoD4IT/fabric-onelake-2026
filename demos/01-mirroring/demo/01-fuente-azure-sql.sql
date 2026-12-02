/*
    Demo 1 · Fuente 1: Azure SQL Database (AdventureWorksLT)
    Servidor: sql-onelake-demo-30249.database.windows.net · Base: AdventureWorksLT · Entra ID

    Ejecutar por bloques. Después de cada bloque, ir a 03-lago.sql y ver el cambio llegar.
    Al final de la demo, correr el bloque RESET.
*/

-- 1) UPDATE: subir 10% el precio de un producto que existe en las dos fuentes
UPDATE SalesLT.Product
SET    ListPrice    = ListPrice * 1.10,
       ModifiedDate = SYSUTCDATETIME()
WHERE  ProductID = 680;   -- HL Road Frame - Black, 58

SELECT ProductID, Name, ListPrice, ModifiedDate FROM SalesLT.Product WHERE ProductID = 680;


-- 2) INSERT: un cliente nuevo
INSERT SalesLT.Customer (Title, FirstName, LastName, CompanyName, EmailAddress, PasswordHash, PasswordSalt, ModifiedDate)
VALUES (N'Sr.', N'Ada', N'Lovelace', N'OneLake 2026 Demo', N'ada@example.com', 'x', 'x', SYSUTCDATETIME());

SELECT CustomerID, FirstName, LastName, CompanyName, ModifiedDate
FROM   SalesLT.Customer WHERE CompanyName = N'OneLake 2026 Demo';


-- 3) DELETE: borrar el cliente. Vivía solo en su propio Parquet de 1 fila, así que en el _delta_log
--    aparece como "remove" de ese archivo. (El UPDATE del bloque 1, en cambio, dejó un deletion vector
--    sobre el archivo original de 295 filas.)
DELETE SalesLT.Customer WHERE CompanyName = N'OneLake 2026 Demo';


-- RESET (después de la demo): precio original y sin clientes de demo
UPDATE SalesLT.Product SET ListPrice = 1431.50, ModifiedDate = SYSUTCDATETIME() WHERE ProductID = 680;
DELETE SalesLT.Customer WHERE CompanyName = N'OneLake 2026 Demo';
