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

# # Demo 2 · La misma tabla, desde Spark
#
# `SalesLT.Customer` es un **shortcut** al mirror de Azure SQL (otro workspace). El shortcut no copia
# datos ni permisos: OneLake aplica el rol del origen al usuario que lee.
#
# Mismas consultas que `02-security/sql/consultas.sql` en el SQL analytics endpoint.

# CELL ********************

# Quién soy
spark.sql("SELECT current_user() AS usuario").show(truncate=False)

# CELL ********************

# Cuántos clientes veo (admin: 847; analista con el rol VentasLinda: 71)
spark.sql("SELECT COUNT(*) AS clientes FROM SalesLT.Customer").show()

# CELL ********************

# Qué columnas veo (el analista no ve EmailAddress, Phone, PasswordHash ni PasswordSalt)
df = spark.read.table("SalesLT.Customer")
print(df.columns)

# CELL ********************

# Por vendedor (el analista solo ve los de linda3)
spark.sql("""
    SELECT SalesPerson, COUNT(*) AS clientes
    FROM SalesLT.Customer
    GROUP BY SalesPerson
    ORDER BY clientes DESC
""").show(truncate=False)

# CELL ********************

display(df.limit(10))

# CELL ********************

# La ruta directa no esquiva la seguridad: para el analista, leer los Parquet sin pasar por la tabla falla
try:
    spark.read.format("delta").load("Tables/SalesLT/Customer").count()
    print("Lectura por ruta permitida (usuario sin restricciones)")
except Exception as e:
    # La primera línea es genérica ("An error occurred while calling oNNNN.load"); el motivo está en
    # la causa más profunda de la excepción Java.
    causes = [l.strip() for l in str(e).splitlines() if l.strip().startswith(("Caused by", "org.", "java.", ": "))]
    print("Bloqueado. El acceso por ruta no pasa por la tabla, así que OneLake lo rechaza.")
    print("Motivo:", (causes[-1] if causes else str(e).splitlines()[0])[:400])
