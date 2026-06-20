/* =============================================================================
   CARD #3 — TRY/CATCH + XACT_ABORT + THROW: la plantilla del SP de ETL
   =============================================================================
   Nivel: 200-300 | Demo: ~5 min | Fuente: patrón de un EDW de producción

   Incluye:
     A. La mesa: etl.LiquidacionMensual con la liquidación de abril ya cargada
     B. El anti-patrón: BEGIN TRAN + error + COMMIT... y COMITEA A MEDIAS
        (con XACT_ABORT OFF, un error statement-level NO detiene el batch)
     C. El fix de una línea: SET XACT_ABORT ON — todo o nada, de verdad
     D. RAISERROR vs THROW: uno disfraza el error de 50000, el otro re-lanza
        el original (+ la trampa del ';' antes de THROW)
     E. El log que se borra a sí mismo: registrar el error DENTRO de la
        transacción es regalárselo al ROLLBACK
     F. LA PLANTILLA — el SP completo, corrida OK y corrida con fallo

   Fabric: ⚠️  TRY/CATCH y THROW funcionan en Warehouse; transacciones
               multi-statement sí (snapshot isolation). Validar el
               comportamiento de XACT_ABORT y XACT_STATE() antes de portar.
   ============================================================================= */

USE MuuSQL_DW;
GO

-- Reset de la demo (re-ejecutable)
DROP TABLE IF EXISTS etl.LiquidacionMensual;
CREATE TABLE etl.LiquidacionMensual (
    ProductorID         INT           NOT NULL,
    Mes                 CHAR(6)       NOT NULL,
    LitrosTotales       DECIMAL(12,2) NOT NULL,
    MontoBonificaciones DECIMAL(12,2) NOT NULL,
    CONSTRAINT PK_LiquidacionMensual PRIMARY KEY (ProductorID, Mes)
);
DELETE FROM etl.EjecucionesLog WHERE Proceso IN ('usp_LiquidarMes', 'demo_log');
GO

/* =============================================================================
   A. LA MESA — la liquidación de abril, cargada y sana
      (bonificación orgánica: litros del mes x monto por litro del concepto ORG)
   ============================================================================= */

INSERT INTO etl.LiquidacionMensual (ProductorID, Mes, LitrosTotales, MontoBonificaciones)
SELECT e.ProductorID, '202604',
       SUM(e.Litros),
       SUM(e.Litros) * b.MontoPorLitro
FROM fact.Entregas AS e
INNER JOIN dim.Productores AS p
    ON p.ProductorID = e.ProductorID AND p.DimEnd IS NULL
CROSS JOIN cfg.Bonificaciones AS b
WHERE b.Codigo = 'ORG'
  AND p.CertificacionOrganica = 1
  AND e.FechaID BETWEEN 20260401 AND 20260430
GROUP BY e.ProductorID, b.MontoPorLitro;

SELECT LiquidacionesAbril = COUNT(*) FROM etl.LiquidacionMensual WHERE Mes = '202604';
GO

/* =============================================================================
   B. EL ANTI-PATRÓN — "le puse transacción, estoy cubierto"
      Recálculo de abril: DELETE + INSERT dentro de un BEGIN TRAN. ¿Qué puede
      salir mal? Que el INSERT truene... y el COMMIT corra igual.
   ============================================================================= */
BEGIN TRAN;

    DELETE FROM etl.LiquidacionMensual WHERE Mes = '202604';

    INSERT INTO etl.LiquidacionMensual (ProductorID, Mes, LitrosTotales, MontoBonificaciones)
    SELECT e.ProductorID, '202604',
           SUM(e.Litros),
           SUM(e.Litros) * b.MontoPorLitro
    FROM fact.Entregas AS e
    INNER JOIN dim.Productores AS p
        ON p.ProductorID = e.ProductorID AND p.DimEnd IS NULL
    CROSS JOIN cfg.Bonificaciones AS b   -- 💥 se perdió el WHERE b.Codigo = 'ORG':
    WHERE p.CertificacionOrganica = 1    --    6 conceptos -> 6 filas por productor-mes
      AND e.FechaID BETWEEN 20260401 AND 20260430
    GROUP BY e.ProductorID, b.MontoPorLitro;

COMMIT TRAN;   -- <- y ESTO corre. Con XACT_ABORT OFF (el default), el error
               --    2627 (PK duplicada) mata el statement, NO el batch.
               --    El COMMIT comitea lo que sobrevivió: el DELETE.
GO

-- Nota: la CLASE del error importa. Una constraint violada (2627) termina solo
-- el statement; un error de conversión (245) habría abortado el batch completo
-- y revertido la TRAN él solo, aun con XACT_ABORT OFF. Lotería por clase de
-- error — documentada en Sommarskog, "Error and Transaction Handling in SQL Server".

SELECT LiquidacionesAbril = COUNT(*) FROM etl.LiquidacionMensual WHERE Mes = '202604';
-- ^ 0 filas. La liquidación de abril DESAPARECIÓ, con transacción y todo.
--   Eso encontramos en el EDW: TRANs decorativas que comitean cargas a medias.
GO

/* =============================================================================
   C. EL FIX DE UNA LÍNEA — SET XACT_ABORT ON
      Cualquier error de runtime aborta el batch Y revierte la transacción.
      Todo o nada, de verdad. (Y de paso cubre lo que TRY/CATCH no ve:
      un timeout del cliente no entra al CATCH, pero con XACT_ABORT ON
      no deja la transacción abierta sosteniendo locks.)
   ============================================================================= */

-- Reponemos abril (mismo INSERT de la sección A):
INSERT INTO etl.LiquidacionMensual (ProductorID, Mes, LitrosTotales, MontoBonificaciones)
SELECT e.ProductorID, '202604', SUM(e.Litros), SUM(e.Litros) * b.MontoPorLitro
FROM fact.Entregas AS e
INNER JOIN dim.Productores AS p
    ON p.ProductorID = e.ProductorID AND p.DimEnd IS NULL
CROSS JOIN cfg.Bonificaciones AS b
WHERE b.Codigo = 'ORG' AND p.CertificacionOrganica = 1
  AND e.FechaID BETWEEN 20260401 AND 20260430
GROUP BY e.ProductorID, b.MontoPorLitro;
GO

-- El MISMO batch de la sección B, con una línea más:
SET XACT_ABORT ON;

BEGIN TRAN;

    DELETE FROM etl.LiquidacionMensual WHERE Mes = '202604';

    INSERT INTO etl.LiquidacionMensual (ProductorID, Mes, LitrosTotales, MontoBonificaciones)
    SELECT e.ProductorID, '202604',
           SUM(e.Litros),
           SUM(e.Litros) * b.MontoPorLitro
    FROM fact.Entregas AS e
    INNER JOIN dim.Productores AS p
        ON p.ProductorID = e.ProductorID AND p.DimEnd IS NULL
    CROSS JOIN cfg.Bonificaciones AS b   -- 💥 el mismo filtro perdido -> mismo 2627
    WHERE p.CertificacionOrganica = 1
      AND e.FechaID BETWEEN 20260401 AND 20260430
    GROUP BY e.ProductorID, b.MontoPorLitro;

COMMIT TRAN;   -- nunca llega: el error abortó el batch y revirtió TODO
GO

SELECT LiquidacionesAbril    = (SELECT COUNT(*) FROM etl.LiquidacionMensual WHERE Mes = '202604'),
       TransaccionesAbiertas = @@TRANCOUNT;
-- ^ Abril intacto (el DELETE se revirtió) y @@TRANCOUNT = 0: nada quedó colgado.
GO
SET XACT_ABORT OFF;   -- (volvemos al default para las secciones siguientes)
GO

/* =============================================================================
   D. RAISERROR vs THROW — no disfracés el error
   ============================================================================= */

-- Lo que hace medio mundo en el CATCH:
BEGIN TRY
    SELECT Resultado = CONVERT(INT, 'dato sucio');
END TRY
BEGIN CATCH
    RAISERROR ('La carga falló', 16, 1);
END CATCH;
-- ^ El orquestador recibe: error 50000, "La carga falló", línea del RAISERROR.
--   ¿Cuál era el error real? ¿En qué línea? Misterio. A las 2am, misterio caro.
GO

-- Lo que debería hacer:
BEGIN TRY
    SELECT Resultado = CONVERT(INT, 'dato sucio');
END TRY
BEGIN CATCH
    THROW;   -- re-lanza el ORIGINAL: error 245, mensaje completo, línea real
END CATCH;
GO

-- La trampa del punto y coma. 'ROLLBACK TRAN' acepta un nombre de transacción
-- opcional, así que 'THROW' en la línea siguiente, SIN ';' antes, se lee como ese
-- nombre: "ROLLBACK TRAN THROW". Esto compila y es un bug. Corrélo y mirá el error:
BEGIN TRAN;
ROLLBACK TRAN
THROW;
-- ^ NO re-lanza nada. Devuelve:
--   Msg 6401: Cannot roll back THROW. No transaction or savepoint of that name was found.
--   THROW se tragó como nombre de transacción inexistente; el ROLLBACK falla con un
--   6401 ajeno a la falla real y, peor, la transacción NO se revierte. Adentro de un
--   CATCH, ese 6401 tapa el error original que THROW debía re-lanzar.
IF @@TRANCOUNT > 0 ROLLBACK TRAN;   -- limpieza: la TRAN quedó abierta tras el 6401
GO
-- La regla: THROW siempre precedido de ';' (o terminá el statement anterior).
-- El THROW; correcto, dentro de un CATCH, es el de la sección D de arriba.

/* =============================================================================
   E. EL LOG QUE SE BORRA A SÍ MISMO
      Registrar el error DENTRO de la transacción = regalárselo al ROLLBACK.
   ============================================================================= */

BEGIN TRAN;
    -- "registramos el fallo" (dentro de la TRAN, como hace el SP ingenuo):
    INSERT INTO etl.EjecucionesLog (Proceso, Estado, Mensaje)
    VALUES ('demo_log', 'ERROR', 'este registro no va a sobrevivir');
ROLLBACK TRAN;

SELECT FilasDeLog = COUNT(*) FROM etl.EjecucionesLog WHERE Proceso = 'demo_log';
-- ^ 0. El ROLLBACK se llevó el log del error junto con la carga.
--   En el EDW real: "el job falló tres noches y el log decía que nunca corrió".
GO

/* =============================================================================
   F. LA PLANTILLA — todo junto, en el orden correcto
   ============================================================================= */

CREATE OR ALTER PROCEDURE etl.usp_LiquidarMes
    @Mes          CHAR(6),
    @SimularFallo BIT = 0
AS
SET NOCOUNT ON;
SET XACT_ABORT ON;          -- primera línea de TODO SP de ETL. No es opcional.

DECLARE @EjecucionID INT, @Filas INT;

-- 1. Log de inicio: FUERA de la transacción (sobrevive a cualquier rollback)
INSERT INTO etl.EjecucionesLog (Proceso) VALUES (OBJECT_NAME(@@PROCID));
SET @EjecucionID = SCOPE_IDENTITY();

BEGIN TRY
    BEGIN TRAN;

        DELETE FROM etl.LiquidacionMensual WHERE Mes = @Mes;

        INSERT INTO etl.LiquidacionMensual (ProductorID, Mes, LitrosTotales, MontoBonificaciones)
        SELECT e.ProductorID, @Mes,
               SUM(e.Litros),
               SUM(e.Litros) * b.MontoPorLitro
        FROM fact.Entregas AS e
        INNER JOIN dim.Productores AS p
            ON p.ProductorID = e.ProductorID AND p.DimEnd IS NULL
        CROSS JOIN cfg.Bonificaciones AS b
        WHERE b.Codigo = 'ORG'
          AND p.CertificacionOrganica = 1
          AND e.FechaID BETWEEN CONVERT(INT, @Mes + '01') AND CONVERT(INT, @Mes + '31')
        GROUP BY e.ProductorID, b.MontoPorLitro;

        SET @Filas = @@ROWCOUNT;

        IF @SimularFallo = 1
            SELECT Resultado = CONVERT(INT, 'dato sucio del origen');   -- 💥

    COMMIT TRAN;

    -- 2. Log de éxito: después del COMMIT
    UPDATE etl.EjecucionesLog
    SET Fin = SYSDATETIME(), FilasAfectadas = @Filas, Estado = 'OK'
    WHERE EjecucionID = @EjecucionID;
END TRY
BEGIN CATCH
    -- 3. Primero salir de la transacción (con XACT_ABORT ON llega "doomed":
    --    XACT_STATE() = -1, no se puede ni escribir hasta hacer ROLLBACK)
    IF XACT_STATE() <> 0
        ROLLBACK TRAN;

    -- 4. DESPUÉS del rollback, registrar el error (sección E: nunca antes)
    UPDATE etl.EjecucionesLog
    SET Fin = SYSDATETIME(), Estado = 'ERROR',
        Mensaje = CONCAT('Error ', ERROR_NUMBER(),
                         ' (línea ', ERROR_LINE(), '): ', ERROR_MESSAGE())
    WHERE EjecucionID = @EjecucionID;

    -- 5. Re-lanzar el ORIGINAL para que el orquestador se entere (sección D)
    THROW;
END CATCH;
GO

-- Corrida feliz: liquida mayo 2026
EXEC etl.usp_LiquidarMes @Mes = '202605';
GO

-- Corrida con fallo: el dato sucio aparece a media carga
EXEC etl.usp_LiquidarMes @Mes = '202605', @SimularFallo = 1;
GO
-- ^ El error 245 llega completo a SSMS (al orquestador), con línea real.

-- El estado final cuenta toda la historia:
SELECT EjecucionID, Proceso, Inicio, Fin, FilasAfectadas, Estado, Mensaje
FROM etl.EjecucionesLog
WHERE Proceso = 'usp_LiquidarMes'
ORDER BY EjecucionID;
-- ^ Una fila OK y una fila ERROR con el detalle. El log sobrevivió al rollback.

SELECT Mes, Liquidaciones = COUNT(*)
FROM etl.LiquidacionMensual
GROUP BY Mes
ORDER BY Mes;
-- ^ Y mayo sigue intacto: la corrida fallida se revirtió completa,
--   la corrida buena quedó. Todo o nada.
GO

/* =============================================================================
   RESUMEN DE LA CARD
   - BEGIN TRAN sin XACT_ABORT ON es decorativo: un error statement-level
     deja que el COMMIT comitee la carga a medias.
   - SET XACT_ABORT ON: primera línea de todo SP de ETL. Todo o nada,
     incluso ante timeouts que TRY/CATCH no atrapa.
   - THROW re-lanza el error original (número, mensaje, línea);
     RAISERROR lo disfraza de 50000. Y THROW siempre con ';' antes.
   - El log del error se escribe DESPUÉS del ROLLBACK — dentro de la
     transacción, el rollback se lo lleva.
   - En el CATCH: IF XACT_STATE() <> 0 ROLLBACK, y solo entonces escribir.
   ============================================================================= */
