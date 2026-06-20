/* =============================================================================
   CARD #12 — Meta-programación: SQL que escribe SQL desde el catálogo
   =============================================================================
   Nivel: 400 | Demo: ~7 min | Fuente: patrón de un EDW de producción
                (generadores sobre INFORMATION_SCHEMA)

   La idea grande: el ESQUEMA de tu base es data. INFORMATION_SCHEMA es una
   tabla que podés consultar, y con STRING_AGG armás el SQL que ibas a escribir
   a mano para 50 tablas. En el EDW que auditamos, esto generaba el LoadHash de
   la card #1, el JOIN ON del SCD2, y CREATE SYNONYM masivos — todo leyendo el
   catálogo, sin escribir una columna a mano y sin desincronizarse nunca.

   Cierra el círculo de la serie: la card #1 nos enseñó CÓMO se ve un buen
   LoadHash; esta lo ESCRIBE solo, para cualquier tabla.

   Incluye:
     A. El catálogo es data: INFORMATION_SCHEMA como tabla consultable
     B. El problema: el LoadHash a mano para N tablas (y la desincronización)
     C. El truco: un generador del LoadHash (excluye PK, identity, control;
        normaliza strings — la lección de la card #1, automatizada)
     D. Segundo generador: el JOIN ON desde la PK real (PK multi-columna)
     E. Ejecutar lo generado con sp_executesql + generar para TODO el catálogo
     F. Trampa 1: QUOTENAME siempre. Trampa 2: el orden importa (y el truncado
        de STRING_AGG a 8000)

   Fabric: ✅  INFORMATION_SCHEMA, STRING_AGG, QUOTENAME y sp_executesql corren
               igual en Fabric Warehouse: el generador viaja tal cual. (Ojo: el
               catálogo de Fabric expone menos objetos — no hay índices ni
               particiones que generar, y algunas DMVs de SQL Server no están —
               pero el patrón catálogo -> STRING_AGG -> ejecutar es idéntico.)

   Requisitos: SQL Server 2017+ (STRING_AGG). Todo es lectura del catálogo +
               PRINT del SQL generado; lo único que EJECUTA (sección E) son
               SELECTs de conteo. No modifica nada. Repetible.
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. EL CATÁLOGO ES DATA — el esquema es una tabla que podés consultar
   ============================================================================= */

SELECT TOP (8) TABLE_SCHEMA, TABLE_NAME, Columnas = COUNT(*)
FROM INFORMATION_SCHEMA.COLUMNS
GROUP BY TABLE_SCHEMA, TABLE_NAME
ORDER BY Columnas DESC;
GO
-- ^ Cada columna de cada tabla es una FILA acá. Si es data, la podés agregar,
--   filtrar y concatenar para armar SQL. Eso es toda la meta-programación.

/* =============================================================================
   B. EL PROBLEMA — el LoadHash a mano, multiplicado por N tablas
      La card #1 dejó claro cómo se ve un buen LoadHash: CONCAT_WS con
      separador, UPPER/TRIM en los strings, PK y columnas de control afuera.
      Ahora multiplicalo por 50 dimensiones. Y cuando alguien agrega una
      columna, hay que acordarse de tocar las 50. Spoiler de la card #1:
      nadie se acuerda, y el hash queda desincronizado del catálogo.
   ============================================================================= */

-- (no hay query acá: el problema es el trabajo manual repetido y su drift)

/* =============================================================================
   C. EL TRUCO — un generador del LoadHash, leyendo el catálogo
      Regla: al hash entran las columnas de NEGOCIO. Quedan AFUERA la PK, las
      columnas IDENTITY (subrogadas) y las de control (LoadHash, DimStart,
      DimEnd, Deleted). Los strings se normalizan (UPPER + TRIM): card #1.
   ============================================================================= */

DECLARE @Schema SYSNAME = 'dim', @Table SYSNAME = 'Productores';
DECLARE @ObjId  INT     = OBJECT_ID(QUOTENAME(@Schema) + '.' + QUOTENAME(@Table));

-- columnas de control que NUNCA entran al hash (la "lista negra" del generador)
DECLARE @Control TABLE (Col SYSNAME PRIMARY KEY);
INSERT INTO @Control VALUES ('LoadHash'), ('DimStart'), ('DimEnd'), ('Deleted');

DECLARE @Hash NVARCHAR(MAX);

SELECT @Hash =
    'HASHBYTES(''SHA2_256'', CONCAT_WS(''|'',' + CHAR(13) +
    STRING_AGG(
        CONVERT(NVARCHAR(MAX),                       -- <- MAX: si no, trunca a 8000
            '    ' +
            CASE WHEN c.DATA_TYPE IN ('char','varchar','nchar','nvarchar','text','ntext')
                 THEN 'UPPER(LTRIM(RTRIM(' + QUOTENAME(c.COLUMN_NAME) + ')))'  -- normaliza
                 ELSE QUOTENAME(c.COLUMN_NAME)                                  -- numérico: tal cual
            END),
        ',' + CHAR(13))
        WITHIN GROUP (ORDER BY c.ORDINAL_POSITION)   -- <- el ORDEN importa (ver F)
    + '))'
FROM INFORMATION_SCHEMA.COLUMNS AS c
WHERE c.TABLE_SCHEMA = @Schema AND c.TABLE_NAME = @Table
  -- fuera la PK:
  AND NOT EXISTS (
      SELECT 1
      FROM INFORMATION_SCHEMA.KEY_COLUMN_USAGE  AS k
      JOIN INFORMATION_SCHEMA.TABLE_CONSTRAINTS AS t
        ON t.CONSTRAINT_NAME   = k.CONSTRAINT_NAME
       AND t.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA
      WHERE t.CONSTRAINT_TYPE = 'PRIMARY KEY'
        AND k.TABLE_SCHEMA = c.TABLE_SCHEMA
        AND k.TABLE_NAME   = c.TABLE_NAME
        AND k.COLUMN_NAME  = c.COLUMN_NAME)
  -- fuera las IDENTITY (subrogadas):
  AND COLUMNPROPERTY(@ObjId, c.COLUMN_NAME, 'IsIdentity') = 0
  -- fuera las columnas de control:
  AND c.COLUMN_NAME NOT IN (SELECT Col FROM @Control);

PRINT '-- LoadHash generado para ' + @Schema + '.' + @Table + ':';
PRINT @Hash;
GO
-- ^ Salió exactamente el patrón de la card #1 — separador, UPPER/TRIM en los
--   strings, PK y control afuera — pero NADIE lo escribió a mano. Cambiá @Table
--   por cualquier otra y el generador la lee tal como está HOY en el catálogo.

/* =============================================================================
   D. SEGUNDO GENERADOR — el JOIN ON desde la PK real (el patrón del EDW)
      Un generador del EDW armaba "a.col = b.col AND ..." leyendo la
      PK. Lo replicamos sobre fact.Entregas, cuya PK es de TRES columnas
      (FechaID, ProductorID, Turno): el caso donde escribirlo a mano se equivoca.
   ============================================================================= */

DECLARE @Schema SYSNAME = 'fact', @Table SYSNAME = 'Entregas',
        @A SYSNAME = 'tgt', @B SYSNAME = 'src';

DECLARE @OnClause NVARCHAR(MAX);

SELECT @OnClause = STRING_AGG(
        CONVERT(NVARCHAR(MAX),
            QUOTENAME(@A) + '.' + QUOTENAME(k.COLUMN_NAME) + ' = ' +
            QUOTENAME(@B) + '.' + QUOTENAME(k.COLUMN_NAME)),
        ' AND ')
        WITHIN GROUP (ORDER BY k.ORDINAL_POSITION)
FROM INFORMATION_SCHEMA.KEY_COLUMN_USAGE  AS k
JOIN INFORMATION_SCHEMA.TABLE_CONSTRAINTS AS t
  ON t.CONSTRAINT_NAME   = k.CONSTRAINT_NAME
 AND t.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA
WHERE t.CONSTRAINT_TYPE = 'PRIMARY KEY'
  AND k.TABLE_SCHEMA = @Schema AND k.TABLE_NAME = @Table;

PRINT '-- Predicado de JOIN/MERGE para ' + @Schema + '.' + @Table + ':';
PRINT 'ON ' + @OnClause;
GO
-- ^ "ON tgt.[FechaID] = src.[FechaID] AND tgt.[ProductorID] = src.[ProductorID]
--    AND tgt.[Turno] = src.[Turno]" — la PK completa, en orden, sin olvidar una
--   columna. Si mañana la PK cambia, el generador la sigue; el JOIN escrito a
--   mano se queda viejo y nadie lo nota hasta que el MERGE duplica filas.

/* =============================================================================
   E. EJECUTAR LO GENERADO — sp_executesql + un generador para TODO el catálogo
      Lo generado es texto; se ejecuta con sp_executesql (parametrizable).
      Y el verdadero ahorro de la meta-programación: UN generador, N tablas.
      Acá armamos un script de auditoría de conteos sobre TODAS las tablas base.
   ============================================================================= */

-- 1) Ejecutar el LoadHash generado en C, sobre filas reales (re-generado acá
--    para que la sección corra suelta):
DECLARE @Sql NVARCHAR(MAX), @Hash NVARCHAR(MAX);

SELECT @Hash = 'HASHBYTES(''SHA2_256'', CONCAT_WS(''|'',' +
    STRING_AGG(CONVERT(NVARCHAR(MAX),
        CASE WHEN c.DATA_TYPE LIKE '%char%'
             THEN 'UPPER(LTRIM(RTRIM(' + QUOTENAME(c.COLUMN_NAME) + ')))'
             ELSE QUOTENAME(c.COLUMN_NAME) END), ', ')
        WITHIN GROUP (ORDER BY c.ORDINAL_POSITION) + '))'
FROM INFORMATION_SCHEMA.COLUMNS AS c
WHERE c.TABLE_SCHEMA = 'dim' AND c.TABLE_NAME = 'Productores'
  AND c.COLUMN_NAME NOT IN ('ProductorID','LoadHash','DimStart','DimEnd','Deleted');

SET @Sql = 'SELECT TOP (3) CodigoProductor, LoadHashGenerado = ' + @Hash +
           ' FROM dim.Productores WHERE DimEnd IS NULL;';
PRINT @Sql;
EXEC sys.sp_executesql @Sql;
GO

-- 2) Generar para TODO el catálogo: un conteo por tabla base, unidas con
--    UNION ALL. Esto reemplaza el bloque de "sanity check" escrito a mano del
--    setup — y se actualiza solo cuando agregás una tabla.
DECLARE @Audit NVARCHAR(MAX);

SELECT @Audit = STRING_AGG(
    CONVERT(NVARCHAR(MAX),
        'SELECT ''' + t.TABLE_SCHEMA + '.' + t.TABLE_NAME + ''' AS Tabla, ' +
        'COUNT_BIG(*) AS Filas FROM ' +
        QUOTENAME(t.TABLE_SCHEMA) + '.' + QUOTENAME(t.TABLE_NAME)),
    CHAR(13) + 'UNION ALL' + CHAR(13))
FROM INFORMATION_SCHEMA.TABLES AS t
WHERE t.TABLE_TYPE = 'BASE TABLE';

SET @Audit = @Audit + CHAR(13) + 'ORDER BY Tabla;';
PRINT '-- Script de auditoría generado (primeras líneas):';
PRINT LEFT(@Audit, 600);
EXEC sys.sp_executesql @Audit;
GO
-- ^ Una consulta al catálogo escribió el script de conteo de TODA la base.
--   Agregá una tabla mañana y el mismo generador la incluye, sin tocar nada.

/* =============================================================================
   F. LAS TRAMPAS — lo que separa meta-programación segura de un agujero
   ============================================================================= */

-- TRAMPA 1: QUOTENAME SIEMPRE para identificadores.
-- El catálogo es data confiable, pero un nombre con espacios, un caracter raro
-- o una palabra reservada rompe el SQL generado sin QUOTENAME. Y el día que el
-- "nombre de tabla" venga de un parámetro externo, QUOTENAME es la diferencia
-- entre meta-programación y SQL injection. Comparalo:
SELECT SinQuotename = 'SELECT * FROM ' + 'dim.Order',                 -- 'Order' = reservada -> truena
       ConQuotename = 'SELECT * FROM ' + QUOTENAME('dim') + '.' + QUOTENAME('Order');
GO
-- ^ QUOTENAME envuelve en [corchetes] y escapa los ] internos. Es barato y no
--   negociable: todo identificador que entra a SQL generado va con QUOTENAME.

-- TRAMPA 2: el ORDEN importa — y STRING_AGG no lo garantiza sin WITHIN GROUP.
-- Sin "WITHIN GROUP (ORDER BY ...)", el orden de concatenación es ARBITRARIO.
-- Para un LoadHash eso es fatal: las mismas columnas en otro orden dan OTRO
-- hash. La carga de mañana "detecta" cambios que no existen (la pesadilla de
-- la card #1) o peor, no detecta los que sí. Mismo set, dos órdenes.
-- (Nota: SQL Server NO permite dos STRING_AGG con ORDER BY distintos en el
--  mismo SELECT — "mutually incompatible orderings" —, así que van en consultas
--  separadas. Razón de más para fijar UN orden y no andar mezclando.)
SELECT OrdenPorColumnId = STRING_AGG(CONVERT(NVARCHAR(MAX), COLUMN_NAME), ' | ')
                          WITHIN GROUP (ORDER BY ORDINAL_POSITION)
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = 'dim' AND TABLE_NAME = 'Productores';

SELECT OrdenAlfabetico = STRING_AGG(CONVERT(NVARCHAR(MAX), COLUMN_NAME), ' | ')
                         WITHIN GROUP (ORDER BY COLUMN_NAME)
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = 'dim' AND TABLE_NAME = 'Productores';
GO
-- ^ Dos listas distintas del MISMO set. Elegí UN orden estable (ORDINAL_POSITION)
--   y respetalo siempre, en el generador y en cualquier re-hash. Y el otro
--   detalle ya visto en C: CONVERT(NVARCHAR(MAX), ...) — sin el MAX, STRING_AGG
--   NO trunca callado: aborta con el error 9829 ("aggregation result exceeded
--   the limit of 8000 bytes"). (Distinto de CONCAT_WS de la card #1, que SÍ
--   trunca en silencio: aquel calla, este grita. Los dos se arreglan con MAX.)

/* -----------------------------------------------------------------------------
   Nota histórica: antes de STRING_AGG (SQL 2017), el EDW armaba esto con CTEs
   RECURSIVOS (un nivel por columna, encadenando el predicado) — más verboso y
   con OPTION (MAXRECURSION 0) cuando había muchas columnas. STRING_AGG con
   WITHIN GROUP hace lo mismo en una línea. Si estás en 2016 o anterior, el CTE
   recursivo (o FOR XML PATH) es el camino.
   ----------------------------------------------------------------------------- */

/* =============================================================================
   RESUMEN DE LA CARD
   - El esquema es data: INFORMATION_SCHEMA / sys.* son tablas consultables, y
     STRING_AGG arma el SQL que ibas a escribir a mano para N tablas.
   - Un generador del LoadHash (card #1) lee el catálogo, excluye PK + identity
     + columnas de control y normaliza strings: nunca se desincroniza del esquema.
   - El JOIN ON / MERGE ON se genera desde la PK real: si la PK cambia, el
     predicado la sigue (a mano se queda viejo y el MERGE duplica).
   - Se ejecuta con sp_executesql; un solo generador sirve para todo el catálogo.
   - QUOTENAME SIEMPRE en identificadores (correctitud + anti-injection).
   - El ORDEN importa: WITHIN GROUP (ORDER BY ...) estable, o el hash cambia
     entre corridas. Y CONVERT(NVARCHAR(MAX), ...) o STRING_AGG trunca a 8000.
   - Fabric ✅: el patrón catálogo -> STRING_AGG -> sp_executesql viaja igual.
   ============================================================================= */
