/*
    Principal con permisos mínimos para que Fabric espeje la base Azure SQL.
    https://learn.microsoft.com/fabric/mirroring/azure-sql-database-tutorial#database-principal-for-fabric

    El servidor se crea con autenticación solo Entra, así que se usa la
    identidad del workspace de Fabric (Workspace identity) en lugar de un login SQL.
    Su nombre en Entra es el nombre del workspace. La crea
    ../azure-sql/create-mirror-azure-sql.ps1 (o Workspace settings > Workspace identity).

    Usuario contenido en la base: una sola conexión, sin login en master.
    Conectarse a la base a espejar como admin de Entra del servidor:

      sqlcmd -S <servidor>.database.windows.net -d AdventureWorksLT `
             --authentication-method ActiveDirectoryDefault `
             -v WorkspaceIdentityName="OneLake 2026 - Demos" -i fabric-principal-azure-sql.sql

    Idempotente.
*/
SET NOCOUNT ON;

IF DATABASE_PRINCIPAL_ID(N'$(WorkspaceIdentityName)') IS NULL
    CREATE USER [$(WorkspaceIdentityName)] FROM EXTERNAL PROVIDER;

GRANT SELECT,
      ALTER ANY EXTERNAL MIRROR,
      VIEW DATABASE PERFORMANCE STATE,
      VIEW DATABASE SECURITY STATE
   TO [$(WorkspaceIdentityName)];

SELECT dp.name, dp.type_desc, pe.permission_name
FROM sys.database_principals dp
JOIN sys.database_permissions pe ON pe.grantee_principal_id = dp.principal_id
WHERE dp.name = N'$(WorkspaceIdentityName)'
ORDER BY pe.permission_name;
