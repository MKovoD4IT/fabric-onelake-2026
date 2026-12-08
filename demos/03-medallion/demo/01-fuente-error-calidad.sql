-- Demo 3 · Un error de calidad en la fuente recorre la Medallion
-- Azure SQL Database: sql-onelake-demo-30249 / AdventureWorksLT
--
-- El producto 680 (HL Road Frame - Black, 58) no tiene ventas: el error no toca fact_sales.
-- silver.product tiene CONSTRAINT precio_positivo CHECK (ListPrice > 0) ON MISMATCH DROP.

-- 1. El error: alguien carga el precio en cero
UPDATE SalesLT.Product SET ListPrice = 0 WHERE ProductID = 680;
SELECT ProductID, Name, ListPrice FROM SalesLT.Product WHERE ProductID = 680;

-- Después: mirror -> bronze (refresh-endpoint.ps1 de la Demo 1), Run del lineage,
-- silver.product descarta la fila (1 violación de precio_positivo), dim_product y el reporte pasan a 294.

-- RESET (al terminar o antes de ensayar)
-- UPDATE SalesLT.Product SET ListPrice = 1431.50 WHERE ProductID = 680;
