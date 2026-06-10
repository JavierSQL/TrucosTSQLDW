/* =============================================================================
   CARD #4 — LEAD/LAG: vigencias sin self-join (y sin fecha de fin que mantener)
   =============================================================================
   Nivel: 300 | Demo: ~4 min | Fuente: patrón de un EDW de producción (multi-moneda)

   Incluye:
     A. El contexto: dim.PreciosLitro solo guarda VigenciaDesde — a propósito
     B. El anti-patrón: subconsulta correlacionada para "la siguiente fila"
     C. El truco: LEAD() — el fin de vigencia derivado, no almacenado
     D. La liquidación de junio: range join semiabierto contra fact.Entregas
     E. Trampa 1: la vigencia abierta — LEAD sin tercer argumento + BETWEEN
        bota las entregas del 16 al 30 de junio (¡incluida la de hoy!)
     F. Trampa 2: cerrado vs semiabierto — el "-1 día" abre huecos con horas
     G. Trampa 3: sin PARTITION BY, la categoría B cierra los precios de la A
     H. Bonus LAG: el mayor aumento de precio quincena a quincena

   Fabric: ✅  LEAD/LAG y window functions corren idéntico en Warehouse y
               SQL endpoint. Este truco viaja completo.

   Demo de solo lectura: puro SELECT, F5 sin reset.
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. EL CONTEXTO — la lista de precios solo dice cuándo EMPIEZA cada precio
      Precio por litro, por categoría (A/B/C), por quincena.
   ============================================================================= */

SELECT TOP (6) Categoria, VigenciaDesde, PrecioLitro
FROM dim.PreciosLitro
WHERE Categoria = 'A'
ORDER BY VigenciaDesde DESC;
GO
-- ^ Solo VigenciaDesde. ¿Hasta cuándo rige cada precio? Nadie lo guardó.
--   Y NO es un descuido: si guardás Desde Y Hasta, tarde o temprano alguien
--   inserta el precio nuevo y olvida cerrar el anterior. El fin de vigencia
--   correcto siempre se puede DERIVAR: es el inicio del siguiente.

/* =============================================================================
   B. EL ANTI-PATRÓN — "buscame el primer precio posterior de mi categoría"
      La versión pre-2012: subconsulta correlacionada (o su gemelo, el
      self-join triangular). Funciona... tocando la tabla una vez POR FILA.
   ============================================================================= */

SET STATISTICS IO ON;
GO

SELECT p1.Categoria, p1.VigenciaDesde, p1.PrecioLitro,
       VigenciaHasta = DATEADD(DAY, -1,
           (SELECT MIN(p2.VigenciaDesde)
            FROM dim.PreciosLitro AS p2
            WHERE p2.Categoria     = p1.Categoria
              AND p2.VigenciaDesde > p1.VigenciaDesde))
FROM dim.PreciosLitro AS p1
ORDER BY p1.Categoria, p1.VigenciaDesde;
GO
-- ^ Mirá el panel Messages: dim.PreciosLitro aparece DOS veces, con
--   scan count alto en la segunda referencia (una búsqueda por fila).
--   Acá son 360 filas y ni se siente. Con la tabla de tasas de cambio de
--   un ERP multi-país, sí se siente. Y leerlo cuesta más que correrlo.

/* =============================================================================
   C. EL TRUCO — LEAD(): la "siguiente fila" es una función, no un join
   ============================================================================= */

SELECT Categoria, VigenciaDesde, PrecioLitro,
       VigenciaHasta = DATEADD(DAY, -1,
           LEAD(VigenciaDesde) OVER (PARTITION BY Categoria
                                     ORDER BY VigenciaDesde))
FROM dim.PreciosLitro
ORDER BY Categoria, VigenciaDesde;
GO
-- ^ Mismas filas, UNA pasada sobre la tabla (scan count 1, una referencia).
--   PARTITION BY Categoria = "la siguiente DE MI categoría".
--   En el EDW que auditamos, este patrón cerraba las vigencias de salarios
--   mínimos y de tasas de cambio. Mismo truco, dos dominios.

SET STATISTICS IO OFF;
GO

/* =============================================================================
   D. LA LIQUIDACIÓN — valuar las entregas de junio 2026 al precio vigente
      Range join SEMIABIERTO: Fecha >= Desde AND Fecha < FinExclusivo.
      El tercer argumento de LEAD le pone fin a la vigencia abierta.
   ============================================================================= */

WITH Vigencias AS (
    SELECT Categoria, PrecioLitro, VigenciaDesde,
           FinExclusivo = LEAD(VigenciaDesde, 1, '9999-12-31')
                          OVER (PARTITION BY Categoria ORDER BY VigenciaDesde)
    FROM dim.PreciosLitro
)
SELECT p.Categoria,
       Entregas = COUNT_BIG(*),
       Litros   = SUM(e.Litros),
       Monto    = SUM(CAST(e.Litros * v.PrecioLitro AS DECIMAL(18,2)))
FROM fact.Entregas   AS e
JOIN dim.Fechas      AS f ON f.FechaID     = e.FechaID
JOIN dim.Productores AS p ON p.ProductorID = e.ProductorID
JOIN Vigencias       AS v ON v.Categoria   = p.Categoria
                         AND f.Fecha >= v.VigenciaDesde
                         AND f.Fecha <  v.FinExclusivo
WHERE e.FechaID BETWEEN 20260601 AND 20260630
GROUP BY p.Categoria
ORDER BY p.Categoria;
GO

-- Sanity check: cada entrega encontró EXACTAMENTE un precio
SELECT EntregasJunio = COUNT_BIG(*)
FROM fact.Entregas
WHERE FechaID BETWEEN 20260601 AND 20260630;
GO
-- ^ Este total debe calzar con la suma de la columna Entregas de arriba.
--   Si la valuación trae más filas, hay vigencias traslapadas; si trae
--   menos, hay huecos. Las trampas que siguen producen el "menos".

/* =============================================================================
   E. TRAMPA 1 — la vigencia abierta no tiene "siguiente"
      LEAD sin tercer argumento devuelve NULL en la última fila de cada
      partición. Y contra NULL, ni BETWEEN ni < comparan: la vigencia
      ACTUAL desaparece de la liquidación.
   ============================================================================= */

WITH Vigencias AS (
    SELECT Categoria, PrecioLitro, VigenciaDesde,
           VigenciaHasta = DATEADD(DAY, -1,
               LEAD(VigenciaDesde)        -- <- sin default: la abierta = NULL
               OVER (PARTITION BY Categoria ORDER BY VigenciaDesde))
    FROM dim.PreciosLitro
)
SELECT EntregasValuadas = COUNT_BIG(*)
FROM fact.Entregas   AS e
JOIN dim.Fechas      AS f ON f.FechaID     = e.FechaID
JOIN dim.Productores AS p ON p.ProductorID = e.ProductorID
JOIN Vigencias       AS v ON v.Categoria   = p.Categoria
                         AND f.Fecha BETWEEN v.VigenciaDesde AND v.VigenciaHasta
WHERE e.FechaID BETWEEN 20260601 AND 20260630;
GO
-- ^ Comparalo con EntregasJunio: falta TODO el 16-30 de junio — la quincena
--   del precio vigente, la que está corriendo AHORA. Sin error, sin aviso:
--   la liquidación sale "completa" y corta. El que factura menos lo nota;
--   el ETL no.
--
--   El fix es el tercer argumento que casi nadie usa:
--      LEAD(VigenciaDesde, 1, '9999-12-31')
--   (offset 1, default '9999-12-31'): la vigencia abierta termina "nunca",
--   y el range join la encuentra. Es lo que hicimos en D.

/* =============================================================================
   F. TRAMPA 2 — cerrado vs semiabierto: el "-1 día" presume fechas sin hora
      Con DATE funciona. El día que la columna sea DATETIME (un corte de
      precios a media mañana), el intervalo cerrado deja un HUECO.
   ============================================================================= */

WITH Cortes AS (
    SELECT CorteDesde = CAST(v.d AS DATETIME2(0))
    FROM (VALUES ('2026-06-01T00:00:00'),
                 ('2026-06-16T06:30:00')) AS v(d)   -- corte a media mañana
)
SELECT CorteDesde,
       HastaCerrado   = DATEADD(DAY, -1, LEAD(CorteDesde) OVER (ORDER BY CorteDesde)),
       FinExclusivo   =                  LEAD(CorteDesde) OVER (ORDER BY CorteDesde)
FROM Cortes;
GO
-- ^ Una entrega del 2026-06-15 a las 14:00:
--   - Cerrado:    no cae en la 1ª vigencia (terminó el 15 a las 06:30)
--                 ni en la 2ª (empieza el 16). HUECO de 17.5 horas.
--   - Semiabierto (>= Desde AND < FinExclusivo): cae en la 1ª. Sin hueco.
--
--   Regla: el límite EXCLUSIVO es el bueno para hacer join. El "hasta"
--   cerrado con -1 día es cosmético: solo para mostrar en pantalla,
--   y solo cuando el tipo es DATE.

/* =============================================================================
   G. TRAMPA 3 — sin PARTITION BY, la categoría B cierra los precios de la A
      Las tres categorías comparten fechas de corte (día 1 y 16). Sin
      partición, "la siguiente fila" es la MISMA fecha de otra categoría.
   ============================================================================= */

WITH SinParticion AS (
    SELECT Categoria, VigenciaDesde, PrecioLitro,
           VigenciaHasta = DATEADD(DAY, -1,
               LEAD(VigenciaDesde) OVER (ORDER BY VigenciaDesde))  -- <- ups
    FROM dim.PreciosLitro
)
SELECT VigenciasRotas = COUNT(*),
       Total          = (SELECT COUNT(*) FROM dim.PreciosLitro)
FROM SinParticion
WHERE VigenciaHasta < VigenciaDesde;
GO
-- ^ 240 de 360 vigencias "terminan" un día ANTES de empezar (la siguiente
--   fila tiene su misma fecha, de otra categoría: misma fecha - 1 < fecha).
--   En un range join eso no truena: simplemente no matchea, y las entregas
--   se caen calladitas. Mismo síntoma silencioso que la Trampa 1.
--
--   Regla: si la tabla tiene llave de negocio (acá Categoria), el OVER
--   sin PARTITION BY es sospechoso hasta que se demuestre lo contrario.

/* =============================================================================
   H. BONUS LAG — la misma ventana, mirando hacia atrás
      ¿Cuándo fue el mayor aumento de precio quincena a quincena?
   ============================================================================= */

WITH Cambios AS (
    SELECT Categoria, VigenciaDesde, PrecioLitro,
           PrecioAnterior = LAG(PrecioLitro)
                            OVER (PARTITION BY Categoria ORDER BY VigenciaDesde)
    FROM dim.PreciosLitro
)
SELECT TOP (5)
       Categoria, VigenciaDesde, PrecioAnterior, PrecioLitro,
       AumentoPct = CAST(100.0 * (PrecioLitro - PrecioAnterior)
                                / PrecioAnterior AS DECIMAL(5,2))
FROM Cambios
WHERE PrecioAnterior IS NOT NULL
ORDER BY AumentoPct DESC;
GO
-- ^ LEAD mira adelante (cerrar vigencias), LAG mira atrás (comparar contra
--   el valor anterior). En el EDW auditado, LAG/LEAD multi-columna detectaba
--   entradas, salidas y transferencias de empleados comparando cada corte
--   de planilla contra el anterior. Misma ventana, otro dominio.

/* =============================================================================
   RESUMEN DE LA CARD
   - Guardá solo VigenciaDesde; el fin se DERIVA con LEAD. Lo almacenado se
     desincroniza; lo derivado, no.
   - LEAD(col, 1, '9999-12-31'): el tercer argumento le pone fin a la
     vigencia abierta. Sin él, la quincena ACTUAL desaparece del join.
   - Range join semiabierto (>= Desde AND < FinExclusivo): inmune a horas,
     sin huecos. El "-1 día" es solo para mostrar.
   - PARTITION BY la llave de negocio, siempre: sin él, una categoría
     cierra las vigencias de otra y las filas se caen sin error.
   - LAG es la misma ventana mirando atrás: deltas, cambios, movimientos.
   - Fabric ✅: el truco viaja completo a Warehouse.
   ============================================================================= */
