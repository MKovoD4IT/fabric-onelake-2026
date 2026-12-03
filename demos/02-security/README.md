# Demo 2 · Seguridad que viaja con el dato (8 min)

**Mensaje:** en el mundo tradicional la seguridad se define una vez por motor (permisos SQL, roles de
SSAS, ACL de archivos). En OneLake se define una vez sobre el dato y la aplican T-SQL y Spark, incluso
desde otro workspace por shortcut.

## Qué hay armado

| Pieza | Dónde | Script |
| --- | --- | --- |
| Rol de OneLake security `VentasLinda` | Mirror `AdventureWorksLT_AzureSQL` (workspace *OneLake 2026 - Demos*) | `setup-onelake-role.ps1` |
| Usuario de prueba `analista.demo@Data4IT.onmicrosoft.com` | Entra ID; Viewer en *OneLake 2026 - Demos* | (creado a mano; credenciales en `%USERPROFILE%\.fabric-onelake\analista-demo.txt`) |
| Workspace del analista, Lakehouse `Analista` con shortcuts a `SalesLT.Customer` y `SalesLT.Product`, notebook `Demo2_Spark` | *OneLake 2026 - Analista* | `setup-analyst-workspace.ps1` |
| Consultas T-SQL | SQL analytics endpoint del mirror | `sql/consultas.sql` |

El rol `VentasLinda`:

| Tabla | Filas (RLS) | Columnas (CLS) |
| --- | --- | --- |
| `SalesLT.Customer` | `SalesPerson = 'adventure-works\linda3'`: 71 de 847 | Sin `EmailAddress`, `Phone`, `PasswordHash`, `PasswordSalt` |
| `SalesLT.Product` | Todas (295) | Todas |
| Cualquier otra | No la ve | — |

Configuración que la demo necesita (ya aplicada, ver "Trampas"):

- SQL analytics endpoint del mirror en modo **User's identity** (*Security* › *Data access mode settings*).
- Sin el rol `DefaultReader` en el mirror (respaldo en `default-reader.backup.json`).
- Capacidad **F4** como mínimo; Spark runtime **1.3** y Starter Pool de **1 nodo** en el workspace del analista.

## Antes de subir al escenario (T-30 min)

| Paso | Cómo |
| --- | --- |
| Capacidad activa (F4) | `../../infra/fabric/capacity-control.ps1 -Action Resume` |
| Despertar Azure SQL | Ya cubierto por el checklist de la Demo 1 |
| Ventana InPrivate con la sesión del analista (MFA ya registrado) | app.fabric.microsoft.com |
| Ventana InPrivate: SQL endpoint del mirror con `consultas.sql` cargado | |
| Ventana InPrivate: notebook `Demo2_Spark` **con la sesión de Spark ya iniciada** (correr la celda 2, "Quién soy") | La sesión tarda 1–2 min en arrancar y vence a los 20 min sin uso |
| Ventana normal (admin): el mismo SQL endpoint con `consultas.sql` | |

## Guion

| Min | Qué se hace | Qué se dice |
| --- | --- | --- |
| 0–1 | Portal (admin): mirror › *Manage OneLake security* › rol `VentasLinda`: tablas, regla de filas, columnas ocultas, miembro. | "El rol vive en el dato, no en el motor. Lo defino una sola vez." |
| 1–3 | Admin: `consultas.sql` 1 a 5. 847 clientes, 9 vendedores, emails visibles. | El punto de partida: el dueño ve todo. |
| 3–5 | Analista (InPrivate): mismo archivo. 1: quién soy. 2: **71**. 3: solo linda3. 5: **Msg 230** en las columnas ocultas. 6: `SalesOrderHeader` no existe para él. | "Misma consulta, mismo endpoint, otro resultado. No hay `CREATE SECURITY POLICY` ni `GRANT` por columna." |
| 5–7 | Analista: notebook `Demo2_Spark`, otro workspace, la tabla es un shortcut. Celdas 3 a 6: 71 clientes, columnas sin email ni teléfono, solo linda3. | "Otro motor, otro workspace, y la regla se aplica igual: viaja con el dato." |
| 7–8 | Celda 7: lectura por ruta (`load("Tables/...")`) **bloqueada**. | "No hay atajo: leer los Parquet sin pasar por la tabla también está cerrado." |

Plan B: video grabado de la demo completa.

## Trampas (para la slide y para contar)

1. **`DefaultReader` anula el rol.** Los mirrors nacen con `DefaultReader` (`Path: *`) para quien tenga ReadAll. Los
   roles se combinan por **unión**: con `DefaultReader` presente el analista veía las 847 filas con emails y la
   RLS/CLS no se notaba. Hay que quitarlo (o sacar de él a los usuarios restringidos).
2. **Modo del endpoint.** En *Delegated identity* (el modo por defecto) el endpoint lee con la identidad del dueño y
   los roles de OneLake se ignoran. En *User's identity* los `GRANT`/`REVOKE` de SQL sobre tablas dejan de aplicar
   (sí los de vistas y procedimientos). El cambio no se puede deshacer.
3. **`COUNT(*)` con CLS falla** (Msg 230): exige permiso sobre todas las columnas, igual que con `GRANT` por columnas
   en SQL Server. Usar `COUNT(<columna permitida>)`. Lo mismo para `SELECT *` en reportes y vistas. En Spark no
   pasa: las columnas ocultas directamente no existen para el usuario.
4. **Spark con RLS/CLS consume capacidad extra.** Cada consulta filtrada levanta un contexto de sistema
   (`SparkSecurityControl` en Monitoring) además de la sesión del notebook. En F2 no entra; en F4 con el Starter
   Pool por defecto (3 nodos = todo el límite de Spark) tampoco: `OneSecurityContextAllocationException` /
   `CapacityLimitExceeded (430)`. Solución: F4 y Starter Pool de 1 nodo en el workspace del analista.
5. **Runtime 1.3.** Los workspaces nuevos vienen con runtime 2.0; OneLake security en Spark pide 1.3.
6. **Una regla de filas y una de columnas sobre la misma tabla van en el mismo rol.** Si un usuario está en dos
   roles, uno con RLS y otro con columnas distintas para esa tabla, OneLake no lo soporta.
7. **Latencia de los cambios de rol:** ~5 min. Membresía por grupo: hasta 1 h (por eso el usuario va asignado directo).
8. **Los Admin, Member y Contributor del workspace no quedan filtrados.** El analista es Viewer en el workspace
   del mirror; en su propio workspace es Contributor, pero el shortcut aplica el rol del origen.

## Errores y qué significan

| Error | Causa |
| --- | --- |
| Analista ve todo (847, con emails) | `DefaultReader` en el mirror, o endpoint en *Delegated identity* |
| Msg 230 *SELECT permission was denied on the column* | CLS: la consulta pide una columna oculta (o `COUNT(*)` / `SELECT *`) |
| `Py4JJavaError ... awaitResult` sin más detalle | Runtime 2.0: pasar a 1.3 |
| `OneSecurityContextAllocationException` + `CapacityLimitExceeded (430)` | No hay vCores para el contexto de sistema: F4 + Starter Pool de 1 nodo |
| `AADSTS50079` al conectar como analista desde scripts | El tenant exige MFA; el analista solo entra por el navegador |
