/* =============================================================================
   CARD #5 — Window frames: las dos trampas del frame que nadie escribió
   =============================================================================
   Nivel: 300 | Demo: ~6 min | Fuente: patrón de un EDW de producción

   Incluye:
     A. El síntoma: el acumulado que adivina el futuro (AM ya incluye PM)
     B. Trampa 1: ORDER BY sin frame = RANGE ... CURRENT ROW, y RANGE
        cuenta EMPATES. Fix: ROWS explícito + desempate hasta llave única
     C. La factura histórica: en row mode, RANGE arma Window Spool en DISCO
        (Worktable, un scan POR GRUPO DE PEERS); ROWS corre en memoria.
        En 2019+ el batch-mode Window Aggregate borra la diferencia — la
        demo muestra ambos mundos viajando a 2008 con COMPATIBILITY_LEVEL
     D. El patrón fino: ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING —
        ¿con cuál entrega cruzó cada productor la cuota de 5,000 L?
        (+ mini-trampa: frame vacío en la primera fila = NULL)
     E. Trampa 2: LAST_VALUE con frame default devuelve... la fila actual.
        Fix: frame completo, o FIRST_VALUE con ORDER BY DESC (sin trampa)

   Fabric: ✅  ROWS/RANGE, LAST_VALUE y los frames corren idéntico en
               Warehouse. El costo relativo puede variar (motor distribuido),
               pero la SEMÁNTICA — las dos trampas — es la misma.
               (La máquina del tiempo de C es solo-SQL-Server: en Fabric
               no hay COMPATIBILITY_LEVEL que bajar.)

   Re-ejecutable: puro SELECT salvo la sección C, que baja y restaura el
   COMPATIBILITY_LEVEL de la BD (verificá el nivel de vuelta si la cortás
   a medias).
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. EL SÍNTOMA — el acumulado de litros del mes, productor P0007
      La consulta que todos escribimos primero:
   ============================================================================= */

SELECT e.FechaID, e.Turno, e.Litros,
       Acumulado = SUM(e.Litros) OVER (PARTITION BY e.ProductorID
                                       ORDER BY e.FechaID)
FROM fact.Entregas   AS e
JOIN dim.Productores AS p ON p.ProductorID = e.ProductorID
WHERE p.CodigoProductor = 'P0007' AND p.DimEnd IS NULL
  AND e.FechaID BETWEEN 20260501 AND 20260505
ORDER BY e.FechaID, e.Turno;
GO
-- ^ Mirá los pares de filas: el turno 1 (AM) y el turno 2 (PM) del MISMO día
--   traen el MISMO acumulado. El acumulado de la mañana ya incluye la leche
--   de la tarde... que todavía no se ordeñó. El running total adivina.

/* =============================================================================
   B. TRAMPA 1 — el frame que nadie escribió
      Un OVER con ORDER BY y sin frame NO es "hasta la fila actual". Es:
         RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
      y RANGE no corta en la fila actual: corta en el último EMPATE del
      ORDER BY. Los dos turnos comparten FechaID -> son peers -> entran juntos.
   ============================================================================= */

SELECT e.FechaID, e.Turno, e.Litros,
       -- lo que escribimos (default = RANGE: empates incluidos):
       AcumRange = SUM(e.Litros) OVER (PARTITION BY e.ProductorID
                                       ORDER BY e.FechaID),
       -- lo que queríamos (ROWS + desempate hasta llave única):
       AcumRows  = SUM(e.Litros) OVER (PARTITION BY e.ProductorID
                                       ORDER BY e.FechaID, e.Turno
                                       ROWS BETWEEN UNBOUNDED PRECEDING
                                                AND CURRENT ROW)
FROM fact.Entregas   AS e
JOIN dim.Productores AS p ON p.ProductorID = e.ProductorID
WHERE p.CodigoProductor = 'P0007' AND p.DimEnd IS NULL
  AND e.FechaID BETWEEN 20260501 AND 20260505
ORDER BY e.FechaID, e.Turno;
GO
-- ^ Dos arreglos en AcumRows, y los dos importan:
--   1. ROWS: el frame corta en la fila actual, no en el último empate.
--   2. ORDER BY FechaID, Turno: con ROWS, el orden debe ser DETERMINÍSTICO.
--      (FechaID, ProductorID, Turno) es la PK -> dentro de la partición,
--      (FechaID, Turno) es único. Si el orden deja empates, "fila actual"
--      es ambiguo y el acumulado puede cambiar entre ejecuciones.

/* =============================================================================
   C. LA FACTURA HISTÓRICA — RANGE se pagaba en tempdb (y a veces todavía)
      En ROW MODE, RANGE necesita ver TODOS los peers antes de emitir la
      fila -> Window Spool respaldado en disco (Worktable). ROWS con
      UNBOUNDED PRECEDING acumula en memoria (fast-track).
      Desde SQL 2019 (compat 150+), el operador batch-mode "Window
      Aggregate" resuelve RANGE sin spool y la diferencia DESAPARECE.
      Mismo cálculo, año 2025 completo (~2.2M filas en escala FULL),
      primero como corre hoy y luego forzando el motor viejo:
   ============================================================================= */

SET STATISTICS TIME, IO ON;
GO

-- 1) El motor moderno (batch mode): RANGE y ROWS, Worktable en 0 en ambos.
--    El plan usa "Window Aggregate" (batch mode) en lugar de Window Spool.
SELECT MaxAcum = MAX(t.Acum)
FROM (SELECT Acum = SUM(Litros) OVER (PARTITION BY ProductorID
                                      ORDER BY FechaID)
      FROM fact.Entregas
      WHERE FechaID BETWEEN 20250101 AND 20251231) AS t;
GO

SELECT MaxAcum = MAX(t.Acum)
FROM (SELECT Acum = SUM(Litros) OVER (PARTITION BY ProductorID
                                      ORDER BY FechaID, Turno
                                      ROWS BETWEEN UNBOUNDED PRECEDING
                                               AND CURRENT ROW)
      FROM fact.Entregas
      WHERE FechaID BETWEEN 20250101 AND 20251231) AS t;
GO

-- 2) LA MÁQUINA DEL TIEMPO: viajamos a 2008 bajando el compat level.
--    Así corría este mismo query cuando las window functions con frame
--    eran nuevas (y así corre hoy en cualquier BD con compat heredado):
ALTER DATABASE MuuSQL_DW SET COMPATIBILITY_LEVEL = 100;   -- SQL 2008
GO

SELECT MaxAcum = MAX(t.Acum)
FROM (SELECT Acum = SUM(Litros) OVER (PARTITION BY ProductorID
                                      ORDER BY FechaID)
      FROM fact.Entregas
      WHERE FechaID BETWEEN 20250101 AND 20251231) AS t;  -- RANGE, row mode
GO

SELECT MaxAcum = MAX(t.Acum)
FROM (SELECT Acum = SUM(Litros) OVER (PARTITION BY ProductorID
                                      ORDER BY FechaID, Turno
                                      ROWS BETWEEN UNBOUNDED PRECEDING
                                               AND CURRENT ROW)
      FROM fact.Entregas
      WHERE FechaID BETWEEN 20250101 AND 20251231) AS t;  -- ROWS, row mode
GO

ALTER DATABASE MuuSQL_DW SET COMPATIBILITY_LEVEL = 160;   -- <- de vuelta a casa
GO                                                        --    (ajustá a tu versión)

SET STATISTICS TIME, IO OFF;
GO
-- ^ En el panel Messages, compará la tabla 'Worktable' del par (2).
--   Números reales de nuestra corrida (escala FULL, 2.2M filas):
--
--                      RANGE                       ROWS
--   Worktable          scan count 1,098,000        scan count 0
--                      10,989,008 logical reads    0 logical reads
--   CPU / elapsed      35,230 ms / 5,033 ms        7,573 ms / 1,151 ms
--
--   El scan count de RANGE no es un número cualquiera: 3,000 productores
--   x 366 fechas = 1,098,000 — UN scan del spool POR CADA GRUPO DE PEERS.
--   Esa es la mecánica de RANGE hecha visible: guardar los empates de cada
--   grupo en el Worktable y releerlos para emitir las filas.
--   ROWS también arma su Window Spool, pero en modo fast-track: en memoria,
--   y nunca lo relee (scan 0, reads 0).
--
--   En el par (1), batch mode: Worktable 0 en AMBOS y tiempos parejos —
--   el operador "Window Aggregate" le quitó el costo a RANGE.
--
--   Moraleja doble:
--   - La trampa de RENDIMIENTO de RANGE es condicional: row mode la cobra
--     (~4x acá), batch mode la perdona. No dependás del perdón: un compat
--     level heredado o un plan que no califica para batch mode la reviven.
--   - La trampa de CORRECTITUD (los empates de B) no tiene versión ni
--     modo: muerde igual en todos los motores.

/* =============================================================================
   D. EL PATRÓN FINO — el acumulado que EXCLUYE la fila actual
      Bonificación por volumen: ¿con cuál entrega exacta cruzó cada productor
      la cuota de 5,000 L en mayo? "Lo acumulado ANTES de esta entrega estaba
      por debajo, y CON esta entrega llegó."
   ============================================================================= */

DECLARE @Cuota DECIMAL(10,2) = 5000;

WITH Acumulados AS (
    SELECT e.ProductorID, e.FechaID, e.Turno, e.Litros,
           AcumAntes = SUM(e.Litros) OVER (PARTITION BY e.ProductorID
                                           ORDER BY e.FechaID, e.Turno
                                           ROWS BETWEEN UNBOUNDED PRECEDING
                                                    AND 1 PRECEDING),
           AcumCon   = SUM(e.Litros) OVER (PARTITION BY e.ProductorID
                                           ORDER BY e.FechaID, e.Turno
                                           ROWS BETWEEN UNBOUNDED PRECEDING
                                                    AND CURRENT ROW)
    FROM fact.Entregas AS e
    WHERE e.FechaID BETWEEN 20260501 AND 20260531
)
SELECT TOP (10)
       p.CodigoProductor, p.Categoria, a.FechaID, a.Turno, a.Litros,
       AcumAntes = ISNULL(a.AcumAntes, 0),   -- <- primera fila: frame vacío
       a.AcumCon
FROM Acumulados      AS a
JOIN dim.Productores AS p ON p.ProductorID = a.ProductorID
WHERE ISNULL(a.AcumAntes, 0) < @Cuota
  AND a.AcumCon >= @Cuota
ORDER BY a.FechaID, a.Turno;
GO
-- ^ Exactamente UNA fila por productor: la entrega que cruzó la línea.
--   Sin self-join "todas mis entregas anteriores", sin subconsulta por fila.
--
--   Mini-trampa del 1 PRECEDING: en la PRIMERA fila de cada partición el
--   frame queda VACÍO y el SUM devuelve NULL (no 0). Si la primera entrega
--   del mes ya cruza la cuota, sin ISNULL el predicado la pierde.
--
--   En el EDW que auditamos, este frame calculaba la antigüedad acumulada
--   en puestos ANTERIORES al actual, por empleado. Mismo frame, otro dominio.

-- ¿Cuántos cruzaron la cuota en mayo?
WITH Acumulados AS (
    SELECT e.ProductorID,
           AcumAntes = SUM(e.Litros) OVER (PARTITION BY e.ProductorID
                                           ORDER BY e.FechaID, e.Turno
                                           ROWS BETWEEN UNBOUNDED PRECEDING
                                                    AND 1 PRECEDING),
           AcumCon   = SUM(e.Litros) OVER (PARTITION BY e.ProductorID
                                           ORDER BY e.FechaID, e.Turno
                                           ROWS BETWEEN UNBOUNDED PRECEDING
                                                    AND CURRENT ROW)
    FROM fact.Entregas AS e
    WHERE e.FechaID BETWEEN 20260501 AND 20260531
)
SELECT ProductoresQueCruzaron = COUNT(*)
FROM Acumulados
WHERE ISNULL(AcumAntes, 0) < 5000 AND AcumCon >= 5000;
GO

/* =============================================================================
   E. TRAMPA 2 — LAST_VALUE no es "el último"
      "Junto a cada precio del 2026, mostrame el precio de cierre del
      semestre de su categoría." Suena a LAST_VALUE. Mirá el default:
   ============================================================================= */

-- ^ Cierre_MAL == PrecioLitro, fila por fila. No es un bug del motor: el
--   frame default TERMINA en la fila actual, y "el último valor de un frame
--   que termina en la fila actual" es... la fila actual. LAST_VALUE con
--   default es un SELECT de la propia columna, caro.
--
--   FIRST_VALUE no tiene esta trampa: el frame default EMPIEZA en
--   UNBOUNDED PRECEDING, que es justo donde FIRST_VALUE mira. Por eso
--   Cierre_ALT (FIRST_VALUE + ORDER BY DESC) da el cierre correcto sin
--   escribir frame. El EDW auditado usaba la tercera vía:
--   ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING ("el más reciente
--   de aquí en adelante") para el nombre vigente de cada empacadora.

/* =============================================================================
   RESUMEN DE LA CARD
   - ORDER BY sin frame = RANGE ... CURRENT ROW: el frame lo escribió SQL
     Server por vos, y RANGE incluye los EMPATES del ORDER BY.
   - ROWS + desempate hasta llave única: acumulado correcto y determinístico.
   - En row mode, RANGE se paga en tempdb (Window Spool / Worktable); ROWS
     corre en memoria. Batch mode (2019+) perdona el costo — no dependás
     del perdón.
   - ROWS ... AND 1 PRECEDING: "todo lo anterior SIN la fila actual".
     Primera fila = frame vacío = NULL -> ISNULL(..., 0).
   - LAST_VALUE con frame default devuelve la fila actual. Frame completo,
     o FIRST_VALUE con ORDER BY DESC, que no tiene la trampa.
   - Fabric ✅: misma semántica, mismas trampas, mismo fix.
   ============================================================================= */
