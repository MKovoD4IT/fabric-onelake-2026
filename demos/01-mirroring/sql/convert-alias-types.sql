/*
    Convierte las columnas con alias types (Name, Phone, Flag, AccountNumber...) a su tipo base.

    Por qué: el mirroring de Fabric NO espeja columnas con alias types. No da error: la tabla
    queda en Replicating y la columna simplemente no existe en el lago (confirmado 2026-11-30,
    ver ../azure-sql/validacion-adventureworkslt.md). En AdventureWorks eso deja afuera nombres
    de clientes, productos y categorías.

    Qué hace (en una transacción, salvo CDC):
      - Calcula el tipo base de cada columna, conservando largo, precisión, collation y NULL/NOT NULL.
      - Guarda, borra y vuelve a crear lo que bloquea ALTER COLUMN:
          índices y constraints PK/UNIQUE sobre esas columnas, defaults, checks,
          estadísticas (no se recrean: se regeneran solas), vistas WITH SCHEMABINDING y sus índices.
      - CDC (SQL Server 2022): deshabilita las capture instances de las tablas afectadas y las
        vuelve a crear con el mismo nombre, rol, net changes e índice. Se pierde el historial de
        cambios ya capturado de esas tablas (correr ANTES de crear el mirror).
      - Refresca la metadata de las vistas no schema-bound que usan esas tablas.
    No se conservan: extended properties (MS_Description) de los índices y vistas recreados,
    fill factor, compresión ni filegroup de los índices (en AdventureWorks son los default).

    Aborta sin tocar nada si encuentra algo que no maneja: foreign keys, columnas calculadas o
    full-text sobre esas columnas, defaults/rules ligados con sp_bindefault/sp_bindrule,
    índices columnstore, o una base con mirroring de Azure SQL activo (detener el mirror antes).

    Idempotente: si no quedan columnas con alias types no hace nada.

      sqlcmd -S <servidor> -d <base> --authentication-method ActiveDirectoryDefault -b -i convert-alias-types.sql
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
-- Requeridas para recrear vistas indexadas e índices filtrados
SET ANSI_NULLS, QUOTED_IDENTIFIER, ANSI_PADDING, ANSI_WARNINGS, CONCAT_NULL_YIELDS_NULL, ARITHABORT ON;
SET NUMERIC_ROUNDABORT OFF;

------------------------------------------------------------------------------------------------
-- 1. Columnas a convertir
------------------------------------------------------------------------------------------------
DROP TABLE IF EXISTS #cols;
SELECT c.object_id, c.column_id, s.name AS sch, t.name AS tbl, c.name AS col, ut.name AS alias_type,
       c.default_object_id, c.rule_object_id,
       bt.name
       + CASE
           WHEN bt.name IN ('varchar', 'char', 'varbinary', 'binary')
               THEN '(' + IIF(c.max_length = -1, 'max', CAST(c.max_length AS varchar(10))) + ')'
           WHEN bt.name IN ('nvarchar', 'nchar')
               THEN '(' + IIF(c.max_length = -1, 'max', CAST(c.max_length / 2 AS varchar(10))) + ')'
           WHEN bt.name IN ('decimal', 'numeric')
               THEN '(' + CAST(c.precision AS varchar(3)) + ',' + CAST(c.scale AS varchar(3)) + ')'
           WHEN bt.name IN ('datetime2', 'time', 'datetimeoffset')
               THEN '(' + CAST(c.scale AS varchar(3)) + ')'
           ELSE ''
         END
       + ISNULL(' COLLATE ' + c.collation_name, '')
       + IIF(c.is_nullable = 1, ' NULL', ' NOT NULL') AS new_def
INTO #cols
FROM sys.columns c
JOIN sys.tables  t  ON t.object_id = c.object_id AND t.is_ms_shipped = 0
JOIN sys.schemas s  ON s.schema_id = t.schema_id AND s.name <> 'cdc'
JOIN sys.types   ut ON ut.user_type_id = c.user_type_id
                   AND ut.is_user_defined = 1 AND ut.is_table_type = 0 AND ut.is_assembly_type = 0
JOIN sys.types   bt ON bt.user_type_id = ut.system_type_id;

IF NOT EXISTS (SELECT 1 FROM #cols)
BEGIN
    PRINT 'No hay columnas con alias types. Nada para hacer.';
    RETURN;
END;

DECLARE @msg nvarchar(4000) = CONCAT('Columnas a convertir: ', (SELECT COUNT(*) FROM #cols),
             ' en ', (SELECT COUNT(DISTINCT object_id) FROM #cols), ' tablas.');
PRINT @msg;

------------------------------------------------------------------------------------------------
-- 2. Bloqueantes no soportados
------------------------------------------------------------------------------------------------
IF EXISTS (SELECT 1 FROM sys.databases WHERE database_id = DB_ID() AND is_change_feed_enabled = 1)
    THROW 50001, 'La base tiene mirroring activo (change feed). Detener el mirror antes de convertir.', 1;

IF EXISTS (SELECT 1 FROM sys.foreign_key_columns f
           JOIN #cols k ON (k.object_id = f.parent_object_id AND k.column_id = f.parent_column_id)
                        OR (k.object_id = f.referenced_object_id AND k.column_id = f.referenced_column_id))
    THROW 50002, 'Hay foreign keys sobre columnas con alias types: no soportado.', 1;

IF EXISTS (SELECT 1 FROM sys.sql_expression_dependencies d
           JOIN #cols k ON k.object_id = d.referenced_id AND k.column_id = d.referenced_minor_id
           WHERE d.referencing_id = k.object_id AND d.referencing_minor_id > 0)
    THROW 50003, 'Hay columnas calculadas que usan columnas con alias types: no soportado.', 1;

IF EXISTS (SELECT 1 FROM sys.fulltext_index_columns f
           JOIN #cols k ON k.object_id = f.object_id AND k.column_id = f.column_id)
    THROW 50004, 'Hay índices full-text sobre columnas con alias types: no soportado.', 1;

IF EXISTS (SELECT 1 FROM #cols k
           WHERE k.rule_object_id <> 0
              OR EXISTS (SELECT 1 FROM sys.objects o
                         WHERE o.object_id = k.default_object_id AND o.parent_object_id = 0))
    THROW 50005, 'Hay defaults o rules ligados con sp_bindefault/sp_bindrule: no soportado.', 1;

IF EXISTS (SELECT 1 FROM sys.indexes i WHERE i.type IN (5, 6)
           AND i.object_id IN (SELECT object_id FROM #cols))
    THROW 50006, 'Hay índices columnstore en tablas afectadas: no soportado.', 1;

------------------------------------------------------------------------------------------------
-- 3. Objetos dependientes a recrear
------------------------------------------------------------------------------------------------
-- Vistas/funciones WITH SCHEMABINDING que referencian las columnas
DROP TABLE IF EXISTS #mods;
SELECT DISTINCT o.object_id, SCHEMA_NAME(o.schema_id) AS sch, o.name, o.type, m.definition
INTO #mods
FROM sys.sql_expression_dependencies d
JOIN #cols k            ON k.object_id = d.referenced_id AND k.column_id = d.referenced_minor_id
JOIN sys.objects o      ON o.object_id = d.referencing_id
JOIN sys.sql_modules m  ON m.object_id = o.object_id AND m.is_schema_bound = 1;

IF EXISTS (SELECT 1 FROM sys.sql_expression_dependencies d
           JOIN sys.sql_modules m ON m.object_id = d.referencing_id AND m.is_schema_bound = 1
           WHERE d.referenced_id IN (SELECT object_id FROM #mods)
             AND d.referencing_id NOT IN (SELECT object_id FROM #mods))
    THROW 50007, 'Hay objetos schema-bound anidados sobre las vistas afectadas: no soportado.', 1;

-- Índices sobre las columnas (en tablas) y todos los índices de las vistas a recrear
DROP TABLE IF EXISTS #idx;
SELECT i.object_id, i.index_id, SCHEMA_NAME(o.schema_id) AS sch, o.name AS obj, i.name AS idx,
       i.type_desc, i.is_unique, i.is_primary_key, i.is_unique_constraint, i.filter_definition,
       IIF(o.type = 'U', 0, 1) AS on_module,
       STUFF((SELECT ',' + QUOTENAME(c.name) + IIF(ic.is_descending_key = 1, ' DESC', '')
              FROM sys.index_columns ic
              JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
              ORDER BY ic.key_ordinal
              FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS keys,
       STUFF((SELECT ',' + QUOTENAME(c.name)
              FROM sys.index_columns ic
              JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
              ORDER BY ic.index_column_id
              FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, '') AS incl
INTO #idx
FROM sys.indexes i
JOIN sys.objects o ON o.object_id = i.object_id
WHERE i.type IN (1, 2)
  AND (   i.object_id IN (SELECT object_id FROM #mods)
       OR EXISTS (SELECT 1 FROM sys.index_columns ic
                  JOIN #cols k ON k.object_id = ic.object_id AND k.column_id = ic.column_id
                  WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id));

-- Defaults
DROP TABLE IF EXISTS #defs;
SELECT dc.name, k.sch, k.tbl, k.col, dc.definition
INTO #defs
FROM sys.default_constraints dc
JOIN #cols k ON k.object_id = dc.parent_object_id AND k.column_id = dc.parent_column_id;

-- Checks (de columna o de tabla) que usan las columnas
DROP TABLE IF EXISTS #checks;
SELECT DISTINCT cc.name, k.sch, k.tbl, cc.definition, cc.is_not_trusted, cc.is_disabled
INTO #checks
FROM sys.check_constraints cc
JOIN #cols k ON k.object_id = cc.parent_object_id
WHERE cc.parent_column_id = k.column_id
   OR EXISTS (SELECT 1 FROM sys.sql_expression_dependencies d
              WHERE d.referencing_id = cc.object_id
                AND d.referenced_id = k.object_id AND d.referenced_minor_id = k.column_id);

-- Estadísticas que no vienen de un índice
DROP TABLE IF EXISTS #stats;
SELECT DISTINCT st.name, k.sch, k.tbl
INTO #stats
FROM sys.stats st
JOIN sys.stats_columns sc ON sc.object_id = st.object_id AND sc.stats_id = st.stats_id
JOIN #cols k ON k.object_id = sc.object_id AND k.column_id = sc.column_id
WHERE st.auto_created = 1 OR st.user_created = 1;

-- Capture instances de CDC (solo SQL Server con CDC habilitado)
DROP TABLE IF EXISTS #cdc;
CREATE TABLE #cdc (sch sysname, tbl sysname, capture_instance sysname, role_name sysname NULL,
                   supports_net_changes bit, index_name sysname NULL);
IF EXISTS (SELECT 1 FROM sys.databases WHERE database_id = DB_ID() AND is_cdc_enabled = 1)
    EXEC (N'INSERT INTO #cdc
            SELECT DISTINCT k.sch, k.tbl, ct.capture_instance, ct.role_name, ct.supports_net_changes, ct.index_name
            FROM cdc.change_tables ct
            JOIN #cols k ON k.object_id = ct.source_object_id;');

SET @msg = CONCAT('A recrear: ', (SELECT COUNT(*) FROM #idx), ' índices, ',
             (SELECT COUNT(*) FROM #defs), ' defaults, ', (SELECT COUNT(*) FROM #checks), ' checks, ',
             (SELECT COUNT(*) FROM #mods), ' vistas/funciones schema-bound, ',
             (SELECT COUNT(*) FROM #cdc), ' capture instances de CDC. ',
             (SELECT COUNT(*) FROM #stats), ' estadísticas se borran.');
PRINT @msg;

------------------------------------------------------------------------------------------------
-- 4. Ejecución
------------------------------------------------------------------------------------------------
DECLARE @sql nvarchar(max), @cdc_enable nvarchar(max);

-- Script para recrear las capture instances (se usa al final, o si algo falla)
SET @cdc_enable = (SELECT STRING_AGG(CAST(
                N'EXEC sys.sp_cdc_enable_table @source_schema = N' + QUOTENAME(sch, '''')
                + N', @source_name = N' + QUOTENAME(tbl, '''')
                + N', @capture_instance = N' + QUOTENAME(capture_instance, '''')
                + N', @role_name = ' + ISNULL(N'N' + QUOTENAME(role_name, ''''), N'NULL')
                + N', @supports_net_changes = ' + CAST(supports_net_changes AS nvarchar(1))
                + ISNULL(N', @index_name = N' + QUOTENAME(index_name, ''''), N'') + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM #cdc);

-- CDC fuera de la transacción
SET @sql = (SELECT STRING_AGG(CAST(
                N'EXEC sys.sp_cdc_disable_table @source_schema = N' + QUOTENAME(sch, '''')
                + N', @source_name = N' + QUOTENAME(tbl, '''')
                + N', @capture_instance = N' + QUOTENAME(capture_instance, '''') + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM #cdc);
IF @sql IS NOT NULL EXEC (@sql);

BEGIN TRY
BEGIN TRANSACTION;

-- Vistas schema-bound (se llevan sus índices)
SET @sql = (SELECT STRING_AGG(CAST(
                CASE type WHEN 'V' THEN N'DROP VIEW ' ELSE N'DROP FUNCTION ' END
                + QUOTENAME(sch) + N'.' + QUOTENAME(name) + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM #mods);
IF @sql IS NOT NULL EXEC (@sql);

-- Índices de tabla: no clustered primero
SET @sql = (SELECT STRING_AGG(CAST(
                CASE WHEN is_primary_key = 1 OR is_unique_constraint = 1
                     THEN N'ALTER TABLE ' + QUOTENAME(sch) + N'.' + QUOTENAME(obj) + N' DROP CONSTRAINT ' + QUOTENAME(idx) + N';'
                     ELSE N'DROP INDEX ' + QUOTENAME(idx) + N' ON ' + QUOTENAME(sch) + N'.' + QUOTENAME(obj) + N';'
                END AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10)) WITHIN GROUP (ORDER BY index_id DESC)
            FROM #idx WHERE on_module = 0);
IF @sql IS NOT NULL EXEC (@sql);

SET @sql = (SELECT STRING_AGG(CAST(N'ALTER TABLE ' + QUOTENAME(sch) + N'.' + QUOTENAME(tbl)
                + N' DROP CONSTRAINT ' + QUOTENAME(name) + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM (SELECT name, sch, tbl FROM #defs UNION ALL SELECT name, sch, tbl FROM #checks) x);
IF @sql IS NOT NULL EXEC (@sql);

SET @sql = (SELECT STRING_AGG(CAST(N'DROP STATISTICS ' + QUOTENAME(sch) + N'.' + QUOTENAME(tbl)
                + N'.' + QUOTENAME(name) + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM #stats);
IF @sql IS NOT NULL EXEC (@sql);

-- La conversión
SET @sql = (SELECT STRING_AGG(CAST(N'ALTER TABLE ' + QUOTENAME(sch) + N'.' + QUOTENAME(tbl)
                + N' ALTER COLUMN ' + QUOTENAME(col) + N' ' + new_def + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM #cols);
EXEC (@sql);

-- Recrear checks y defaults
SET @sql = (SELECT STRING_AGG(CAST(N'ALTER TABLE ' + QUOTENAME(sch) + N'.' + QUOTENAME(tbl)
                + IIF(is_not_trusted = 1, N' WITH NOCHECK', N' WITH CHECK')
                + N' ADD CONSTRAINT ' + QUOTENAME(name) + N' CHECK ' + definition + N';'
                + IIF(is_disabled = 1, N' ALTER TABLE ' + QUOTENAME(sch) + N'.' + QUOTENAME(tbl)
                      + N' NOCHECK CONSTRAINT ' + QUOTENAME(name) + N';', N'') AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM #checks);
IF @sql IS NOT NULL EXEC (@sql);

SET @sql = (SELECT STRING_AGG(CAST(N'ALTER TABLE ' + QUOTENAME(sch) + N'.' + QUOTENAME(tbl)
                + N' ADD CONSTRAINT ' + QUOTENAME(name) + N' DEFAULT ' + definition
                + N' FOR ' + QUOTENAME(col) + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM #defs);
IF @sql IS NOT NULL EXEC (@sql);

-- Índices de tabla: clustered primero
SET @sql = (SELECT STRING_AGG(CAST(
                CASE WHEN is_primary_key = 1 OR is_unique_constraint = 1
                     THEN N'ALTER TABLE ' + QUOTENAME(sch) + N'.' + QUOTENAME(obj) + N' ADD CONSTRAINT ' + QUOTENAME(idx)
                          + IIF(is_primary_key = 1, N' PRIMARY KEY ', N' UNIQUE ') + type_desc + N' (' + keys + N');'
                     ELSE N'CREATE ' + IIF(is_unique = 1, N'UNIQUE ', N'') + type_desc + N' INDEX ' + QUOTENAME(idx)
                          + N' ON ' + QUOTENAME(sch) + N'.' + QUOTENAME(obj) + N' (' + keys + N')'
                          + ISNULL(N' INCLUDE (' + incl + N')', N'') + ISNULL(N' WHERE ' + filter_definition, N'') + N';'
                END AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10)) WITHIN GROUP (ORDER BY index_id)
            FROM #idx WHERE on_module = 0);
IF @sql IS NOT NULL EXEC (@sql);

-- Vistas schema-bound (CREATE VIEW tiene que ir solo en su batch) y sus índices
DECLARE @def nvarchar(max);
DECLARE m CURSOR LOCAL FAST_FORWARD FOR SELECT definition FROM #mods ORDER BY object_id;
OPEN m;
FETCH NEXT FROM m INTO @def;
WHILE @@FETCH_STATUS = 0
BEGIN
    EXEC (@def);
    FETCH NEXT FROM m INTO @def;
END;
CLOSE m; DEALLOCATE m;

SET @sql = (SELECT STRING_AGG(CAST(N'CREATE ' + IIF(is_unique = 1, N'UNIQUE ', N'') + type_desc + N' INDEX ' + QUOTENAME(idx)
                + N' ON ' + QUOTENAME(sch) + N'.' + QUOTENAME(obj) + N' (' + keys + N')'
                + ISNULL(N' INCLUDE (' + incl + N')', N'') + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10)) WITHIN GROUP (ORDER BY index_id)
            FROM #idx WHERE on_module = 1);
IF @sql IS NOT NULL EXEC (@sql);

COMMIT;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    -- La transacción no incluye CDC: restaurar las capture instances deshabilitadas
    IF @cdc_enable IS NOT NULL EXEC (@cdc_enable);
    THROW;
END CATCH;

-- Vistas comunes que usan las tablas: refrescar metadata
SET @sql = (SELECT STRING_AGG(CAST(N'EXEC sys.sp_refreshview N' + QUOTENAME(QUOTENAME(SCHEMA_NAME(o.schema_id)) + N'.' + QUOTENAME(o.name), '''') + N';' AS nvarchar(max)) COLLATE DATABASE_DEFAULT, CHAR(10))
            FROM sys.objects o
            JOIN sys.sql_modules sm ON sm.object_id = o.object_id AND sm.is_schema_bound = 0
            WHERE o.type = 'V'
              AND EXISTS (SELECT 1 FROM sys.sql_expression_dependencies d
                          WHERE d.referencing_id = o.object_id AND d.referenced_id IN (SELECT object_id FROM #cols)));
IF @sql IS NOT NULL EXEC (@sql);

-- CDC: volver a crear las capture instances
IF @cdc_enable IS NOT NULL EXEC (@cdc_enable);

SELECT k.sch + '.' + k.tbl AS tabla, k.col AS columna, k.alias_type AS alias_anterior,
       TYPE_NAME(c.user_type_id) AS tipo_nuevo, c.max_length, c.is_nullable
FROM #cols k
JOIN sys.columns c ON c.object_id = k.object_id AND c.column_id = k.column_id
ORDER BY 1, 2;
