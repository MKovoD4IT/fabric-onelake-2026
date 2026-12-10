# Demo 1 · Mirroring desde dos fuentes (10 min)

**Mensaje:** el ETL nocturno que copiaba el OLTP al staging lo reemplaza una réplica que mantiene la
plataforma. Dos motores, dos mecanismos, un solo lago, una sola consulta.

## Antes de subir al escenario (T-30 min)

| Paso | Comando |
| --- | --- |
| Encender la VM | `az vm start -g rg-dev-centus-mk -n vmsql22dev01` |
| Reanudar la capacidad (reinicia los mirrors: al pausar la capacidad quedan en `Paused` y no vuelven solos) | `../../../infra/fabric/capacity-control.ps1 -Action Resume` |
| Mirror de Azure SQL corriendo (si se detuvo) | `../azure-sql/create-mirror-azure-sql.ps1` |
| Despertar Azure SQL (la base serverless se pausa sola) y comprobar el mirror | `./measure-latency.ps1 -Source AzureSql` |
| Estado de partida | RESET de `01-fuente-azure-sql.sql` y `02-reset-sql-server.sql` |

Ventanas abiertas: el editor SQL con `01`, `02` y `03`; el portal de Fabric en el workspace
**OneLake 2026 - Demos**; OneLake File Explorer en la carpeta del mirror de Azure SQL (ver abajo);
una terminal PowerShell en esta carpeta.

## Guion

El cambio en SQL Server tarda **2 a 5 minutos** en llegar al lago (CDC + gateway); el de Azure SQL, ~30 s.
Por eso el cambio en SQL Server se lanza **primero** y se consulta al final.

| Min | Qué se hace | Qué se dice |
| --- | --- | --- |
| 0–1 | `03-lago.sql`, consulta **A**: el producto 680 en las dos fuentes, mismo precio. | "Una base viene de Azure SQL, la otra de un SQL Server 2022 en una VM. Las consulto con un solo T-SQL." |
| 1–2 | Terminal 1: `../sql-server-vm/invoke-sql-on-vm.ps1 -SqlFile .\02-fuente-sql-server.sql` (UPDATE −10% e INSERT). Dejarlo corriendo. | "Bajo el precio en el SQL Server de la VM. Este camino es el lento; lo dejamos viajar y volvemos." |
| 2–4 | Portal: el workspace con los dos mirrored databases. Abrir uno: tablas, estado *Replicating*, filas replicadas. | "Ninguno de estos dos es un pipeline. No hay ETL, no hay staging, no hay job a las 2 AM." |
| 4–6 | `01-fuente-azure-sql.sql`, bloques 1 y 2 (UPDATE +10% e INSERT). Terminal 2: `./refresh-endpoint.ps1 -Mirror AdventureWorksLT_AzureSQL -Table SalesLT.Product`. Después **A** y **B**. | Azure SQL: change feed nativo, la base escribe directo en la landing zone de OneLake. El script muestra cuándo llegó el commit al lago. |
| 6–8 | OneLake File Explorer: `Product/_delta_log`, el JSON del UPDATE (ver abajo). | "El log de transacciones del lago": el UPDATE no reescribió las 295 filas. |
| 8–9 | Terminal 2: `./refresh-endpoint.ps1 -Mirror AdventureWorks2022_SQLServer -Table Production.Product`. Después **A**, **B** y **C**: los dos precios ya divergen. | SQL Server 2016–2022: CDC lee el log, el gateway lo sube a OneLake. En 2025, change feed como Azure SQL. |
| 9–10 | Slide "qué no llega al lago" y consulta **D** (tipos). | Alias types, xml, calculadas, geography; y que el mismo tipo se comporta distinto según el mecanismo. |

Si sobra tiempo: `01`, bloque 3 (DELETE del cliente) y el nuevo JSON en `Customer/_delta_log`. El cliente nuevo vivía
solo en su propio Parquet: el DELETE simplemente lo saca del log (`remove`). Si no, se cuenta sin mostrarlo.

Plan B: video grabado de la demo completa (latencia del mirror o red del evento).

## Latencia medida

Medido el 2026-12-02, capacidad F2, desde el commit en la fuente:

| Tramo | Azure SQL | SQL Server 2022 (CDC + gateway) |
| --- | --- | --- |
| Commit Delta en OneLake | 11–39 s | 2–5 min |
| Visible en el SQL analytics endpoint, **sin** forzar sync | 32 s a 4 min | 2 a 5 min |
| Visible en el SQL analytics endpoint, **con** `refresh-endpoint.ps1` | **21–31 s** | lo que tarde el commit + ~10 s |

Dos esperas distintas:

1. **El mirroring** (fuente → Delta en OneLake). En Azure SQL es rápido y estable. En SQL Server 2022 depende
   de CDC y del gateway y varía mucho entre corridas; no hay forma de acelerarlo desde Fabric.
2. **La sincronización de metadata del SQL analytics endpoint** (Delta → visible en T-SQL). Sin intervención
   suma 1,5–2,5 min. `refresh-endpoint.ps1` llama a `refreshMetadata` apenas llega el commit y la elimina.
   Spark lee el Delta directamente y no tiene esta segunda espera (Direct Lake tiene la suya: el reframing
   del modelo semántico; se ve en la Demo 3).

Para ensayar: `./measure-latency.ps1` mide el camino completo **sin** forzar sync (el peor caso).

## El `_delta_log` en OneLake File Explorer

Ruta: `OneLake - <tenant>` › `OneLake 2026 - Demos` › `AdventureWorksLT_AzureSQL.MountedRelationalDatabase` ›
`Tables` › `SalesLT` › `Product` (o `Customer`).

Contenido de la carpeta de la tabla:

- `part-00000-….zstd.parquet`: los datos (Parquet comprimido con zstd).
- `_delta_log/000…N.json`: un archivo por commit. Es lo que leen todos los motores (T-SQL, Spark, Direct Lake).
- `metadata/` y `_index_bin/`: internos del mirroring.

Commits reales de `SalesLT.Customer` (2026-12-02):

| Commit | Operación | Qué contiene |
| --- | --- | --- |
| `…0.json` | Write | `protocol` (Delta con deletion vectors) y `metaData` (schema de 15 columnas, retención 7 días) |
| `…1.json` | ReplaceTable | Carga inicial: `add` de un Parquet con las 847 filas |
| `…2.json`, `…3.json` | Merge | Sincronizaciones sin cambios |
| `…4.json` | Merge | Un INSERT: `add` de **otro** Parquet con 1 fila; el original no se toca |
| `…5.json`, `…6.json` | VacuumStart / VacuumEnd | Mantenimiento automático del mirror |

Cada DELETE de esas filas de prueba fue un `remove` de su archivo de 1 fila: no hace falta deletion vector
si se borra todo lo que el archivo contenía.

**El UPDATE del producto 680** (`SalesLT.Product`, probado el 2026-12-02) es el caso para mostrar. Un solo commit
(`Merge`) con tres acciones:

```text
remove  part-00000-a1485f8f-….parquet                          ← el archivo original (295 filas)…
add     part-00000-a1485f8f-….parquet  deletionVector: {"cardinality": 1, …}   ← …vuelve, con 1 fila marcada
add     part-00000-e6a380c3-….parquet  stats: {"numRecords": 1, …}             ← la versión nueva de la fila
```

Para mostrar: en el JSON, señalar que el `path` del `remove` y del primer `add` es **el mismo archivo**,
el `"cardinality": 1` del deletion vector, y el `"numRecords":1` del archivo nuevo. Mensaje: en el lago no
hay UPDATE in place; hay archivos inmutables y un log que dice cuáles valen y qué filas ignorar.
Después de cada sincronización el mirror corre `VacuumStart` / `VacuumEnd`.
