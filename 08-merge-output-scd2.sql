/* =============================================================================
   CARD #8 — MERGE + OUTPUT $action: SCD2 (cerrar vieja, abrir nueva) atómico
   =============================================================================
   Nivel: 300 | Demo: ~6 min | Fuente: patrón de un EDW de producción

   Continúa donde quedó la card #1: ahí DETECTAMOS los 60 cambios (LoadHash) y
   los aplicamos con un UPDATE encima — Type 1, que MATA la historia. Acá los
   aplicamos como SCD2: cerrar la versión vigente y abrir una nueva.

   Incluye:
     A. El contexto: la dimensión ya tiene historia; un cambio = versión nueva
     B. El anti-patrón: cerrar (UPDATE) y abrir (INSERT) en dos pasos sueltos
     C. El truco: MERGE cierra + OUTPUT $action alimenta el INSERT que abre
     D. $action como auditoría: el reporte de qué pasó, gratis
     E. Trampa 1: fuente con BK duplicada -> MERGE truena (error 8672)
     F. Trampa 2: WHEN NOT MATCHED BY SOURCE sobre un LOTE PARCIAL cierra todo

   Fabric: ⚠️  MERGE SÍ corre en Fabric Warehouse, pero A JUNIO 2026 su cláusula
               OUTPUT NO está soportada ahí (verificado en Warehouse real,
               2026-06-08) — y este truco vive del OUTPUT $action. Ojo: es el
               tipo de límite que MS suele levantar; reprobar si se lee después.
               El patrón que SÍ viaja es el de la sección B: UPDATE (cierra) +
               INSERT (abre) dentro de una transacción.

   Demo repetible: todo va en BEGIN TRAN ... ROLLBACK. F5 sin reset.
   ============================================================================= */

USE MuuSQL_DW;
GO

DECLARE @Hoy DATE = '2026-06-07';   -- fecha de corte de esta carga
PRINT CONCAT('Corte: ', CONVERT(CHAR(10), @Hoy, 23));
GO

/* =============================================================================
   A. EL CONTEXTO — la dimensión ya guarda historia
      DimStart/DimEnd, DimEnd NULL = versión vigente. P0006 ya vivió 3 vidas.
   ============================================================================= */

SELECT CodigoProductor, Categoria, RutaID, DimStart, DimEnd,
       Vigente = CASE WHEN DimEnd IS NULL THEN 'SI' ELSE '' END
FROM dim.Productores
WHERE CodigoProductor = 'P0006'
ORDER BY DimStart;
GO
-- ^ Dos versiones cerradas + una vigente. Cuando llegue un cambio para un
--   productor, NO queremos pisar la fila vigente (eso fue la card #1, Type 1):
--   queremos CERRARLA (ponerle DimEnd) y ABRIR una nueva. Eso es SCD2.

/* =============================================================================
   PREP — el staging normalizado, hasheado y SIN duplicados de BK
      (la normalización es la lección de la card #1; el dedup, la Trampa 1 de acá)
   ============================================================================= */

DROP TABLE IF EXISTS #Stg;

SELECT CodigoProductor, NombreProductor, Categoria,
       CertificacionOrganica, RutaID, FincaID,
       LoadHash = HASHBYTES('SHA2_256', CONCAT_WS('|',
                      CodigoProductor, UPPER(NombreProductor), Categoria,
                      CertificacionOrganica, RutaID, FincaID))
INTO #Stg
FROM (
    SELECT CodigoProductor = UPPER(TRIM(sn.CodigoProductor)),
           NombreProductor = TRIM(sn.NombreProductor),
           Categoria       = UPPER(TRIM(sn.Categoria)),
           sn.CertificacionOrganica, sn.RutaID, sn.FincaID,
           rn = ROW_NUMBER() OVER (PARTITION BY UPPER(TRIM(sn.CodigoProductor))
                                   ORDER BY (SELECT NULL))
    FROM stg.ProductoresNuevos AS sn
) AS d
WHERE d.rn = 1;   -- <- una fila por BK; ver Trampa 1 para por qué importa
GO

/* =============================================================================
   B. EL ANTI-PATRÓN — cerrar y abrir en dos sentencias sueltas
      Funciona, pero son DOS lecturas del origen y, sin transacción, una
      ventana donde la dimensión tiene la vieja cerrada y la nueva sin abrir.
   ============================================================================= */

-- (no lo corremos; leelo)
--   -- paso 1: cerrar las vigentes que cambiaron
--   UPDATE p SET p.DimEnd = @Hoy
--   FROM dim.Productores p
--   JOIN #Stg s ON s.CodigoProductor = p.CodigoProductor AND p.DimEnd IS NULL
--   WHERE p.LoadHash <> s.LoadHash;
--
--   -- paso 2: abrir la versión nueva (¿y los productores nuevos? otro INSERT...)
--   INSERT INTO dim.Productores (...) SELECT ... FROM #Stg s WHERE ...;
--
-- Dos pasadas, dos veces el riesgo de desincronizar el "cuáles cambiaron".
-- Si el paso 2 falla y no hay TRAN, quedan versiones cerradas sin reemplazo.

/* =============================================================================
   C. EL TRUCO — MERGE cierra la vieja; OUTPUT $action alimenta el INSERT
      MERGE hace, en UNA pasada: cierra las vigentes que cambiaron (UPDATE
      DimEnd) e inserta los productores nuevos. OUTPUT captura qué pasó con
      cada fila ($action) + los valores NUEVOS del origen. El INSERT de afuera
      abre la versión nueva de los que cambiaron.
   ============================================================================= */

DECLARE @Hoy DATE = '2026-06-07';
DROP TABLE IF EXISTS #Cambios;
CREATE TABLE #Cambios (
    Accion          VARCHAR(10) NOT NULL,
    CodigoProductor CHAR(5)     NOT NULL,
    NombreProductor VARCHAR(80) NOT NULL,
    Categoria       CHAR(1)     NOT NULL,
    CertificacionOrganica BIT   NOT NULL,
    RutaID          INT         NOT NULL,
    FincaID         INT         NOT NULL,
    LoadHash        BINARY(32)  NOT NULL
);

BEGIN TRAN;

    -- MERGE: cierra las vigentes que cambiaron + mete las nuevas. Loggea todo.
    MERGE dim.Productores AS T
    USING #Stg AS S
        ON  T.CodigoProductor = S.CodigoProductor
        AND T.DimEnd IS NULL                       -- <- emparejá solo contra la vigente
    WHEN MATCHED AND T.LoadHash <> S.LoadHash THEN
        UPDATE SET T.DimEnd = @Hoy                 -- cerrá la versión anterior
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (CodigoProductor, NombreProductor, Categoria, CertificacionOrganica,
                RutaID, FincaID, LoadHash, DimStart, DimEnd)
        VALUES (S.CodigoProductor, S.NombreProductor, S.Categoria, S.CertificacionOrganica,
                S.RutaID, S.FincaID, S.LoadHash, @Hoy, NULL)   -- productor nuevo
    OUTPUT $action, S.CodigoProductor, S.NombreProductor, S.Categoria,
           S.CertificacionOrganica, S.RutaID, S.FincaID, S.LoadHash
    INTO #Cambios (Accion, CodigoProductor, NombreProductor, Categoria,
                   CertificacionOrganica, RutaID, FincaID, LoadHash);

    -- Abrir la versión NUEVA de los que cambiaron (los 'UPDATE' del MERGE):
    INSERT INTO dim.Productores (CodigoProductor, NombreProductor, Categoria,
                                 CertificacionOrganica, RutaID, FincaID,
                                 LoadHash, DimStart, DimEnd)
    SELECT CodigoProductor, NombreProductor, Categoria, CertificacionOrganica,
           RutaID, FincaID, LoadHash, @Hoy, NULL
    FROM #Cambios
    WHERE Accion = 'UPDATE';

    -- Verificar: un productor que cambió debe tener la vieja CERRADA hoy y una
    -- nueva vigente. Lo elegimos del propio log:
    DECLARE @Muestra CHAR(5) = (SELECT TOP (1) CodigoProductor FROM #Cambios
                                WHERE Accion = 'UPDATE' ORDER BY CodigoProductor);
    SELECT @Muestra AS Productor;
    SELECT CodigoProductor, Categoria, DimStart, DimEnd,
           Vigente = CASE WHEN DimEnd IS NULL THEN 'SI' ELSE '' END
    FROM dim.Productores
    WHERE CodigoProductor = @Muestra
    ORDER BY DimStart;

ROLLBACK;   -- demo repetible
GO
-- ^ Dos filas para la muestra: la anterior con DimEnd = hoy, y la nueva vigente.
--   La historia quedó intacta y se agregó un eslabón. El MERGE, el OUTPUT y el
--   INSERT corrieron como UNA unidad atómica dentro de la transacción.

/* =============================================================================
   C2. LO MISMO, EN UNA SOLA SENTENCIA (el INSERT-sobre-MERGE "componible")
      Sin tabla intermedia: el INSERT consume directo el OUTPUT del MERGE.
      Truco fino: el OUTPUT de un MERGE PUEDE leer columnas del origen (S.*),
      cosa que el OUTPUT de un UPDATE pelado no puede. Por eso no hace falta
      un JOIN de vuelta al staging.
   =============================================================================

   INSERT INTO dim.Productores (CodigoProductor, ..., DimStart, DimEnd)
   SELECT C.CodigoProductor, ..., '2026-06-07', NULL
   FROM (
       MERGE dim.Productores AS T
       USING #Stg AS S ON T.CodigoProductor = S.CodigoProductor AND T.DimEnd IS NULL
       WHEN MATCHED AND T.LoadHash <> S.LoadHash THEN UPDATE SET T.DimEnd = '2026-06-07'
       WHEN NOT MATCHED BY TARGET THEN INSERT (...) VALUES (...)
       OUTPUT $action AS Accion, S.CodigoProductor, ..., S.LoadHash
   ) AS C
   WHERE C.Accion = 'UPDATE';

   Elegante, pero la versión con #Cambios deja AUDITAR (sección D). En ETL real
   gana lo auditable; el one-liner luce mejor en una charla.
   ============================================================================= */

/* =============================================================================
   D. $action COMO AUDITORÍA — el reporte de qué pasó, gratis
      El mismo #Cambios que alimentó el INSERT es el log de la carga.
   ============================================================================= */

DECLARE @Hoy DATE = '2026-06-07';
DROP TABLE IF EXISTS #Cambios;
CREATE TABLE #Cambios (
    Accion VARCHAR(10) NOT NULL, CodigoProductor CHAR(5) NOT NULL, LoadHash BINARY(32) NULL
);

BEGIN TRAN;
    MERGE dim.Productores AS T
    USING #Stg AS S
        ON T.CodigoProductor = S.CodigoProductor AND T.DimEnd IS NULL
    WHEN MATCHED AND T.LoadHash <> S.LoadHash THEN
        UPDATE SET T.DimEnd = @Hoy
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (CodigoProductor, NombreProductor, Categoria, CertificacionOrganica,
                RutaID, FincaID, LoadHash, DimStart, DimEnd)
        VALUES (S.CodigoProductor, S.NombreProductor, S.Categoria, S.CertificacionOrganica,
                S.RutaID, S.FincaID, S.LoadHash, @Hoy, NULL)
    OUTPUT $action, S.CodigoProductor, S.LoadHash
    INTO #Cambios (Accion, CodigoProductor, LoadHash);

    SELECT Accion,
           Filas = COUNT(*)
    FROM #Cambios
    GROUP BY Accion
    ORDER BY Accion;
ROLLBACK;
GO
-- ^ 'INSERT' = 30 (productores nuevos), 'UPDATE' = 60 (cerrados, que reabriremos).
--   Los 60 idénticos y los 20 sucios-pero-iguales NO aparecen: el hash empató,
--   ninguna cláusula WHEN disparó, OUTPUT no emitió fila. $action es, gratis,
--   la bitácora de la carga: cuántos altas, cuántas versiones, qué BKs.

/* =============================================================================
   E. TRAMPA 1 — fuente con BK duplicada: MERGE truena (error 8672)
      MERGE exige que cada fila del target sea tocada UNA sola vez. Si el origen
      trae el mismo productor dos veces, no sabe cuál gana -> aborta.
   ============================================================================= */

DECLARE @Hoy DATE = '2026-06-07';
BEGIN TRY
    BEGIN TRAN;
        MERGE dim.Productores AS T
        USING (VALUES ('P0011', 0x01), ('P0011', 0x02))   -- mismo BK, dos veces
              AS S (CodigoProductor, LoadHash)
            ON T.CodigoProductor = S.CodigoProductor AND T.DimEnd IS NULL
        WHEN MATCHED AND T.LoadHash <> S.LoadHash THEN
            UPDATE SET T.DimEnd = @Hoy;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SELECT ErrorNumero = ERROR_NUMBER(), ErrorMensaje = ERROR_MESSAGE();
    -- 8672: "The MERGE statement attempted to UPDATE or INSERT the same row
    -- more than once." Un feed que reenvía el mismo productor te bota la carga.
END CATCH;
GO
-- ^ El fix es el ROW_NUMBER() WHERE rn = 1 del PREP: una fila por BK ANTES del
--   MERGE. No es opcional: el origen de un ETL duplica más seguido de lo que uno
--   cree (reprocesos, joins que abren filas, BK sucio que al normalizar colapsa).

/* =============================================================================
   F. TRAMPA 2 — WHEN NOT MATCHED BY SOURCE sobre un LOTE PARCIAL
      "BY SOURCE" aplica a las filas del TARGET que NO están en el origen.
      Tentador para "marcar bajas"... pero solo es válido si el origen es el
      SNAPSHOT COMPLETO. Con un lote parcial (delta), cierra media dimensión.
   ============================================================================= */

SELECT VigentesTotales = COUNT(*)
FROM dim.Productores WHERE DimEnd IS NULL;

SELECT CerraríaPorError = COUNT(*)
FROM dim.Productores AS T
WHERE T.DimEnd IS NULL
  AND NOT EXISTS (SELECT 1 FROM #Stg AS S WHERE S.CodigoProductor = T.CodigoProductor);
GO
-- ^ Nuestro lote trae ~150 productores; la dimensión tiene miles. Un
--   WHEN NOT MATCHED BY SOURCE THEN UPDATE SET DimEnd = @Hoy cerraría TODOS
--   los que no vinieron en el lote — casi toda la dimensión, sin error.
--
--   Regla: BY SOURCE solo con snapshot completo. Con un delta, las bajas se
--   manejan con una marca explícita (columna Deleted) que venga en el origen,
--   nunca por ausencia.

/* =============================================================================
   RESUMEN DE LA CARD
   - SCD2 = cerrar la versión vigente (DimEnd) y abrir una nueva, sin pisar la
     historia. La card #1 detecta el cambio; la #8 lo versiona.
   - MERGE + OUTPUT $action: en UNA pasada cierra las que cambiaron e inserta las
     nuevas; OUTPUT captura $action + los valores del origen para abrir versión.
   - El OUTPUT de un MERGE puede leer columnas del ORIGEN (S.*) — el de un UPDATE
     pelado no. Por eso el INSERT-sobre-MERGE no necesita re-join al staging.
   - $action es bitácora gratis: 'INSERT' = altas, 'UPDATE' = versiones nuevas.
   - Fuente con BK duplicada -> error 8672. Dedup con ROW_NUMBER() WHERE rn = 1
     SIEMPRE, antes del MERGE.
   - WHEN NOT MATCHED BY SOURCE solo con snapshot completo. Con delta, cierra
     toda la dimensión calladito. Las bajas, por marca explícita.
   - Fabric ⚠️: MERGE corre en Warehouse, pero A JUNIO 2026 SIN OUTPUT — y el
     truco es el OUTPUT $action. En Fabric, UPDATE (cierra) + INSERT (abre) en
     TRAN (sección B). (MS podría agregar OUTPUT después; reprobar.)
   ============================================================================= */
