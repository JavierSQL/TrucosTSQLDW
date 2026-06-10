/* =============================================================================
   CARD #6 — Outliers con STDEV + window: el Z-score en una pasada
   =============================================================================
   Nivel: 300 | Demo: ~5 min | Fuente: patrón de un EDW de producción

   Incluye:
     A. El caso: denuncia anónima — alguien agua la leche. El umbral fijo
        no sirve: 150 L es un día flojo para un categoría A y un milagro
        para un C. "Normal" no es un número, es una distribución.
     B. El anti-patrón: AVG/STDEV con GROUP BY + JOIN de vuelta. Correcto,
        pero son DOS pasadas sobre la fact (Messages lo delata).
     C. El truco: AVG/STDEV como window functions -> Z-score en UNA pasada.
        La grasa delata a los aguadores (~ -5σ); los litros apenas asoman.
     D. La partición ES la pregunta: PARTITION BY productor (contra su
        propia historia) encuentra el brote sanitario. Y el listón de 3σ
        se queda corto: con ~180,000 productor-mes, el azar regala unos
        cientos de falsos positivos a 3σ. El EDW auditado usaba >5σ.
     E. Trampas: STDEV = 0 -> divide por cero (NULLIF); un ORDER BY pegado
        en el OVER vuelve la desviación ACUMULADA (la card #5 ataca de
        nuevo); STDEV muestral vs STDEVP poblacional.

   Fabric: ✅  AVG/STDEV OVER (PARTITION BY) corren idéntico en Warehouse
               y SQL endpoint. Sin frames exóticos, sin features locales.

   Re-ejecutable: puro SELECT (la #Z temporal se recrea con DROP IF EXISTS).
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. EL CASO — llegó una denuncia anónima a la cooperativa: alguien está
      aguando la leche. 3,000 productores, ~11M entregas. ¿A quién revisamos?
      Primer intento: un umbral fijo.
   ============================================================================= */

-- "Marquen toda entrega que pase de 150 litros."
SELECT Entregas2025 = COUNT(*),
       Productores  = COUNT(DISTINCT e.ProductorID)
FROM fact.Entregas AS e
WHERE e.FechaID BETWEEN 20250101 AND 20251231
  AND e.Litros > 150;
GO
-- ^ Miles de entregas "sospechosas", cientos de productores. Casi todo
--   legítimo. ¿Por qué? Porque "normal" depende de quién entrega:

SELECT p.Categoria,
       Productores    = COUNT(DISTINCT e.ProductorID),
       LitrosPromedio = AVG(e.Litros),
       LitrosMaximo   = MAX(e.Litros)
FROM fact.Entregas   AS e
JOIN dim.Productores AS p ON p.ProductorID = e.ProductorID
WHERE p.DimEnd IS NULL
  AND e.FechaID BETWEEN 20250101 AND 20251231
GROUP BY p.Categoria
ORDER BY p.Categoria;
GO
-- ^ El umbral que delata a un C absuelve a un A. Lo que necesitamos no es
--   un número: es una DISTANCIA. ¿A cuántas desviaciones estándar está
--   este valor del promedio de su grupo? Eso es un Z-score:
--
--      Z = (valor - promedio del grupo) / desviación estándar del grupo

/* =============================================================================
   B. EL ANTI-PATRÓN — la estadística por grupo con GROUP BY + JOIN de vuelta
      Agregamos por productor-mes, calculamos promedio y desviación del
      grupo (categoría + mes) aparte, y joineamos. Funciona... mirá Messages.
   ============================================================================= */

SET STATISTICS IO ON;
GO

WITH PorMes AS (
    SELECT e.ProductorID,
           Mes       = e.FechaID / 100,        -- 20250315 / 100 = 202503
           LitrosMes = SUM(e.Litros),
           GrasaMes  = AVG(e.PctGrasa)
    FROM fact.Entregas AS e
    WHERE e.FechaID BETWEEN 20250101 AND 20251231
    GROUP BY e.ProductorID, e.FechaID / 100
),
Grupos AS (
    SELECT p.Categoria, m.Mes,
           GrasaProm = AVG(m.GrasaMes),
           GrasaDesv = STDEV(m.GrasaMes)
    FROM PorMes m
    JOIN dim.Productores AS p ON p.ProductorID = m.ProductorID
    WHERE p.DimEnd IS NULL
    GROUP BY p.Categoria, m.Mes
)
SELECT TOP (10)
       p.CodigoProductor, p.Categoria, m.Mes, m.GrasaMes,
       ZGrasa = CAST((m.GrasaMes - g.GrasaProm) / NULLIF(g.GrasaDesv, 0)
                     AS DECIMAL(6,2))
FROM PorMes m
JOIN dim.Productores AS p ON p.ProductorID = m.ProductorID AND p.DimEnd IS NULL
JOIN Grupos          AS g ON g.Categoria = p.Categoria AND g.Mes = m.Mes
ORDER BY ZGrasa;
GO
-- ^ El resultado ya canta (guardá esos códigos para C). El problema está
--   en Messages: fact.Entregas aparece DOS veces. Un CTE no se materializa
--   — se EXPANDE en cada referencia. 11M de filas leídas dos veces para
--   calcular una estadística del mismo conjunto.

/* =============================================================================
   C. EL TRUCO — AVG y STDEV también son window functions.
      PARTITION BY arma el grupo; cada fila se compara contra su grupo
      sin perder el detalle y sin segunda pasada.
   ============================================================================= */

WITH PorMes AS (
    SELECT e.ProductorID,
           Mes       = e.FechaID / 100,
           LitrosMes = SUM(e.Litros),
           GrasaMes  = AVG(e.PctGrasa)
    FROM fact.Entregas AS e
    WHERE e.FechaID BETWEEN 20250101 AND 20251231
    GROUP BY e.ProductorID, e.FechaID / 100
),
Zs AS (
    SELECT p.CodigoProductor, p.Categoria, m.Mes, m.LitrosMes, m.GrasaMes,
           ZLitros = (m.LitrosMes - AVG(m.LitrosMes) OVER (PARTITION BY p.Categoria, m.Mes))
                   / NULLIF(STDEV(m.LitrosMes) OVER (PARTITION BY p.Categoria, m.Mes), 0),
           ZGrasa  = (m.GrasaMes - AVG(m.GrasaMes) OVER (PARTITION BY p.Categoria, m.Mes))
                   / NULLIF(STDEV(m.GrasaMes) OVER (PARTITION BY p.Categoria, m.Mes), 0)
    FROM PorMes m
    JOIN dim.Productores AS p ON p.ProductorID = m.ProductorID
    WHERE p.DimEnd IS NULL
)
SELECT z.CodigoProductor, z.Categoria, z.Mes, z.LitrosMes, z.GrasaMes,
       ZLitros = CAST(z.ZLitros AS DECIMAL(6,2)),
       ZGrasa  = CAST(z.ZGrasa  AS DECIMAL(6,2))
FROM Zs AS z
WHERE z.ZGrasa < -3
ORDER BY z.Mes, z.ZGrasa;
GO

SET STATISTICS IO OFF;
GO
-- ^ Compará Messages con B: fact.Entregas aparece UNA vez. Mismo resultado,
--   la mitad del I/O.
--
--   Y el resultado cuenta la historia solo: 3 productores, marzo y abril
--   2025, grasa a ~-5σ de su grupo. El agua no trae grasa: subís litros,
--   diluís grasa. Fijate en ZLitros: positivo pero tímido — el factor
--   personal de cada productor (dentro de una categoría hay grandes y
--   chicos) esconde el volumen extra. Moraleja: elegí la métrica que la
--   adulteración distorsiona POR FÍSICA, no la que el negocio mira por
--   costumbre.

-- ¿Y dónde viven los tres? (los códigos salen del resultado anterior)
SELECT DISTINCT p.CodigoProductor, p.NombreProductor, f.NombreFinca
FROM dim.Productores AS p
JOIN dim.Fincas      AS f ON f.FincaID = p.FincaID
WHERE p.CodigoProductor IN ('P0101', 'P0404', 'P0555')
  AND p.DimEnd IS NULL;
GO
-- ^ Los tres en la finca Monte Cursor. Caso cerrado: era el tanque, no las
--   vacas. (En MuuSQL nadie confiesa, pero los datos mugen.)

/* =============================================================================
   D. LA PARTICIÓN ES LA PREGUNTA
      "¿Raro respecto a su categoría este mes?" -> PARTITION BY Categoria, Mes
      "¿Raro respecto a SU PROPIA historia?"    -> PARTITION BY ProductorID
      Mismo truco, otra pregunta: células somáticas (>800K/ml = alerta
      sanitaria). Historia completa, 60 meses.
   ============================================================================= */

DROP TABLE IF EXISTS #Z;

WITH PorMes AS (
    SELECT e.ProductorID,
           Mes         = e.FechaID / 100,
           CelulasProm = AVG(1.0 * e.CelulasSomaticas)   -- 1.0 *: AVG de INT trunca
    FROM fact.Entregas AS e
    GROUP BY e.ProductorID, e.FechaID / 100
)
SELECT m.ProductorID, m.Mes, m.CelulasProm,
       Z = (m.CelulasProm - AVG(m.CelulasProm) OVER (PARTITION BY m.ProductorID))
         / NULLIF(STDEV(m.CelulasProm) OVER (PARTITION BY m.ProductorID), 0)
INTO #Z
FROM PorMes AS m;
GO

-- ¿Cuántos "outliers" hay según dónde pongás el listón?
SELECT Banda = CASE WHEN Z > 5 THEN '1. mayor a 5σ'
                    WHEN Z > 4 THEN '2. entre 4σ y 5σ'
                    ELSE            '3. entre 3σ y 4σ' END,
       Casos = COUNT(*)
FROM #Z
WHERE Z > 3
GROUP BY CASE WHEN Z > 5 THEN '1. mayor a 5σ'
              WHEN Z > 4 THEN '2. entre 4σ y 5σ'
              ELSE            '3. entre 3σ y 4σ' END
ORDER BY Banda;
GO
-- ^ La banda de 3σ-4σ trae un montón de casos. ¿Brotes sanitarios? No:
--   ARITMÉTICA. Acá hay ~180,000 productor-mes (3,000 productores x 60
--   meses) y P(Z > 3) ~ 0.13% en una distribución normal. Solo el azar
--   ya te debe unos doscientos casos arriba de 3σ. El "3 sigma" de los
--   libros es una tasa de falsos positivos, no un umbral universal.
--   En el EDW que auditamos el listón de severidad máxima era Z > 5.

-- Los > 5σ, con nombre y apellido:
SELECT p.CodigoProductor, p.NombreProductor, z.Mes,
       CelulasPromedio = CAST(z.CelulasProm AS INT),
       Z               = CAST(z.Z AS DECIMAL(5,2))
FROM #Z AS z
JOIN dim.Productores AS p ON p.ProductorID = z.ProductorID AND p.DimEnd IS NULL
WHERE z.Z > 5
ORDER BY p.CodigoProductor, z.Mes;
GO
-- ^ Dos productores, septiembre y octubre 2024, células ~9x su nivel
--   normal: el brote sanitario, limpio y sin acompañantes.
--
--   Detalle fino: esos dos meses anómalos están DENTRO de la estadística
--   que los juzga — inflan su propio promedio y su propia desviación — y
--   aun así quedan a ~5σ. Con 2 meses raros de 60 el Z-score aguanta.
--   Si la anomalía fuera la MITAD de tu historia, se escondería sola
--   (masking): el Z-score detecta lo excepcional, no lo crónico.

/* =============================================================================
   E. LAS TRAMPAS
   ============================================================================= */

-- Trampa 1: STDEV = 0 -> divide por cero. Pasa más de lo que creés:
--           grupos chicos, valores redondeados, métricas "planas".
SELECT t.v,
       Z = (t.v - AVG(t.v) OVER ()) / STDEV(t.v) OVER ()
FROM (VALUES (5.0), (5.0), (5.0)) AS t(v);
GO
-- ^ Msg 8134: Divide by zero error encountered.
--   El fix es el NULLIF(..., 0) que venimos usando desde B:

SELECT t.v,
       Z = (t.v - AVG(t.v) OVER ()) / NULLIF(STDEV(t.v) OVER (), 0)
FROM (VALUES (5.0), (5.0), (5.0)) AS t(v);
GO
-- ^ Z = NULL, y el WHERE Z > 3 lo descarta solo — que es exactamente lo
--   que queremos: donde no hay varianza no hay outlier.
--   (Bonus: STDEV de UNA sola fila devuelve NULL, no 0 — la desviación
--   muestral necesita al menos dos valores. Esa ni necesita NULLIF.)

-- Trampa 2: el ORDER BY pegado. Copy-paste de un acumulado de la card #5
--           y el OVER quedó con ORDER BY. STDEV compila feliz...
WITH PorMes AS (
    SELECT Mes = e.FechaID / 100, LitrosMes = SUM(e.Litros)
    FROM fact.Entregas AS e
    WHERE e.ProductorID = (SELECT ProductorID FROM dim.Productores
                           WHERE CodigoProductor = 'P0007' AND DimEnd IS NULL)
      AND e.FechaID BETWEEN 20250101 AND 20251231
    GROUP BY e.FechaID / 100
)
SELECT m.Mes, m.LitrosMes,
       DesvBien = STDEV(m.LitrosMes) OVER (),
       DesvMal  = STDEV(m.LitrosMes) OVER (ORDER BY m.Mes)
FROM PorMes AS m
ORDER BY m.Mes;
GO
-- ^ DesvBien: UNA desviación, la del año. DesvMal: cambia fila a fila.
--   El ORDER BY le puso frame al agregado (RANGE ... CURRENT ROW — la
--   card #5 ataca de nuevo) y la desviación se volvió ACUMULADA: cada
--   mes se compara contra "lo visto hasta ese mes". Enero da NULL,
--   febrero se juzga contra una muestra de dos... Z-scores de los
--   primeros meses: basura silenciosa, sin error que te avise.
--   Por eso el EDW auditado escribía el frame completo a mano
--   (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) aun
--   cuando el default ya hacía lo correcto: a prueba de copy-paste.

-- Trampa 3 (menor): STDEV es MUESTRAL (divide entre n-1); STDEVP es
--   poblacional (divide entre n). Con cientos de productores por grupo,
--   la diferencia es ruido. Con grupos chicos importa — y con grupos
--   chicos el Z-score entero es dudoso: por debajo de ~30 valores por
--   partición, desconfiá del Z y de quien lo trajo.

/* =============================================================================
   RESUMEN DE LA CARD
   - AVG y STDEV son window functions: estadística del grupo + detalle de
     la fila en UNA pasada. GROUP BY + JOIN de vuelta = dos pasadas.
   - Z = (valor - AVG(...) OVER (PARTITION BY grupo))
         / NULLIF(STDEV(...) OVER (PARTITION BY grupo), 0)
   - La PARTICIÓN es la pregunta: contra los pares (¿quién es raro este
     mes?) o contra la propia historia (¿cuándo se volvió raro?).
   - Elegí la métrica que la anomalía distorsiona por física: el agua no
     trae grasa.
   - 3σ no es sagrado: multiplicá la tasa de falsos positivos por tus
     filas. Con 180,000 pruebas, el azar regala ~200 casos a 3σ.
     El EDW real usaba Z > 5 para severidad máxima.
   - NULLIF contra el divide por cero; ojo con el ORDER BY pegado que
     vuelve la desviación acumulada; STDEV muestral vs STDEVP poblacional.
   - Fabric ✅: corre idéntico en Warehouse.
   ============================================================================= */
