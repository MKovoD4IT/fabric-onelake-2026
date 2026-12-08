# Demo 3 · Medallion de punta a punta (12 min)

**Mensaje:** las capas del DW tradicional (staging, integración, data marts) siguen existiendo; lo que cambia
es que comparten almacenamiento, formato y seguridad. Bronze no copia, silver y gold se definen con SQL
declarativo, y el reporte lee el Delta sin importar.

## Qué hay armado

| Capa | Qué es | Script |
| --- | --- | --- |
| Bronze | Lakehouse `Medallion` (con schemas). El schema `bronze` es **un solo shortcut** al schema `SalesLT` del mirror de Azure SQL: 10 tablas, cero copias | `setup-medallion.ps1` |
| Silver | MLV `silver.customer`, `silver.product`, `silver.sales_order_line`: joins, limpieza, reglas de calidad y recálculo de `LineTotal` / `SalesOrderNumber` (columnas calculadas que el mirror no trae) | `notebooks/Medallion_MLV.py` |
| Gold | MLV `gold.dim_customer`, `gold.dim_product`, `gold.fact_sales` (con costo y margen): esquema estrella | `notebooks/Medallion_MLV.py` |
| Consumo | Modelo semántico **Ventas Medallion**, Direct Lake on OneLake sobre gold. Medidas: Ventas, Costo, Margen, Margen %, Unidades, Pedidos, Productos | `setup-semantic-model.ps1` |
| Reporte | **Medallion_Report** (armado en el portal; definición PBIR en `report/`) | `report-definition.ps1` |

Reglas de calidad (`ON MISMATCH DROP`): `silver.product.precio_positivo` (`ListPrice > 0`),
`silver.sales_order_line.cantidad_positiva` (`OrderQty > 0`), `silver.customer.cliente_con_id`.
Los resultados quedan en `dbo.sys_dq_metrics` del Lakehouse y en el lineage.

Montaje desde cero: `./setup-medallion.ps1 -Run`, `./setup-semantic-model.ps1` y `./report-definition.ps1`.
Si se cambia el reporte en el portal: `./report-definition.ps1 -Export` para guardar la definición en el repo
(el id del modelo queda como marcador `{{SEMANTIC_MODEL_ID}}` y se reemplaza al publicar).

## Antes de subir al escenario (T-30 min)

| Paso | Cómo |
| --- | --- |
| Capacidad activa y mirrors corriendo | `../../infra/fabric/capacity-control.ps1 -Action Resume` (reinicia los mirrors pausados) |
| Estado de partida: precio del 680 en 1431.50, Medallion refrescada | RESET de `demo/01-fuente-error-calidad.sql`, después `./demo/refresh-mlv.ps1 -Reframe` → **Productos 295** |
| Ventanas | Editor SQL con `demo/01-fuente-error-calidad.sql` (Azure SQL); Lakehouse `Medallion` › *Materialized lake views* › *Manage* (lineage); el reporte **Medallion_Report**; el notebook `Medallion_MLV` |

## Guion

| Min | Qué se hace | Qué se dice |
| --- | --- | --- |
| 0–2 | Lakehouse `Medallion`: el schema `bronze` con su ícono de shortcut. Abrir una tabla. | "Bronze no es una copia: es un puntero al mirror. Staging sin ETL." |
| 2–5 | Notebook `Medallion_MLV`: `silver.product` (constraint `precio_positivo`), `silver.sales_order_line` (recalcula `LineTotal`), `gold.fact_sales`. | "Esto es todo el ETL: `CREATE MATERIALIZED LAKE VIEW … AS SELECT`. Las dependencias y el refresh los resuelve Fabric." |
| 5–6 | Lineage (*Manage*): bronze → silver → gold. | El grafo sale de las definiciones; nadie lo dibujó. |
| 6–7 | Reporte: **295 productos**, ventas por categoría. | "Direct Lake: el reporte lee los Parquet de gold, sin importar ni programar refresh." |
| 7–8 | Azure SQL: bloque 1 de `01-fuente-error-calidad.sql` (`ListPrice = 0` en el 680). Terminal: `../01-mirroring/demo/refresh-endpoint.ps1 -Mirror AdventureWorksLT_AzureSQL -Table SalesLT.Product`. | "Alguien carga un precio en cero en el sistema transaccional." En ~20 s está en bronze. |
| 8–11 | Lineage › **Run**. Mientras corre (~3 min, incluye ~1 min de arranque de Spark): explicar *optimal refresh*. Al terminar: `silver.product` con **1 fila descartada** por `precio_positivo`; las MLV sin cambios quedan en *NoRefresh*. | "La regla de calidad vive en la definición: el dato malo no llega a gold." |
| 11–12 | Reporte (refrescar la página): **294 productos**. | "Del UPDATE en el OLTP al reporte, sin un solo pipeline." |

Al terminar: RESET (bloque comentado de `01-fuente-error-calidad.sql`) y `./demo/refresh-mlv.ps1 -Reframe`.

Plan B: `./demo/refresh-mlv.ps1 -Reframe` hace el refresh de las MLV, muestra las métricas de calidad y el
conteo de productos del modelo. Y el video grabado.

## Tiempos medidos (2026-12-08, F4)

| Tramo | Tiempo |
| --- | --- |
| UPDATE en Azure SQL → commit en bronze | 5–20 s |
| Refresh de las MLV (job) | ~3 min (~1 min en cola hasta que arranca Spark) |
| Reframing del modelo Direct Lake | segundos |

Ensayo real: `precio_positivo` descartó 1 de 295 filas; `gold.dim_product` 294; el modelo devolvió
`Productos = 294` y `Ventas = 708.690,15` (el 680 no tiene ventas, el total no cambia). Tras el reset,
el optimal refresh solo reconstruyó `silver.product`, `gold.dim_product` y `gold.fact_sales`; el resto
quedó en *NoRefresh*.

## Para contar

- **Optimal refresh e incremental.** El refresh incremental necesita Change Data Feed en las tablas de origen y
  no se puede activar en un mirror. Igual, Fabric decide por MLV: *NoRefresh* si nada cambió aguas arriba,
  *FullRefresh* si cambió. Con tablas de origen propias (no mirrors) y CDF, los inserts se procesan incrementales.
- **Las MLV no se escriben con DML.** Si hay que cambiar la lógica, `CREATE OR REPLACE`.
- **Lo que el mirror no trae se resuelve en silver:** columnas calculadas (`LineTotal`), tipos (`xml`), y la
  conversión de alias types de la Demo 1.
- **Direct Lake on OneLake respeta OneLake security:** el rol de la Demo 2 aplicaría también a este modelo si se
  definiera sobre el Lakehouse `Medallion`.

## Trampas encontradas al armarla

1. **Los mirrors no vuelven solos** después de pausar y reanudar la capacidad: quedan en `Paused` y el cambio no
   llega a bronze. `capacity-control.ps1 -Action Resume` ahora los reinicia.
2. Las MLV requieren un Lakehouse **con schemas**.
3. Crear un modelo semántico por API es una operación larga: los errores de TMDL solo se ven en el resultado de la
   operación (`setup-semantic-model.ps1` los muestra).
