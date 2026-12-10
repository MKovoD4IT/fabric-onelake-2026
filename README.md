# Del transaccional y el DW tradicional a OneLake

Material de la charla **"Del transaccional y el DW tradicional a OneLake: un solo lago para todo"** sobre Microsoft Fabric OneLake (nivel 200, 60 minutos).

## Demos

| # | Demo | Duración | Guion |
| --- | --- | --- | --- |
| 1 | Mirroring desde dos fuentes: Azure SQL Database (AdventureWorksLT) y SQL Server 2022 en una VM (AdventureWorks2022) | 10 min | [demos/01-mirroring/demo](demos/01-mirroring/demo/README.md) |
| 2 | Seguridad que viaja con el dato: OneLake security con RLS y CLS, en T-SQL y en Spark | 8 min | [demos/02-security](demos/02-security/README.md) |
| 3 | Medallion de punta a punta: shortcut, Materialized Lake Views, Direct Lake y reporte | 12 min | [demos/03-medallion](demos/03-medallion/README.md) |

Cada guion tiene el checklist de "antes de subir al escenario", los tiempos medidos y las trampas encontradas.

```text
Azure SQL (AdventureWorksLT) ──change feed──┐
                                            ├─► Mirrors en OneLake ──► Demo 2: rol RLS/CLS (T-SQL, Spark por shortcut)
SQL Server 2022 (VM) ──CDC + gateway────────┘         │
                                                      └─► Lakehouse Medallion: bronze (shortcut) ► silver ► gold (MLV)
                                                                                   └─► Modelo Direct Lake ► Reporte
```

## Requisitos

- Windows PowerShell 5.1 (o PowerShell 7), [az CLI](https://learn.microsoft.com/cli/azure/) con sesión iniciada en el
  tenant de Fabric y [go-sqlcmd](https://learn.microsoft.com/sql/tools/sqlcmd/go-sqlcmd-utility).
- Una suscripción de Azure y permisos de administrador de Fabric en el tenant.
- Las fuentes, la capacidad y el tenant de Fabric en el mismo tenant de Entra (requisito de Mirroring).

Los secretos **no** están en el repo: los scripts los generan y los leen de `%USERPROFILE%\.fabric-onelake\`.
Los nombres de recursos (resource groups, servidor, VM, capacidad) son los del entorno de la charla y se cambian por
parámetro.

## Montaje desde cero

El orden importa: cada demo usa lo que deja la anterior.

| Paso | Qué | Cómo |
| --- | --- | --- |
| 1 | Capacidad Fabric (F4) y workspace *OneLake 2026 - Demos* | `infra/fabric/deploy-fabric-capacity.ps1` |
| 2 | Azure SQL Database con AdventureWorksLT | `demos/01-mirroring/azure-sql/deploy-azure-sql.ps1 -Location centralus -ResourceGroup rg-dev-centus-mk -ServerName sql-onelake-demo-30249` |
| 3 | Mirror de Azure SQL (identidad del workspace, conversión de alias types, conexión, mirror) | `demos/01-mirroring/azure-sql/create-mirror-azure-sql.ps1` |
| 4 | VM con SQL Server 2022 Developer (requiere la VNet `vmsqldev01-vnet` existente en el resource group) | `demos/01-mirroring/sql-server-vm/deploy-sql2022-vm.ps1` |
| 5 | AdventureWorks2022, CDC y login de Fabric en la VM | `demos/01-mirroring/sql-server-vm/setup-sql2022-demo.ps1` |
| 6 | Alias types convertidos en AdventureWorks2022 | `demos/01-mirroring/sql-server-vm/invoke-sql-on-vm.ps1 -SqlFile demos/01-mirroring/sql/convert-alias-types.sql` |
| 7 | On-premises data gateway en la VM | **Manual** (RDP + instalador; requiere iniciar sesión en Fabric) |
| 8 | Mirror de SQL Server (`AdventureWorks2022_SQLServer`) por el gateway | **Manual** en el portal (login `fabric_login`) |
| 9 | Usuario de prueba de Entra, Viewer en *OneLake 2026 - Demos* | **Manual**; credenciales en `%USERPROFILE%\.fabric-onelake\analista-demo.txt` |
| 10 | SQL analytics endpoint del mirror de Azure SQL en modo *User's identity* | **Manual** en el portal (irreversible) |
| 11 | Rol de OneLake security `VentasLinda` (y quitar `DefaultReader`) | `demos/02-security/setup-onelake-role.ps1` |
| 12 | Workspace del analista: Lakehouse con shortcuts, Spark 1.3, Starter Pool de 1 nodo, notebook | `demos/02-security/setup-analyst-workspace.ps1` |
| 13 | Lakehouse `Medallion`: bronze por shortcut y MLV de silver y gold | `demos/03-medallion/setup-medallion.ps1 -Run` |
| 14 | Modelo semántico Direct Lake *Ventas Medallion* | `demos/03-medallion/setup-semantic-model.ps1` |
| 15 | Reporte *Medallion_Report* | `demos/03-medallion/report-definition.ps1` |

Los scripts son idempotentes: se pueden volver a correr para reparar o para ver el estado. La excepción es
`deploy-azure-sql.ps1` sin `-ServerName`: genera un nombre al azar y crea otro servidor. El nombre del servidor
también figura en `create-mirror-azure-sql.ps1`, `measure-latency.ps1` y los `.sql` de las demos; en otro entorno
hay que cambiarlo en todos (igual que el host del SQL endpoint en `measure-latency.ps1` y `03-lago.sql`).

## Día a día

| Cuándo | Comando |
| --- | --- |
| Empezar a trabajar o ensayar | `az vm start -g rg-dev-centus-mk -n vmsql22dev01` y `infra/fabric/capacity-control.ps1 -Action Resume` (reinicia los mirrors) |
| Terminar | `infra/fabric/capacity-control.ps1 -Action Suspend` y `az vm deallocate -g rg-dev-centus-mk -n vmsql22dev01` |
| Día del evento | Opcional: `infra/fabric/capacity-control.ps1 -Action Scale -Sku F8`; después volver a F4 |

Costos: la capacidad F4 cobra ~USD 0,72/h mientras está activa, aunque nadie la use. La VM se apaga sola a las 22:00.
Azure SQL es serverless y se pausa sola sin conexiones.

## Estructura

```text
infra/fabric/            capacidad Fabric: alta, pausa/reanudación, escalado
demos/01-mirroring/      fuentes (Azure SQL, VM), mirrors, SQL de la demo y medición de latencia
demos/02-security/       rol de OneLake security, workspace del analista, consultas y notebook
demos/03-medallion/      Lakehouse Medallion, notebook de MLV, modelo Direct Lake, reporte (PBIR)
```

Autor: Mariano Kovo
