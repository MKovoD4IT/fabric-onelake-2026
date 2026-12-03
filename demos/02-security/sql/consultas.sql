-- Demo 2 · Seguridad que viaja con el dato
-- SQL analytics endpoint del mirror AdventureWorksLT_AzureSQL (modo "User's identity").
-- Correr igual como admin y como analista.demo: mismas consultas, distinto resultado.

-- 1. Quién soy
SELECT SUSER_SNAME() AS usuario;

-- 2. Cuántos clientes veo (admin: 847; analista con el rol VentasLinda: 71)
--    COUNT(CustomerID), no COUNT(*): con CLS, COUNT(*) exige permiso sobre todas las columnas
--    y el analista recibe Msg 230 (igual que con GRANT por columnas en SQL Server).
SELECT COUNT(CustomerID) AS clientes FROM SalesLT.Customer;

-- 3. Por vendedor (RLS: el analista solo ve linda3)
SELECT SalesPerson, COUNT(CustomerID) AS clientes
FROM SalesLT.Customer
GROUP BY SalesPerson
ORDER BY clientes DESC;

-- 4. Columnas sin restricción: funciona para los dos
SELECT TOP (10) CustomerID, FirstName, LastName, CompanyName, SalesPerson
FROM SalesLT.Customer
ORDER BY CustomerID;

-- 5. CLS: el analista recibe un error al pedir EmailAddress o Phone
SELECT TOP (10) CustomerID, FirstName, LastName, EmailAddress, Phone
FROM SalesLT.Customer
ORDER BY CustomerID;

-- 6. Una tabla fuera del rol: el analista no la ve
SELECT COUNT(*) AS pedidos FROM SalesLT.SalesOrderHeader;

-- 7. Una tabla del rol sin RLS ni CLS: la ven los dos completa (295 productos)
SELECT COUNT(*) AS productos FROM SalesLT.Product;
