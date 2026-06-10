/* =============================================================================
   CARD #2 — (VALUES) EXCEPT SELECT: el INSERT idempotente
   =============================================================================
   Nivel: 200 | Demo: ~3 min | Fuente: patrón de un EDW de producción

   Incluye:
     A. El contexto: cfg.Bonificaciones quedó sembrada a medias (3 de 6)
     B. El anti-patrón: re-correr el INSERT completo -> PK violation 2627
        (y las otras dos variantes feas: IF NOT EXISTS por fila, DELETE+INSERT)
     C. El truco: (VALUES) EXCEPT SELECT — inserta solo lo que falta,
        y podés correrlo las veces que querás
     D. Trampa 1: NOT IN con un NULL en la subconsulta no filtra — envenena
     E. Trampa 2: si la config cambió a mano, EXCEPT truena con 2627.
        Eso es un FEATURE: error ruidoso > drift silencioso
     F. Bonus: EXCEPT hace DISTINCT implícito (duplicados en el VALUES no duelen)

   Fabric: ⚠️  (VALUES) y EXCEPT funcionan en Warehouse, pero la PK es
               NOT ENFORCED: la trampa E no truena — el drift inserta un
               duplicado SILENCIOSO. La red de seguridad no existe ahí.
   ============================================================================= */

USE MuuSQL_DW;
GO

-- Reset de la demo (re-ejecutable): volvemos al estado del setup, 3 de 6
DELETE FROM cfg.Bonificaciones WHERE Codigo IN ('CAL', 'SOL', 'MAD');
GO

/* =============================================================================
   A. EL CONTEXTO — el catálogo quedó a medias
      El deploy de enero sembró 3 conceptos. Negocio aprobó 3 más.
      El script de seed tiene que correr en DEV, QA y PROD... y en PROD
      ya existen los 3 primeros.
   ============================================================================= */

SELECT Codigo, Concepto, MontoPorLitro
FROM cfg.Bonificaciones
ORDER BY Codigo;
GO
-- ^ 3 filas: ORG, FRIO, VOL. Faltan CAL, SOL y MAD.

/* =============================================================================
   B. EL ANTI-PATRÓN — re-correr el INSERT completo
   ============================================================================= */

BEGIN TRY
    INSERT INTO cfg.Bonificaciones (Codigo, Concepto, MontoPorLitro)
    VALUES ('ORG',  'Certificación orgánica',    12.50),
           ('FRIO', 'Tanque de frío',             4.00),
           ('VOL',  'Volumen >200 L/día',         6.00),
           ('CAL',  'Calidad bacteriológica A',   8.00),
           ('SOL',  'Sólidos totales >12.5%',     5.50),
           ('MAD',  'Entrega de madrugada',       3.00);
END TRY
BEGIN CATCH
    SELECT ErrorNumero = ERROR_NUMBER(), ErrorMensaje = ERROR_MESSAGE();
    -- 2627: violación de PK. El script solo se puede correr UNA vez.
    -- Y un script de seed que solo corre una vez no es un script: es una trampa.
END CATCH;
GO

/* Las otras dos "soluciones" que aparecen en producción (no las corras):

   1) IF NOT EXISTS por fila — funciona, pero con 50 conceptos son 200 líneas:
        IF NOT EXISTS (SELECT 1 FROM cfg.Bonificaciones WHERE Codigo = 'ORG')
            INSERT INTO cfg.Bonificaciones VALUES ('ORG', '...', 12.50);
        IF NOT EXISTS ( ... )  -- x50

   2) DELETE + INSERT — "borro todo y recargo":
        truena con FKs apuntando al catálogo, pierde columnas extra
        (auditoría, flags) y deja la tabla vacía si el INSERT falla a media carga.
*/

/* =============================================================================
   C. EL TRUCO — (VALUES) EXCEPT SELECT
      El set completo declarado UNA vez; EXCEPT resta lo que ya existe.
   ============================================================================= */

INSERT INTO cfg.Bonificaciones (Codigo, Concepto, MontoPorLitro)
SELECT Codigo, Concepto, MontoPorLitro
FROM (VALUES ('ORG',  'Certificación orgánica',    12.50),
             ('FRIO', 'Tanque de frío',             4.00),
             ('VOL',  'Volumen >200 L/día',         6.00),
             ('CAL',  'Calidad bacteriológica A',   8.00),
             ('SOL',  'Sólidos totales >12.5%',     5.50),
             ('MAD',  'Entrega de madrugada',       3.00)
     ) AS v (Codigo, Concepto, MontoPorLitro)
EXCEPT
SELECT Codigo, Concepto, MontoPorLitro
FROM cfg.Bonificaciones;

SELECT FilasInsertadas = @@ROWCOUNT;   -- 3: solo lo que faltaba
GO

-- Corrélo OTRA VEZ (F5 sin miedo):
INSERT INTO cfg.Bonificaciones (Codigo, Concepto, MontoPorLitro)
SELECT Codigo, Concepto, MontoPorLitro
FROM (VALUES ('ORG',  'Certificación orgánica',    12.50),
             ('FRIO', 'Tanque de frío',             4.00),
             ('VOL',  'Volumen >200 L/día',         6.00),
             ('CAL',  'Calidad bacteriológica A',   8.00),
             ('SOL',  'Sólidos totales >12.5%',     5.50),
             ('MAD',  'Entrega de madrugada',       3.00)
     ) AS v (Codigo, Concepto, MontoPorLitro)
EXCEPT
SELECT Codigo, Concepto, MontoPorLitro
FROM cfg.Bonificaciones;

SELECT FilasInsertadas = @@ROWCOUNT;   -- 0. Idempotente: mismo script,
                                       -- mismo resultado, en cualquier ambiente.
GO

/* =============================================================================
   D. TRAMPA 1 — ¿por qué EXCEPT y no NOT IN?
      Porque NOT IN con un NULL en la subconsulta no filtra: ENVENENA.
   ============================================================================= */

-- NOT IN: un solo NULL en la lista y NADA pasa el filtro (sin error, sin aviso)
SELECT v.Codigo
FROM (VALUES ('X'), ('Y')) AS v (Codigo)
WHERE v.Codigo NOT IN (SELECT 'X' UNION ALL SELECT NULL);
-- ^ 0 filas. 'Y' NOT IN ('X', NULL) evalúa UNKNOWN -> ni 'Y' sobrevive.

-- EXCEPT: trata NULL = NULL como iguales para comparar. 'Y' sí sale.
SELECT v.Codigo
FROM (VALUES ('X'), ('Y')) AS v (Codigo)
EXCEPT
SELECT Codigo FROM (VALUES ('X'), (NULL)) AS t (Codigo);
-- ^ 1 fila: 'Y'. EXCEPT compara con semántica de conjunto, no de '='.
GO

/* =============================================================================
   E. TRAMPA 2 — alguien cambió la config a mano
      EXCEPT compara TODAS las columnas. Si el monto en la tabla ya no
      coincide con el del script, la fila "falta"... y la PK truena.
   ============================================================================= */

BEGIN TRAN;   -- (demo: ROLLBACK al final para poder repetirla)

    -- Un viernes, alguien "ajustó" el monto directo en producción:
    UPDATE cfg.Bonificaciones SET MontoPorLitro = 4.50 WHERE Codigo = 'FRIO';

    BEGIN TRY
        INSERT INTO cfg.Bonificaciones (Codigo, Concepto, MontoPorLitro)
        SELECT Codigo, Concepto, MontoPorLitro
        FROM (VALUES ('ORG',  'Certificación orgánica',    12.50),
                     ('FRIO', 'Tanque de frío',             4.00),
                     ('VOL',  'Volumen >200 L/día',         6.00),
                     ('CAL',  'Calidad bacteriológica A',   8.00),
                     ('SOL',  'Sólidos totales >12.5%',     5.50),
                     ('MAD',  'Entrega de madrugada',       3.00)
             ) AS v (Codigo, Concepto, MontoPorLitro)
        EXCEPT
        SELECT Codigo, Concepto, MontoPorLitro
        FROM cfg.Bonificaciones;
    END TRY
    BEGIN CATCH
        SELECT ErrorNumero = ERROR_NUMBER(), ErrorMensaje = ERROR_MESSAGE();
        -- 2627 otra vez... y esta vez es un FEATURE: el script y la base
        -- ya no cuentan la misma historia. Acabás de descubrir config drift.
        -- Si el seed debe ADEMÁS actualizar cambios -> eso es MERGE (card #8).
    END CATCH;

ROLLBACK TRAN;
GO

/* =============================================================================
   F. BONUS — EXCEPT hace DISTINCT implícito
      Un duplicado en el VALUES (copy-paste...) no duplica el insert.
   ============================================================================= */

SELECT Codigo
FROM (VALUES ('CAL'), ('CAL'), ('SOL')) AS v (Codigo)
EXCEPT
SELECT Codigo FROM (VALUES ('ZZZ')) AS t (Codigo);
-- ^ 2 filas: CAL una sola vez. EXCEPT opera sobre conjuntos: sin duplicados.
GO

-- Estado final: el catálogo completo, listo para las cards que lo consumen
SELECT Codigo, Concepto, MontoPorLitro
FROM cfg.Bonificaciones
ORDER BY Codigo;
GO

/* =============================================================================
   RESUMEN DE LA CARD
   - (VALUES) EXCEPT SELECT: el set completo declarado una vez, EXCEPT resta
     lo existente. F5 las veces que querás: 0 filas nuevas = 0 problemas.
   - NOT IN con NULL en la subconsulta envenena el filtro; EXCEPT es NULL-safe.
   - EXCEPT compara todas las columnas: config drift -> error 2627 ruidoso.
     Para upsert real, MERGE (card #8).
   - DISTINCT implícito: duplicados en el VALUES no duplican el insert.
   - Fabric ⚠️: el patrón corre, pero sin PK enforced el drift entra calladito.
   ============================================================================= */
