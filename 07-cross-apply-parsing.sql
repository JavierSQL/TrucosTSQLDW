/* =============================================================================
   CARD #7 — CROSS APPLY: parsear un código empacado sin UDF escalar
   =============================================================================
   Nivel: 200 | Demo: ~3 min | Fuente: patrón de un EDW de producción

   Incluye:
     A. El contexto: dim.Fincas.CodigoFinca = 'R07-F042-T2' — tres datos, un campo
     B. El anti-patrón: repetir CHARINDEX (y su gemelo, la UDF escalar)
     C. El truco: CROSS APPLY encadenado — la posición del guión se calcula UNA vez
     D. La aplicación: litros por tanque, dato que SOLO vive dentro del código
     E. Trampa 1: el código sin guión — CHARINDEX = 0 y LEFT(x, -1) truena
     F. Trampa 2: STRING_SPLIT no es parsing posicional (orden no garantizado)

   Fabric: ✅  CROSS APPLY, CHARINDEX y SUBSTRING corren idéntico en Warehouse y
               SQL endpoint. (STRING_SPLIT también; el 3er argumento ordinal es
               SQL Server 2022+.)

   Demo de solo lectura: puro SELECT, F5 sin reset.
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. EL CONTEXTO — un campo, tres datos
      CodigoFinca empaca Ruta, Finca y Tanque separados por guión: 'R07-F042-T2'.
   ============================================================================= */

SELECT TOP (6) FincaID, CodigoFinca, NombreFinca, RutaID
FROM dim.Fincas
ORDER BY FincaID;
GO
-- ^ 'R07-F042-T2' = Ruta 07, Finca 042, Tanque 2. La Ruta ya vive en columna
--   propia (RutaID); el TANQUE no está en ninguna otra parte: solo existe acá
--   adentro del código. Para liquidar por tanque hay que parsear sí o sí.

/* =============================================================================
   B. EL ANTI-PATRÓN — repetir CHARINDEX para sacar el pedazo del medio
      El token central (la Finca) necesita dónde EMPIEZA y dónde TERMINA. Sin un
      nombre para esas posiciones, las recalculás cada vez que las ocupás.
   ============================================================================= */

SELECT TOP (6)
       CodigoFinca,
       Ruta   = SUBSTRING(CodigoFinca, 1, CHARINDEX('-', CodigoFinca) - 1),
       Finca  = SUBSTRING(CodigoFinca,
                          CHARINDEX('-', CodigoFinca) + 1,
                          CHARINDEX('-', CodigoFinca, CHARINDEX('-', CodigoFinca) + 1)
                              - CHARINDEX('-', CodigoFinca) - 1),
       Tanque = SUBSTRING(CodigoFinca,
                          CHARINDEX('-', CodigoFinca, CHARINDEX('-', CodigoFinca) + 1) + 1,
                          999)
FROM dim.Fincas
ORDER BY FincaID;
GO
-- ^ Funciona, y es ilegible: CHARINDEX('-', CodigoFinca) aparece CINCO veces y
--   el segundo guión se recalcula tres. Cambiar el delimitador es una cacería
--   de reemplazos. Su gemelo es la UDF escalar dbo.fnParseFinca(...): más limpia
--   al leerla, pero mata el paralelismo y se ejecuta fila por fila.

/* =============================================================================
   C. EL TRUCO — CROSS APPLY encadenado: nombrar la posición una sola vez
      El primer APPLY encuentra el guión 1. El segundo APPLY VE al primero y
      arranca a buscar el guión 2 desde ahí. Cada posición se calcula una vez.
   ============================================================================= */

SELECT TOP (6)
       f.CodigoFinca,
       Ruta   = SUBSTRING(f.CodigoFinca, 1,          d1.Pos - 1),
       Finca  = SUBSTRING(f.CodigoFinca, d1.Pos + 1, d2.Pos - d1.Pos - 1),
       Tanque = SUBSTRING(f.CodigoFinca, d2.Pos + 1, 999)
FROM dim.Fincas AS f
CROSS APPLY (SELECT Pos = CHARINDEX('-', f.CodigoFinca))             AS d1
CROSS APPLY (SELECT Pos = CHARINDEX('-', f.CodigoFinca, d1.Pos + 1)) AS d2
ORDER BY f.FincaID;
GO
-- ^ Mismas filas, pero d1.Pos y d2.Pos se nombran una vez y se reusan. El SELECT
--   se lee como lo que hace. Set-based: el optimizador lo entiende (no es la
--   caja negra de la UDF escalar). Y el guión vive en UN solo lugar por nivel:
--   cambiarlo es trivial.

/* =============================================================================
   D. LA APLICACIÓN — litros entregados por tanque
      El Tanque no es columna de nadie: hay que extraerlo del código para poder
      agrupar por él.
   ============================================================================= */

SELECT Tanque   = SUBSTRING(f.CodigoFinca, d2.Pos + 1, 999),
       Fincas   = COUNT(DISTINCT f.FincaID),
       Entregas = COUNT_BIG(*),
       Litros   = SUM(e.Litros)
FROM fact.Entregas   AS e
JOIN dim.Productores AS p ON p.ProductorID = e.ProductorID
JOIN dim.Fincas      AS f ON f.FincaID     = p.FincaID
CROSS APPLY (SELECT Pos = CHARINDEX('-', f.CodigoFinca))             AS d1
CROSS APPLY (SELECT Pos = CHARINDEX('-', f.CodigoFinca, d1.Pos + 1)) AS d2
GROUP BY SUBSTRING(f.CodigoFinca, d2.Pos + 1, 999)
ORDER BY Tanque;
GO
-- ^ T1/T2/T3 salen del código y se vuelven una dimensión agrupable. Nota: en el
--   GROUP BY hay que repetir la expresión (no se puede agrupar por el alias del
--   SELECT) — pero d2.Pos sigue viniendo del APPLY, no de un CHARINDEX rehecho
--   a mano. La posición se calculó una sola vez.

/* =============================================================================
   E. TRAMPA 1 — el código sin guión: CHARINDEX = 0, y LEFT/SUBSTRING truena
      CHARINDEX devuelve 0 cuando NO encuentra el delimitador. Ese 0 se cuela en
      los cálculos de longitud y los vuelve negativos.
   ============================================================================= */

-- Datos sucios simulados (un código sin guiones se coló en la carga):
WITH Sucios AS (
    SELECT * FROM (VALUES ('R07-F042-T2'), ('R09-F101-T1'), ('SINFORMATO')) AS s(CodigoFinca)
)
SELECT CodigoFinca,
       Ruta = LEFT(CodigoFinca, CHARINDEX('-', CodigoFinca) - 1)
FROM Sucios;
GO
-- ^ Truena: "Invalid length parameter passed to the LEFT function".
--   En 'SINFORMATO' no hay guión -> CHARINDEX = 0 -> LEFT(.., 0 - 1) = LEFT(.., -1).
--   Un solo código sucio bota TODO el batch, no solo su fila.
--
--   El fix: convertí el 0 en algo seguro antes de restar. NULLIF lo vuelve NULL,
--   y COALESCE deja pasar la fila (Ruta = código completo) en vez de reventar:

WITH Sucios AS (
    SELECT * FROM (VALUES ('R07-F042-T2'), ('R09-F101-T1'), ('SINFORMATO')) AS s(CodigoFinca)
)
SELECT s.CodigoFinca,
       Ruta = LEFT(s.CodigoFinca, COALESCE(NULLIF(d1.Pos, 0) - 1, LEN(s.CodigoFinca)))
FROM Sucios AS s
CROSS APPLY (SELECT Pos = CHARINDEX('-', s.CodigoFinca)) AS d1;
GO
-- ^ Sin error. 'SINFORMATO' devuelve el string completo en Ruta (señal visible
--   de que algo no calza) en vez de tumbar la liquidación entera. Y de paso:
--   d1.Pos se reusa en NULLIF y en el cálculo, gracias al mismo APPLY.

/* =============================================================================
   F. TRAMPA 2 — STRING_SPLIT NO es parsing posicional
      Tentación: "parto por '-' y agarro el 2do pedazo". Pero STRING_SPLIT
      devuelve un CONJUNTO, sin orden garantizado. No existe "el segundo".
   ============================================================================= */

SELECT value
FROM STRING_SPLIT('R07-F042-T2', '-');
GO
-- ^ Devuelve 3 filas (R07, F042, T2), pero el ORDEN no está garantizado y no hay
--   columna que diga "cuál es cuál". Para sacar "la Finca" (el 2do token) el
--   STRING_SPLIT clásico no sirve: es para sets, no para campos posicionales.
--
--   SQL Server 2022+ agregó el ordinal (3er argumento = 1):
SELECT value, ordinal
FROM STRING_SPLIT('R07-F042-T2', '-', 1)
ORDER BY ordinal;
GO
-- ^ Ahora sí: ordinal = 2 es la Finca. Pero si estás en 2019 o antes —o querés
--   las tres partes en columnas, no en filas— el CROSS APPLY del truco C sigue
--   siendo la herramienta: posicional, en una pasada, sin pivotear de vuelta.

/* =============================================================================
   RESUMEN DE LA CARD
   - CROSS APPLY (SELECT expr) le pone NOMBRE a un cálculo intermedio sin UDF
     escalar: lo calculás una vez y lo reusás en todo el SELECT.
   - APPLY encadenado: el segundo APPLY ve al primero. Ideal para multi-
     delimitador (encontrá el guión 1, luego el 2 desde ahí).
   - Set-based: el optimizador lo entiende. La UDF escalar mata el paralelismo
     y corre fila por fila.
   - CHARINDEX devuelve 0 si no encuentra el delimitador; ese 0 vuelve negativas
     las longitudes y truena el batch entero. Blindá con NULLIF/COALESCE.
   - STRING_SPLIT es para sets, no para campos posicionales. El ordinal (2022+)
     ayuda; antes de eso, o para sacar columnas, CROSS APPLY gana.
   - Fabric ✅: CROSS APPLY, CHARINDEX y SUBSTRING viajan completos al Warehouse.
   ============================================================================= */
