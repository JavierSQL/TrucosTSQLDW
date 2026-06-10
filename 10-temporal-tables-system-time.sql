/* =============================================================================
   CARD #10 — Temporal tables: el point-in-time que el motor mantiene por vos
   =============================================================================
   Nivel: 300 | Demo: ~5 min | Fuente: Vol. 1 + SQL 2016 docs

   La pregunta de siempre en un DW: "¿cómo se veía este productor el 1 de marzo
   de 2024?" Con SCD2 a mano la respondés con DimStart/DimEnd y un WHERE con
   rango. Con una system-versioned temporal table la respondés con tres
   palabras — FOR SYSTEM_TIME AS OF — y la historia la escribió el motor solo,
   en cada UPDATE, sin que tu ETL toque una sola fila de versionado.

   La mesa ya está puesta: dim.ProductoresTemporal es temporal (PERIOD +
   SYSTEM_VERSIONING ON), con dim.ProductoresTemporal_Hist como historia
   retro-fechada desde el setup. P0006 vivió varias vidas (igual que en card 8).

   Incluye:
     A. Anatomía: las dos columnas de período, la tabla de historia, la marca
        de "temporal" en el catálogo
     B. El antes: point-in-time a mano (SCD2) — el WHERE con rango que hay que
        escribir bien CADA vez
     C. El truco: FOR SYSTEM_TIME AS OF — y las cinco subcláusulas
     D. El versionado es automático: un UPDATE genera la fila de historia solo
        (BEGIN TRAN ... ROLLBACK, repetible)
     E. Trampa 1: los períodos se guardan en UTC (y con tiempo de inicio de
        transacción, no de statement)
     F. Trampa 2: el período es semiabierto [desde, hasta) — el borde es de la
        versión NUEVA (+ la historia no aparece en un SELECT normal)

   Fabric: ❌  Fabric Warehouse NO soporta system-versioned temporal tables
               (ni SYSTEM_VERSIONING ni FOR SYSTEM_TIME) a junio 2026. Ahí el
               point-in-time se resuelve con el SCD2 manual de la card #4
               (DimStart/DimEnd + rango) o con snapshots. Es el tipo de límite
               que MS suele mover: reprobar si se lee después.

   Requisitos: SQL Server 2016+ (temporal tables). Todo es SELECT salvo la
               sección D, que va en BEGIN TRAN ... ROLLBACK (no deja rastro).
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. ANATOMÍA — qué hace "temporal" a una tabla
      Dos columnas de período (ROW START / ROW END) + un PERIOD declarado +
      SYSTEM_VERSIONING apuntando a una tabla de historia. El motor mantiene
      las tres cosas; tu código solo lee y escribe la tabla actual.
   ============================================================================= */

-- El catálogo lo confirma: la tabla actual es 'SYSTEM_VERSIONED_TEMPORAL_TABLE'
-- y conoce a su tabla de historia.
SELECT Tabla       = CONCAT(s.name, '.', t.name),
       TipoTemporal = t.temporal_type_desc,
       Historia    = CONCAT(sh.name, '.', h.name)
FROM sys.tables AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
LEFT JOIN sys.tables  AS h  ON h.object_id  = t.history_table_id
LEFT JOIN sys.schemas AS sh ON sh.schema_id = h.schema_id
WHERE t.name = 'ProductoresTemporal';
GO

-- La tabla actual: SOLO la versión vigente de cada productor. ValidFrom/ValidTo
-- son las columnas de período (acá visibles; se pueden declarar HIDDEN).
SELECT TOP (5) CodigoProductor, Categoria, RutaID, ValidFrom, ValidTo
FROM dim.ProductoresTemporal
ORDER BY CodigoProductor;
GO
-- ^ ValidTo de las filas vigentes es '9999-12-31 23:59:59' = "sigue abierta".

/* =============================================================================
   B. EL ANTES — point-in-time a mano sobre el SCD2 (card #4 lo cubre en serio)
      "¿Cómo estaba P0006 el 2024-03-01?" sobre dim.Productores (SCD2 manual):
   ============================================================================= */

DECLARE @Cuando DATE = '2024-03-01';

SELECT Fuente = 'SCD2 manual', p.CodigoProductor, p.Categoria, p.RutaID,
       p.DimStart, p.DimEnd
FROM dim.Productores AS p
WHERE p.CodigoProductor = 'P0006'
  AND @Cuando >= p.DimStart
  AND (@Cuando < p.DimEnd OR p.DimEnd IS NULL);   -- <- el rango que hay que
GO                                                --    escribir bien CADA vez
-- ^ Funciona, pero VOS mantenés DimStart/DimEnd en cada carga, VOS recordás
--   que el extremo es semiabierto y que la versión abierta lleva DimEnd NULL.
--   Tres cosas que se rompen calladas si alguien las escribe distinto.

/* =============================================================================
   C. EL TRUCO — FOR SYSTEM_TIME AS OF: la foto de un instante, en una línea
      Mismo productor, misma pregunta. El motor busca en actual + historia la
      fila cuyo período contiene ese instante. Sin DimEnd, sin NULLs, sin rango.
   ============================================================================= */

SELECT Fuente = 'AS OF 2024-03-01', CodigoProductor, Categoria, RutaID,
       ValidFrom, ValidTo
FROM dim.ProductoresTemporal
    FOR SYSTEM_TIME AS OF '2024-03-01'
WHERE CodigoProductor = 'P0006';
GO

-- La historia COMPLETA de P0006, ordenada en el tiempo (current + historia):
SELECT CodigoProductor, Categoria, RutaID, ValidFrom, ValidTo
FROM dim.ProductoresTemporal
    FOR SYSTEM_TIME ALL
WHERE CodigoProductor = 'P0006'
ORDER BY ValidFrom;
GO
-- ^ Cada fila es una vida del productor, encadenada sin huecos: el ValidTo de
--   una es el ValidFrom de la siguiente. AS OF cae en la fila que corresponda.

/* -----------------------------------------------------------------------------
   Las CINCO subcláusulas de FOR SYSTEM_TIME (no solo AS OF):
   ----------------------------------------------------------------------------- */

-- AS OF t          -> la foto exacta en t: filas con ValidFrom <= t < ValidTo
-- FROM a TO b      -> filas activas en algún momento de [a, b)  (borde sup. EXCLUSIVO)
-- BETWEEN a AND b  -> idem pero [a, b]                          (borde sup. INCLUSIVO)
-- CONTAINED IN(a,b)-> filas cuya vigencia ENTERA cae dentro de [a, b]
-- ALL              -> todo: actual + historia

-- Ejemplo del par que más confunde — FROM/TO vs BETWEEN/AND difieren SOLO en
-- el borde superior. Una versión que arranca EXACTO en el borde:
SELECT Clausula = 'FROM..TO (sup. exclusivo)', CodigoProductor, Categoria,
       ValidFrom, ValidTo
FROM dim.ProductoresTemporal
    FOR SYSTEM_TIME FROM '2021-07-01' TO '2024-06-14'
WHERE CodigoProductor = 'P0006';

SELECT Clausula = 'BETWEEN..AND (sup. inclusivo)', CodigoProductor, Categoria,
       ValidFrom, ValidTo
FROM dim.ProductoresTemporal
    FOR SYSTEM_TIME BETWEEN '2021-07-01' AND '2024-06-14'
WHERE CodigoProductor = 'P0006';
GO
-- ^ Si una versión arranca EXACTO en el límite superior, BETWEEN la incluye y
--   FROM/TO la deja afuera. (Las fechas de corte de P0006 vienen del setup;
--   mirá los ValidFrom del SELECT ALL de arriba para elegir un borde "vivo".)

/* =============================================================================
   D. EL VERSIONADO ES AUTOMÁTICO — un UPDATE escribe la historia solo
      Esto es lo que un SCD2 manual te obliga a programar (cerrar la vieja,
      abrir la nueva: card #8). Acá lo hace el motor en cada UPDATE.
      Va en transacción con ROLLBACK: la demo no deja rastro.
   ============================================================================= */

BEGIN TRAN;

    -- antes: una sola versión vigente
    SELECT Momento = 'ANTES del UPDATE', CodigoProductor, Categoria, ValidFrom, ValidTo
    FROM dim.ProductoresTemporal FOR SYSTEM_TIME ALL
    WHERE CodigoProductor = 'P0006'
    ORDER BY ValidFrom;

    -- un UPDATE normal y corriente sobre la tabla actual
    UPDATE dim.ProductoresTemporal
    SET Categoria = 'A'
    WHERE CodigoProductor = 'P0006';

    -- después: el motor CERRÓ la versión vigente (le puso ValidTo) y ABRIÓ una
    -- nueva. Sin que escribiéramos una sola línea de versionado.
    SELECT Momento = 'DESPUES del UPDATE', CodigoProductor, Categoria, ValidFrom, ValidTo
    FROM dim.ProductoresTemporal FOR SYSTEM_TIME ALL
    WHERE CodigoProductor = 'P0006'
    ORDER BY ValidFrom;

ROLLBACK;   -- deshace el UPDATE Y la fila de historia que generó. Repetible.
GO

/* =============================================================================
   E. TRAMPA 1 — los períodos se guardan en UTC (y por transacción)
      ValidFrom/ValidTo NO usan tu hora local: usan SYSUTCDATETIME(). Y toman
      el tiempo de INICIO DE LA TRANSACCIÓN, no del statement. Dos sorpresas
      que corren las fechas si no las tenés presentes.
   ============================================================================= */

SELECT HoraLocal      = SYSDATETIME(),       -- la del servidor (Costa Rica: UTC-6)
       HoraUTC        = SYSUTCDATETIME(),    -- la que usan ValidFrom/ValidTo
       DiferenciaHrs  = DATEDIFF(HOUR, SYSDATETIME(), SYSUTCDATETIME());
GO
-- ^ Consecuencia práctica: si guardás "el cliente cambió a las 18:00 hora CR"
--   y consultás AS OF '18:00', te puede dar la versión VIEJA, porque el período
--   real arranca a las 00:00 UTC del día siguiente. Regla: pasá tu instante a
--   UTC antes del AS OF. Ejemplo, "ahora mismo" en hora local llevado a UTC:
DECLARE @InstanteLocal DATETIME2(0) = SYSDATETIME();
SELECT CodigoProductor, Categoria, ValidFrom, ValidTo
FROM dim.ProductoresTemporal
    FOR SYSTEM_TIME AS OF @InstanteLocal   -- <- SQL Server INTERPRETA esto como UTC
WHERE CodigoProductor = 'P0006';
GO
-- ^ Ojo: el argumento de AS OF se interpreta SIEMPRE como UTC. Si le pasás
--   hora local "cruda", estás preguntando por un instante corrido 6 horas.
--   Convertí: AS OF (en CR) = tu hora local + 6h. Usá SYSUTCDATETIME() o una
--   conversión explícita con AT TIME ZONE.

/* =============================================================================
   F. TRAMPA 2 — período semiabierto [desde, hasta): el borde es de la NUEVA
      Misma lección que la card #4 (vigencias con LEAD): el ValidTo de una
      versión es EXACTAMENTE el ValidFrom de la siguiente, y ese instante
      pertenece a la NUEVA. AS OF en el borde devuelve la versión nueva, no la
      vieja. El motor lo respeta solo; el riesgo aparece cuando comparás contra
      estas fechas en TU propio WHERE.
   ============================================================================= */

-- Tomamos un borde real de la historia de P0006 (el ValidFrom de su 2a versión)
-- OJO: AS OF solo acepta un LITERAL o una VARIABLE, nunca una expresión ni
-- una función. Por eso calculamos el borde y el "tick antes" en variables.
DECLARE @Borde DATETIME2(0) = (
    SELECT MIN(ValidFrom)
    FROM dim.ProductoresTemporal FOR SYSTEM_TIME ALL
    WHERE CodigoProductor = 'P0006' AND ValidFrom > '2021-07-01');
DECLARE @BordeAntes DATETIME2(0) = DATEADD(SECOND, -1, @Borde);

SELECT Borde = @Borde, UnTickAntes = @BordeAntes;

-- AS OF justo en el borde -> la versión que ARRANCA ahí (la nueva), nunca la
-- que cerró en ese mismo instante:
SELECT EnElBorde = 'AS OF @Borde', CodigoProductor, Categoria, ValidFrom, ValidTo
FROM dim.ProductoresTemporal
    FOR SYSTEM_TIME AS OF @Borde
WHERE CodigoProductor = 'P0006';

-- Un tick ANTES del borde -> la versión que estaba cerrando (variable, no DATEADD inline):
SELECT UnTickAntes = 'AS OF @Borde - 1s', CodigoProductor, Categoria, ValidFrom, ValidTo
FROM dim.ProductoresTemporal
    FOR SYSTEM_TIME AS OF @BordeAntes
WHERE CodigoProductor = 'P0006';
GO

-- Y la trampa "silenciosa" que cierra la card: un SELECT NORMAL no ve historia.
SELECT SoloVigente = COUNT(*)              -- 1 fila: solo la versión actual
FROM dim.ProductoresTemporal
WHERE CodigoProductor = 'P0006';

SELECT ConHistoria = COUNT(*)              -- N filas: actual + todas las viejas
FROM dim.ProductoresTemporal FOR SYSTEM_TIME ALL
WHERE CodigoProductor = 'P0006';
GO
-- ^ Sin FOR SYSTEM_TIME, la tabla se comporta como cualquier tabla: solo lo
--   vigente. La historia existe, pero hay que PEDIRLA. Un reporte "histórico"
--   que olvida el FOR SYSTEM_TIME no falla: miente con cara de estar bien.

/* -----------------------------------------------------------------------------
   Apunte de mantenimiento (NO se ejecuta acá): para cambiar el esquema o
   purgar historia hay que apagar el versionado primero y volver a encenderlo.
   Si lo dejás apagado, la tabla deja de versionar calladita.

   -- ALTER TABLE dim.ProductoresTemporal SET (SYSTEM_VERSIONING = OFF);
   --   ... ALTER/purga ...
   -- ALTER TABLE dim.ProductoresTemporal
   --     SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = dim.ProductoresTemporal_Hist));
   ----------------------------------------------------------------------------- */

/* =============================================================================
   RESUMEN DE LA CARD
   - Una system-versioned temporal table mantiene la historia sola: cada UPDATE
     cierra la versión vigente y abre una nueva, sin código de versionado.
   - Point-in-time = FOR SYSTEM_TIME AS OF <instante>. Cinco subcláusulas:
     AS OF, FROM..TO (sup. exclusivo), BETWEEN..AND (sup. inclusivo),
     CONTAINED IN, ALL.
   - Los períodos se guardan en UTC y con tiempo de INICIO de transacción.
     El argumento de AS OF se interpreta como UTC: convertí tu hora local.
   - Período semiabierto [desde, hasta): el borde pertenece a la versión NUEVA
     (misma regla que las vigencias con LEAD de la card #4).
   - Sin FOR SYSTEM_TIME, la tabla solo muestra lo vigente. La historia hay que
     pedirla: un reporte histórico que la olvida miente sin avisar.
   - Fabric ❌: no soporta SYSTEM_VERSIONING; ahí el point-in-time se hace con
     SCD2 manual (card #4) o snapshots.
   ============================================================================= */
