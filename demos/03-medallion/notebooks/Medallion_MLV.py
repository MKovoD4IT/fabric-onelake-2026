# Fabric notebook source

# METADATA ********************

# META {
# META   "kernel_info": {
# META     "name": "synapse_pyspark"
# META   },
# META   "dependencies": {
# META     "lakehouse": {
# META       "default_lakehouse": "{{LAKEHOUSE_ID}}",
# META       "default_lakehouse_name": "{{LAKEHOUSE_NAME}}",
# META       "default_lakehouse_workspace_id": "{{WORKSPACE_ID}}"
# META     }
# META   }
# META }

# MARKDOWN ********************

# # Demo 3 · Medallion con Materialized Lake Views
#
# - **Bronze:** `bronze.*` es un único shortcut al schema `SalesLT` del mirror de Azure SQL. No hay copia.
# - **Silver:** limpieza, joins y reglas de calidad. Recalcula las columnas calculadas que el mirror no trae
#   (`LineTotal`, `SalesOrderNumber`).
# - **Gold:** esquema estrella para el modelo semántico Direct Lake.
#
# Las MLV se definen una vez con SQL; el refresh y el lineage los maneja Fabric
# (Lakehouse › *Materialized lake views* › *Manage*).

# CELL ********************

# MAGIC %%sql
# MAGIC CREATE SCHEMA IF NOT EXISTS silver;
# MAGIC CREATE SCHEMA IF NOT EXISTS gold;

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }

# MARKDOWN ********************

# ## Silver

# CELL ********************

# MAGIC %%sql
# MAGIC -- Clientes con su dirección principal y el vendedor sin el dominio
# MAGIC CREATE OR REPLACE MATERIALIZED LAKE VIEW silver.customer
# MAGIC (
# MAGIC     CONSTRAINT cliente_con_id CHECK (CustomerID IS NOT NULL) ON MISMATCH DROP
# MAGIC )
# MAGIC COMMENT "Clientes conformados: nombre completo, vendedor y dirección principal"
# MAGIC AS
# MAGIC SELECT  c.CustomerID,
# MAGIC         concat_ws(' ', c.FirstName, c.LastName)        AS CustomerName,
# MAGIC         c.CompanyName,
# MAGIC         substring_index(c.SalesPerson, '\\', -1)       AS SalesPerson,
# MAGIC         a.City,
# MAGIC         a.StateProvince,
# MAGIC         a.CountryRegion
# MAGIC FROM bronze.Customer c
# MAGIC LEFT JOIN bronze.CustomerAddress ca
# MAGIC        ON ca.CustomerID = c.CustomerID AND ca.AddressType = 'Main Office'
# MAGIC LEFT JOIN bronze.Address a
# MAGIC        ON a.AddressID = ca.AddressID

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }

# CELL ********************

# MAGIC %%sql
# MAGIC -- Productos con categoría y categoría padre. Regla de calidad: sin precio de lista no entra.
# MAGIC CREATE OR REPLACE MATERIALIZED LAKE VIEW silver.product
# MAGIC (
# MAGIC     CONSTRAINT precio_positivo CHECK (ListPrice > 0) ON MISMATCH DROP
# MAGIC )
# MAGIC COMMENT "Productos con jerarquía de categorías"
# MAGIC AS
# MAGIC SELECT  p.ProductID,
# MAGIC         p.Name                      AS Product,
# MAGIC         p.ProductNumber,
# MAGIC         coalesce(p.Color, 'N/A')    AS Color,
# MAGIC         cat.Name                    AS Category,
# MAGIC         parent.Name                 AS ParentCategory,
# MAGIC         p.ListPrice,
# MAGIC         p.StandardCost
# MAGIC FROM bronze.Product p
# MAGIC LEFT JOIN bronze.ProductCategory cat    ON cat.ProductCategoryID = p.ProductCategoryID
# MAGIC LEFT JOIN bronze.ProductCategory parent ON parent.ProductCategoryID = cat.ParentProductCategoryID

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }

# CELL ********************

# MAGIC %%sql
# MAGIC -- Líneas de pedido. El mirror no trae las columnas calculadas: se recalculan acá.
# MAGIC CREATE OR REPLACE MATERIALIZED LAKE VIEW silver.sales_order_line
# MAGIC (
# MAGIC     CONSTRAINT cantidad_positiva CHECK (OrderQty > 0) ON MISMATCH DROP
# MAGIC )
# MAGIC COMMENT "Líneas de pedido con LineTotal y SalesOrderNumber recalculados"
# MAGIC AS
# MAGIC SELECT  h.SalesOrderID,
# MAGIC         d.SalesOrderDetailID,
# MAGIC         concat('SO', h.SalesOrderID)                                    AS SalesOrderNumber,
# MAGIC         CAST(h.OrderDate AS DATE)                                       AS OrderDate,
# MAGIC         h.CustomerID,
# MAGIC         d.ProductID,
# MAGIC         d.OrderQty,
# MAGIC         d.UnitPrice,
# MAGIC         d.UnitPriceDiscount,
# MAGIC         CAST(d.UnitPrice * (1 - d.UnitPriceDiscount) * d.OrderQty AS DECIMAL(19,4)) AS LineTotal
# MAGIC FROM bronze.SalesOrderHeader h
# MAGIC JOIN bronze.SalesOrderDetail d ON d.SalesOrderID = h.SalesOrderID

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }

# MARKDOWN ********************

# ## Gold (esquema estrella)

# CELL ********************

# MAGIC %%sql
# MAGIC CREATE OR REPLACE MATERIALIZED LAKE VIEW gold.dim_customer
# MAGIC COMMENT "Dimensión cliente"
# MAGIC AS
# MAGIC SELECT CustomerID, CustomerName, CompanyName, SalesPerson, City, StateProvince, CountryRegion
# MAGIC FROM silver.customer

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }

# CELL ********************

# MAGIC %%sql
# MAGIC CREATE OR REPLACE MATERIALIZED LAKE VIEW gold.dim_product
# MAGIC COMMENT "Dimensión producto"
# MAGIC AS
# MAGIC SELECT ProductID, Product, ProductNumber, Color, Category, ParentCategory, ListPrice, StandardCost
# MAGIC FROM silver.product

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }

# CELL ********************

# MAGIC %%sql
# MAGIC -- Hechos de venta con costo y margen
# MAGIC CREATE OR REPLACE MATERIALIZED LAKE VIEW gold.fact_sales
# MAGIC COMMENT "Hechos de venta por línea de pedido"
# MAGIC AS
# MAGIC SELECT  l.SalesOrderID,
# MAGIC         l.SalesOrderDetailID,
# MAGIC         l.SalesOrderNumber,
# MAGIC         l.OrderDate,
# MAGIC         l.CustomerID,
# MAGIC         l.ProductID,
# MAGIC         l.OrderQty,
# MAGIC         l.UnitPrice,
# MAGIC         l.LineTotal                                                       AS SalesAmount,
# MAGIC         CAST(l.OrderQty * p.StandardCost AS DECIMAL(19,4))                AS Cost,
# MAGIC         CAST(l.LineTotal - l.OrderQty * p.StandardCost AS DECIMAL(19,4))  AS Margin
# MAGIC FROM silver.sales_order_line l
# MAGIC LEFT JOIN silver.product p ON p.ProductID = l.ProductID

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }

# MARKDOWN ********************

# ## Comprobación

# CELL ********************

# MAGIC %%sql
# MAGIC SELECT 'silver.customer' AS mlv, COUNT(*) AS filas FROM silver.customer
# MAGIC UNION ALL SELECT 'silver.product', COUNT(*) FROM silver.product
# MAGIC UNION ALL SELECT 'silver.sales_order_line', COUNT(*) FROM silver.sales_order_line
# MAGIC UNION ALL SELECT 'gold.dim_customer', COUNT(*) FROM gold.dim_customer
# MAGIC UNION ALL SELECT 'gold.dim_product', COUNT(*) FROM gold.dim_product
# MAGIC UNION ALL SELECT 'gold.fact_sales', COUNT(*) FROM gold.fact_sales

# METADATA ********************

# META {
# META   "language": "sparksql",
# META   "language_group": "synapse_pyspark"
# META }
