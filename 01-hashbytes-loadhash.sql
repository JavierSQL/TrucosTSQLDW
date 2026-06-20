/* =============================================================================
   CARD #1 — HASHBYTES + LoadHash: detección de cambios sin comparar 30 columnas
   =============================================================================
   Nivel: 200 | Demo: ~6 min | Fuente: patrón de un EDW de producción

   Incluye (consolidaciones de la card):
     A. El anti-patrón: comparar columna por columna
     B. El truco: un hash de 32 bytes en vez de 30 comparaciones
        (SHA2_256: SHA1/MD5 están deprecados desde SQL 2016; SHA2_512 es
         overkill para change detection — más lento y 64 bytes por fila)
     C. Las trampas del hash: sin separador, pipe trailing, NULLs, truncado a 8000
     D. La trampa de la normalización (datos sucios = falsos cambios)
     E. Cierre 1: índice UNIQUE filtrado — la red de seguridad del SCD2
     F. Cierre 2: TRUNCATE + INSERT WITH(TABLOCK) — recarga atómica y barata

   Fabric: ⚠️  HASHBYTES sí (usar SHA2_256 + CONVERT para hex); índice UNIQUE
               filtrado NO existe en Warehouse; TABLOCK/minimal logging no aplica.
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. EL ANTI-PATRÓN — así se ve detectar cambios "a mano"
      (no lo corras: leelo y sufrí. Y esto es solo con 6 columnas...)
   =============================================================================

   UPDATE p SET ...
   FROM dim.Productores p
   JOIN stg.ProductoresNuevos s ON s.CodigoProductor = p.CodigoProductor
   WHERE p.NombreProductor <> s.NombreProductor
      OR p.Categoria       <> s.Categoria
      OR p.RutaID          <> s.RutaID
      OR p.FincaID         <> s.FincaID
      OR (p.CertificacionOrganica IS NULL AND s.CertificacionOrganica IS NOT NULL)
      OR (p.CertificacionOrganica IS NOT NULL AND s.CertificacionOrganica IS NULL)
      OR p.CertificacionOrganica <> s.CertificacionOrganica
      -- ... y cuando agreguen una columna nueva, ¿quién se acuerda de tocar esto?

   Con una dimensión real de 30-50 columnas esto es inmantenible.
   ============================================================================= */

-- La dimensión ya trae su LoadHash calculado en la carga:
SELECT TOP (5)
       ProductorID, CodigoProductor, NombreProductor, Categoria, LoadHash
FROM dim.Productores
WHERE DimEnd IS NULL
ORDER BY ProductorID;
GO

/* =============================================================================
   B. EL TRUCO — un hash por fila, UNA comparación
      Llegó un lote de staging: ¿qué cambió de verdad?
   ============================================================================= */

-- El lote: 170 filas (nuevos + cambiados + idénticos + idénticos-pero-sucios)
SELECT COUNT(*) AS FilasStaging FROM stg.ProductoresNuevos;
GO

-- Primer intento (ingenuo): hashear el staging tal como viene
SELECT Resultado = CASE
           WHEN p.CodigoProductor IS NULL          THEN '1-NUEVO'
           WHEN s.HashStaging <> p.LoadHash        THEN '2-CAMBIO'
           ELSE                                         '3-SIN CAMBIO'
       END,
       Filas = COUNT(*)
FROM stg.ProductoresNuevos AS sn
CROSS APPLY (
    SELECT HashStaging = HASHBYTES('SHA2_256', CONCAT_WS('|',
               sn.CodigoProductor, sn.NombreProductor, sn.Categoria,
               sn.CertificacionOrganica, sn.RutaID, sn.FincaID))
) AS s
LEFT JOIN dim.Productores AS p
    ON  p.CodigoProductor = TRIM(sn.CodigoProductor)
    AND p.DimEnd IS NULL
GROUP BY CASE
           WHEN p.CodigoProductor IS NULL          THEN '1-NUEVO'
           WHEN s.HashStaging <> p.LoadHash        THEN '2-CAMBIO'
           ELSE                                         '3-SIN CAMBIO'
       END
ORDER BY 1;
GO
-- ^ Reporta 80 "cambios"... pero nosotros sabemos que solo 60 son reales.
--   ¿De dónde salen los otros 20?

/* =============================================================================
   C. LA TRAMPA — 20 falsos cambios: datos idénticos... pero sucios
      '  P0017 ' vs 'P0017'  |  'josé rodríguez' vs 'José Rodríguez'
   ============================================================================= */

-- Miralos: para el negocio son EL MISMO productor con LOS MISMOS datos
SELECT sn.CodigoProductor, sn.NombreProductor, sn.Categoria
FROM stg.ProductoresNuevos AS sn
WHERE sn.CodigoProductor LIKE ' %';   -- los que vienen con espacios
GO

-- El detalle que muerde: la collation perdona, el hash NO.
SELECT ComparacionSQL = CASE WHEN 'josé rodríguez' = 'José Rodríguez'
                             THEN 'IGUALES (collation CI)' ELSE 'distintos' END,
       HashMinusculas  = HASHBYTES('SHA2_256', 'josé rodríguez'),
       HashOriginal    = HASHBYTES('SHA2_256', 'José Rodríguez');
-- '=' dice iguales; los hashes son bytes distintos. HASHBYTES no lee collation.
GO

-- La solución: normalizar ANTES de hashear — en los DOS lados, desde el día 1
SELECT Resultado = CASE
           WHEN p.CodigoProductor IS NULL       THEN '1-NUEVO'
           WHEN s.HashStaging <> d.HashDim      THEN '2-CAMBIO'
           ELSE                                      '3-SIN CAMBIO'
       END,
       Filas = COUNT(*)
FROM stg.ProductoresNuevos AS sn
CROSS APPLY (
    SELECT HashStaging = HASHBYTES('SHA2_256', CONCAT_WS('|',
               UPPER(TRIM(sn.CodigoProductor)),
               UPPER(TRIM(sn.NombreProductor)),
               UPPER(TRIM(sn.Categoria)),
               sn.CertificacionOrganica, sn.RutaID, sn.FincaID))
) AS s
LEFT JOIN dim.Productores AS p
    ON  p.CodigoProductor = TRIM(sn.CodigoProductor)
    AND p.DimEnd IS NULL
CROSS APPLY (
    SELECT HashDim = HASHBYTES('SHA2_256', CONCAT_WS('|',
               UPPER(TRIM(p.CodigoProductor)),
               UPPER(TRIM(p.NombreProductor)),
               UPPER(TRIM(p.Categoria)),
               p.CertificacionOrganica, p.RutaID, p.FincaID))
) AS d
GROUP BY CASE
           WHEN p.CodigoProductor IS NULL       THEN '1-NUEVO'
           WHEN s.HashStaging <> d.HashDim      THEN '2-CAMBIO'
           ELSE                                      '3-SIN CAMBIO'
       END
ORDER BY 1;
GO
-- ^ 30 nuevos / 60 cambios / 80 sin cambio. Ahora sí: los 20 sucios no engañan.
--   Moraleja: el LoadHash se guarda YA normalizado, y la normalización vive
--   en UN solo lugar (idealmente generada — eso es la card #12).

/* =============================================================================
   C2. LAS OTRAS TRAMPAS DEL HASH (1 minuto, pero salvan producción)
   ============================================================================= */

-- Trampa 1: CONCAT sin separador = colisiones triviales
SELECT SinSeparador_AB_C = HASHBYTES('SHA2_256', CONCAT('AB', 'C')),
       SinSeparador_A_BC = HASHBYTES('SHA2_256', CONCAT('A', 'BC'));
-- ^ IGUALES. 'AB'+'C' y 'A'+'BC' producen el mismo 'ABC'. Colisión silenciosa.

SELECT ConSeparador_AB_C = HASHBYTES('SHA2_256', CONCAT_WS('|', 'AB', 'C')),
       ConSeparador_A_BC = HASHBYTES('SHA2_256', CONCAT_WS('|', 'A', 'BC'));
-- ^ DISTINTOS. 'AB|C' vs 'A|BC'. El separador es la diferencia.
GO

-- Trampa 2 (bug real encontrado en un EDW de producción): el pipe trailing
--    HASHBYTES('sha', CONCAT(A.Columna, '|'))
-- Ese '|' al final no separa NADA — es residuo de un copy-paste que cortó
-- las demás columnas. Si ves un CONCAT que termina en pipe: o sobra el pipe,
-- o FALTAN columnas. Las dos opciones son bug.

-- Trampa 3: CONCAT_WS se salta los NULL... y eso también colisiona
SELECT NullEnMedio = CONCAT_WS('|', 'A', NULL, 'B'),
       NullAlFinal = CONCAT_WS('|', 'A', 'B', NULL);
-- ^ Ambos dan 'A|B'. Si la posición del NULL importa, usá centinela:
SELECT Centinela1 = CONCAT_WS('|', 'A', ISNULL(NULL, '~'), 'B'),
       Centinela2 = CONCAT_WS('|', 'A', 'B', ISNULL(NULL, '~'));
GO

-- Trampa 4: CONCAT_WS trunca CALLADO a 8,000 si NINGUNA columna es de tipo MAX.
--   Mortal en dimensiones anchas: las últimas columnas no entran al hash y sus
--   cambios JAMÁS se detectan. Y no salta error: solo devuelve un string corto.
SELECT SinMax = LEN(CONCAT_WS('|',
           REPLICATE('1234567890', 500),    -- 5,000 chars
           REPLICATE('1234567890', 500),    -- otros 5,000
           REPLICATE('1234567890', 500)));  -- y otros 5,000  -> esperás 15,002
-- ^ Devuelve 8,000: truncado silencioso. El hash de esto ignora media fila.

SELECT ConMax = LEN(CONCAT_WS('|',
           CAST(REPLICATE('1234567890', 500) AS varchar(MAX)),  -- UNA basta
           REPLICATE('1234567890', 500),
           REPLICATE('1234567890', 500)));
-- ^ Devuelve 15,002: con una sola columna en varchar(MAX), el resultado
--   completo viaja al hash. La defensa es ese CAST.
GO

/* =============================================================================
   D. EL UPDATE REAL — solo las filas que cambiaron, en una pasada
   ============================================================================= */

BEGIN TRAN;  -- (demo: después hacemos ROLLBACK para poder repetirla)

UPDATE p
SET p.Categoria = UPPER(TRIM(sn.Categoria)),
    p.RutaID    = sn.RutaID,
    p.FincaID   = sn.FincaID,
    p.LoadHash  = s.HashStaging
FROM dim.Productores AS p
INNER JOIN stg.ProductoresNuevos AS sn
    ON p.CodigoProductor = TRIM(sn.CodigoProductor)
   AND p.DimEnd IS NULL
CROSS APPLY (
    SELECT HashStaging = HASHBYTES('SHA2_256', CONCAT_WS('|',
               UPPER(TRIM(sn.CodigoProductor)),
               UPPER(TRIM(sn.NombreProductor)),
               UPPER(TRIM(sn.Categoria)),
               sn.CertificacionOrganica, sn.RutaID, sn.FincaID))
) AS s
CROSS APPLY (
    SELECT HashDim = HASHBYTES('SHA2_256', CONCAT_WS('|',
               UPPER(TRIM(p.CodigoProductor)),
               UPPER(TRIM(p.NombreProductor)),
               UPPER(TRIM(p.Categoria)),
               p.CertificacionOrganica, p.RutaID, p.FincaID))
) AS d
WHERE s.HashStaging <> d.HashDim;   -- <- LA comparación. Una. Sola.

SELECT FilasActualizadas = @@ROWCOUNT;   -- 60

ROLLBACK TRAN;
GO

/* =============================================================================
   E. CIERRE 1 — el índice UNIQUE filtrado: la red de seguridad del SCD2
      "Nada impide que un bug del ETL inserte dos versiones vigentes..."
      Sí: ESTO lo impide.
   ============================================================================= */

-- La definición (ya existe en la BD):
--   CREATE UNIQUE NONCLUSTERED INDEX UQ_Productores_Vigentes
--       ON dim.Productores (CodigoProductor)
--       INCLUDE (ProductorID, LoadHash)
--       WHERE DimEnd IS NULL;          -- <- solo vigila las vigentes

-- Intento de meter una SEGUNDA versión vigente de P0001:
BEGIN TRY
    INSERT INTO dim.Productores
           (CodigoProductor, NombreProductor, Categoria, CertificacionOrganica,
            RutaID, FincaID, LoadHash, DimStart, DimEnd)
    VALUES ('P0001', 'Impostor Duplicado', 'A', 0, 1, 1, 0x00, '2026-06-01', NULL);
END TRY
BEGIN CATCH
    SELECT ErrorNumero = ERROR_NUMBER(), ErrorMensaje = ERROR_MESSAGE();
    -- 2601: el índice filtrado lo rechazó. El bug muere en el INSERT,
    -- no tres meses después en un reporte con totales duplicados.
END CATCH;
GO

-- Y las versiones CERRADAS no molestan: histórico ilimitado, vigente única.
SELECT CodigoProductor, Categoria, DimStart, DimEnd
FROM dim.Productores
WHERE CodigoProductor = 'P0006'   -- uno con 2 versiones cerradas + 1 vigente
ORDER BY DimStart;
GO

/* =============================================================================
   F. CIERRE 2 — TRUNCATE + INSERT WITH(TABLOCK): recarga atómica y barata
      (recovery SIMPLE en esta BD -> TABLOCK habilita minimal logging)
   ============================================================================= */

-- Tabla de trabajo: recargamos las entregas de mayo 2026 (186K filas)
DROP TABLE IF EXISTS etl.EntregasRecarga;
CREATE TABLE etl.EntregasRecarga (
    FechaID INT NOT NULL, ProductorID INT NOT NULL, Turno TINYINT NOT NULL,
    Litros DECIMAL(8,2) NOT NULL, CodigoBoleta VARCHAR(25) NOT NULL
);
GO

-- Ronda 1: INSERT "pelado" (full logging fila por fila)
CHECKPOINT;   -- en SIMPLE, libera el log para medir limpio
INSERT INTO etl.EntregasRecarga (FechaID, ProductorID, Turno, Litros, CodigoBoleta)
SELECT FechaID, ProductorID, Turno, Litros, CodigoBoleta
FROM fact.Entregas
WHERE FechaID BETWEEN 20260501 AND 20260531;

SELECT RegistrosDeLog_SinTablock = COUNT(*) FROM sys.fn_dblog(NULL, NULL);
GO

-- Ronda 2: TRUNCATE + INSERT WITH(TABLOCK), todo en transacción
CHECKPOINT;
BEGIN TRAN;
    TRUNCATE TABLE etl.EntregasRecarga;   -- sí, TRUNCATE es transaccional

    INSERT INTO etl.EntregasRecarga WITH (TABLOCK)
           (FechaID, ProductorID, Turno, Litros, CodigoBoleta)
    SELECT FechaID, ProductorID, Turno, Litros, CodigoBoleta
    FROM fact.Entregas
    WHERE FechaID BETWEEN 20260501 AND 20260531;
COMMIT TRAN;

SELECT RegistrosDeLog_ConTablock = COUNT(*) FROM sys.fn_dblog(NULL, NULL);
GO
-- ^ Compará los dos conteos: con TABLOCK el log registra extensiones, no filas.
--   Y como va en transacción: si el INSERT falla, el TRUNCATE también se
--   revierte — la tabla NUNCA queda vacía a media carga.

-- Limpieza
DROP TABLE IF EXISTS etl.EntregasRecarga;
GO

/* =============================================================================
   RESUMEN DE LA CARD
   - LoadHash: 1 comparación binaria en vez de N columnas con lío de NULLs.
   - CONCAT_WS('|') siempre — sin separador hay colisiones; pipe trailing es bug.
   - Normalizá (UPPER/TRIM) ANTES de hashear, en ambos lados, desde el día 1.
   - CONCAT_WS se salta NULLs: centinela si la posición importa.
   - CONCAT_WS trunca a 8000 sin MAX: castea UNA columna a varchar(MAX).
   - Índice UNIQUE filtrado WHERE DimEnd IS NULL: una vigente por BK, garantizado.
   - TRUNCATE + INSERT WITH(TABLOCK) en TRAN: recarga atómica con minimal logging.
   ============================================================================= */
