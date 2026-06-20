/* =============================================================================
   CARD #11 — Partition switching: reemplazar una ventana por metadata
   =============================================================================
   Nivel: 400 | Demo: ~7 min | Fuente: patrón de un EDW de producción

   El escenario: mayo 2026 se RE-LIQUIDÓ (+0.5% en litros tras un reajuste de
   romana). Hay que reemplazar el mes de mayo entero en fact.Entregas (11M
   filas) por su versión corregida. La forma ingenua —DELETE + INSERT del mes—
   bloquea la fact, satura el log y tarda. Partition switching reorganiza por
   METADATA: milisegundos, sin mover una sola fila física, sin locks largos.

   La mesa está puesta con el patrón de TRES tablas del EDW real:
     - fact.Entregas        (main)   — la fact viva, 11M filas, mayo SIN corregir
     - fact.EntregasEmpty   (empty)  — vacía, para sacar la partición vieja
     - fact.EntregasSwitch  (switch) — mayo 2026 ya corregido (+0.5%)
   Las tres: schema idéntico, mismo PS_EntregasMes, índices ALINEADOS.

   Incluye:
     A. El contexto: la partición de mayo, y $PARTITION para ubicarla
     B. El anti-patrón: DELETE masivo de la partición (el costo, medido)
     C. El truco: el switch de dos pasos (vaciar a Empty, entrar desde Switch)
     D. La alternativa para vaciar: TRUNCATE ... WITH (PARTITIONS(@p))
     E. Trampa 1: los requisitos que hacen FALLAR el switch (alineación, vacío)
     F. Trampa 2: la ventana deslizante real (SPLIT/MERGE RANGE) y su regla de
        oro — split/merge SOLO sobre particiones vacías

   Fabric: ❌  Fabric Warehouse no soporta particionamiento de tablas, ni
               funciones/esquemas de partición, ni ALTER ... SWITCH. El
               equivalente conceptual para "reemplazá esta ventana" vive en
               Delta Lake/Spark (partition overwrite / replaceWhere), no en
               T-SQL. Truco solo-SQL-Server.

   Requisitos: SQL Server 2016+ (por TRUNCATE ... WITH (PARTITIONS)). El SWITCH
               va en BEGIN TRAN ... ROLLBACK (es DDL transaccional): la demo
               reemplaza la ventana, lo verifica, y deshace todo. Repetible.
   ============================================================================= */

USE MuuSQL_DW;
GO

/* =============================================================================
   A. EL CONTEXTO — ¿en qué partición vive mayo 2026?
      $PARTITION.<fn>(<valor>) resuelve el número de partición de un valor.
      No lo cuentes a ojo: que lo diga la función de partición.
   ============================================================================= */

DECLARE @MayoID INT = 20260501;
SELECT ParticionDeMayo = $PARTITION.PF_EntregasMes(@MayoID);
GO

-- Estado ANTES: mayo en main (sin corregir) vs en switch (corregido +0.5%).
-- Empty debe estar en cero.
SELECT Tabla = 'fact.Entregas (main)',   Filas = COUNT_BIG(*), TotalLitros = SUM(Litros)
FROM fact.Entregas       WHERE FechaID BETWEEN 20260501 AND 20260531
UNION ALL
SELECT 'fact.EntregasSwitch (nuevo)',    COUNT_BIG(*), SUM(Litros)
FROM fact.EntregasSwitch WHERE FechaID BETWEEN 20260501 AND 20260531
UNION ALL
SELECT 'fact.EntregasEmpty',             COUNT_BIG(*), SUM(Litros)
FROM fact.EntregasEmpty  WHERE FechaID BETWEEN 20260501 AND 20260531;
GO
-- ^ El total de Switch debe ser ~0.5% mayor que el de main: es el mismo mayo,
--   re-liquidado. Eso es lo que vamos a meter en la fact por metadata.

/* =============================================================================
   B. EL ANTI-PATRÓN — DELETE de la partición vieja (medido, y revertido)
      Así "reemplaza un mes" quien no conoce el switch. En una fact grande,
      el DELETE escala a lock de tabla y escribe CADA fila en el log.
   ============================================================================= */

SET STATISTICS IO, TIME ON;
GO
BEGIN TRAN;
    -- (solo el DELETE: el reemplazo real además re-inserta las 186K filas)
    DELETE FROM fact.Entregas WHERE FechaID BETWEEN 20260501 AND 20260531;
ROLLBACK;   -- no tocamos la fact de verdad
GO
SET STATISTICS IO, TIME OFF;
GO
-- ^ Mirá en Messages los logical reads y el tiempo: el DELETE TOCÓ y REGISTRÓ
--   las ~186K filas de mayo, una por una, en el log. En cientos de millones de
--   filas esto son minutos de bloqueo y un log que explota. Y todavía falta
--   re-insertar. Ahora compará con lo que viene.

/* =============================================================================
   C. EL TRUCO — el switch de dos pasos (el patrón del EDW real)
      1) Vaciar la partición de mayo en main -> EntregasEmpty (la partición
         destino del segundo switch tiene que quedar VACÍA).
      2) Entrar la versión corregida -> Switch a main.
      Las dos son operaciones de METADATA: no mueven data física.
      Todo en BEGIN TRAN ... ROLLBACK para que la demo sea repetible.
   ============================================================================= */

DECLARE @p INT = $PARTITION.PF_EntregasMes(20260501);

BEGIN TRAN;

    -- Paso 1: sacar mayo viejo de la fact (a Empty)
    ALTER TABLE fact.Entregas
        SWITCH PARTITION @p
        TO fact.EntregasEmpty PARTITION @p;

    -- Paso 2: meter mayo corregido (de Switch a la fact)
    ALTER TABLE fact.EntregasSwitch
        SWITCH PARTITION @p
        TO fact.Entregas PARTITION @p;

    -- Verificación DENTRO de la transacción: la fact ya tiene el mayo corregido,
    -- Empty se quedó con el viejo, y Switch quedó vacío. Todo por metadata.
    SELECT Momento = 'DESPUES del switch',
           Tabla = 'fact.Entregas (main)',  Filas = COUNT_BIG(*), TotalLitros = SUM(Litros)
    FROM fact.Entregas       WHERE FechaID BETWEEN 20260501 AND 20260531
    UNION ALL
    SELECT 'DESPUES del switch', 'fact.EntregasEmpty (mayo viejo)', COUNT_BIG(*), SUM(Litros)
    FROM fact.EntregasEmpty  WHERE FechaID BETWEEN 20260501 AND 20260531
    UNION ALL
    SELECT 'DESPUES del switch', 'fact.EntregasSwitch (vacío)',     COUNT_BIG(*), SUM(Litros)
    FROM fact.EntregasSwitch WHERE FechaID BETWEEN 20260501 AND 20260531;

ROLLBACK;   -- deshace los dos switches: todo vuelve a su lugar. Repetible.
GO
-- ^ El switch fue instantáneo: no hubo logical reads de 186K filas, no hubo
--   lock de la tabla entera, no hubo log de datos. Solo se reescribieron
--   punteros de metadata. Esa es la diferencia con la sección B.

-- Confirmación TRAS el rollback: la fact volvió a tener el mayo SIN corregir.
SELECT Momento = 'TRAS rollback',
       MainMayo = (SELECT SUM(Litros) FROM fact.Entregas
                   WHERE FechaID BETWEEN 20260501 AND 20260531),
       SwitchMayo = (SELECT SUM(Litros) FROM fact.EntregasSwitch
                     WHERE FechaID BETWEEN 20260501 AND 20260531);
GO

/* =============================================================================
   D. LA ALTERNATIVA PARA VACIAR — TRUNCATE ... WITH (PARTITIONS(@p))
      En vez de switchear a una tabla Empty, desde SQL 2016 podés truncar UNA
      partición. Es el otro camino para dejar la partición destino vacía — y
      el que vuelve OPCIONAL a fact.EntregasEmpty: el patrón de tres tablas se
      reduce a dos (main + switch). La tabla Empty es el patrón clásico pre-2016
      (cuando TRUNCATE no aceptaba PARTITIONS y la única forma de vaciar una
      partición sin DELETE era switchearla afuera).
   ============================================================================= */

DECLARE @p INT = $PARTITION.PF_EntregasMes(20260501);
PRINT CONCAT('TRUNCATE solo la partición ', @p, ' (NO se ejecuta acá):');
PRINT '  TRUNCATE TABLE fact.Entregas WITH (PARTITIONS(' + CAST(@p AS VARCHAR(10)) + '));';
GO
-- ^ No lo ejecutamos (vaciaría mayo de la fact de verdad). El patrón real:
--      TRUNCATE TABLE fact.Entregas WITH (PARTITIONS(@p));   -- vacía la vieja
--      ALTER TABLE fact.EntregasSwitch SWITCH PARTITION @p
--          TO fact.Entregas PARTITION @p;                    -- entra la nueva
--   Ventaja sobre el DELETE: TRUNCATE de una partición también es metadata
--   (deslocaliza las páginas), no registra fila por fila.
--   Con esto la tabla Empty deja de hacer falta: main + switch alcanza. En SQL
--   2014 o anterior no existía PARTITIONS en TRUNCATE -> ahí SÍ necesitabas la
--   Empty para vaciar la partición sin un DELETE masivo.

/* =============================================================================
   E. TRAMPA 1 — lo que hace FALLAR el switch (y por qué el setup lo evita)
      El switch es exigente. Si NO se cumplen los requisitos, no "hace algo
      raro": truena con un error explícito. Los tres que más muerden:
   ============================================================================= */

-- Verificación de alineación: TODO índice de las tres tablas debe vivir en el
-- MISMO esquema de partición. Un índice no alineado = switch imposible (4907).
SELECT Tabla    = OBJECT_NAME(i.object_id),
       Indice   = i.name,
       Esquema  = ds.name,
       Alineado = CASE WHEN ds.type = 'PS' THEN 'sí' ELSE 'NO (rompe el switch)' END
FROM sys.indexes AS i
JOIN sys.data_spaces AS ds ON ds.data_space_id = i.data_space_id
WHERE i.object_id IN (OBJECT_ID('fact.Entregas'),
                      OBJECT_ID('fact.EntregasSwitch'),
                      OBJECT_ID('fact.EntregasEmpty'))
  AND i.type > 0   -- ignora heaps
ORDER BY Tabla, i.index_id;
GO
-- ^ Los requisitos NO negociables del SWITCH:
--   1. Schema IDÉNTICO entre origen y destino (columnas, tipos, nullability).
--   2. TODOS los índices alineados al mismo partition scheme (lo de arriba).
--   3. La partición DESTINO debe estar VACÍA (por eso el paso 1 de la sección C).
--   4. Mismo filegroup; constraints y compresión compatibles.
--   5. Al switchear desde una tabla NO particionada, necesitás un CHECK
--      constraint que le garantice al motor que su data cae en el rango de la
--      partición destino. (Acá no aplica: las tres tablas comparten el PS,
--      así que el switch es partición-a-partición y el rango está implícito.)
--   6. La tabla NO puede estar REFERENCIADA por un FOREIGN KEY de otra tabla:
--      switchear la haría desaparecer filas a las que otra tabla apunta, así
--      que el motor lo prohíbe. Si la fact fuera padre de un FK, habría que
--      deshabilitarlo/soltarlo antes (las FK que SALEN de la fact hacia las
--      dims sí se permiten). Acá fact.Entregas no es referenciada por nadie
--      —los facts rara vez lo son—, por eso el switch pasa.
--      (Otros bloqueos: replicación, full-text e índices XML/spatial.)

-- ¿Alguien referencia a la fact con un FK? (vacío = vía libre para el switch)
SELECT FKQueApuntaALaFact = OBJECT_NAME(fk.parent_object_id),
       [Constraint]        = fk.name
FROM sys.foreign_keys AS fk
WHERE fk.referenced_object_id = OBJECT_ID('fact.Entregas');
GO

/* =============================================================================
   F. TRAMPA 2 — la ventana DESLIZANTE de verdad: SPLIT / MERGE RANGE
      Reemplazar un mes (lo de arriba) es media historia. "Ventana deslizante"
      es: cada mes nuevo ENTRA y el más viejo SALE, manteniendo N meses. Eso
      necesita mover las FRONTERAS de la función de partición:
         - SPLIT RANGE: agrega una frontera (abre un mes nuevo al final)
         - MERGE RANGE: elimina una frontera (cierra el mes más viejo)
   ============================================================================= */

-- NO se ejecuta (alteraría el particionamiento de la BD de demo). El patrón:
--
--   -- 1) Sacar el mes más viejo de la fact (switch a una tabla de archivo):
--   ALTER TABLE fact.Entregas SWITCH PARTITION @pViejo
--       TO fact.EntregasArchivo PARTITION @pViejo;
--   -- 2) MERGE: borrar la frontera del mes viejo (su partición YA está vacía):
--   ALTER PARTITION FUNCTION PF_EntregasMes() MERGE RANGE (20210701);
--   -- 3) SPLIT: abrir la frontera del mes nuevo (sobre una partición vacía):
--   ALTER PARTITION SCHEME PS_EntregasMes NEXT USED [PRIMARY];
--   ALTER PARTITION FUNCTION PF_EntregasMes() SPLIT RANGE (20260801);
--
PRINT 'F: ver el bloque comentado — SPLIT/MERGE para correr la ventana.';
GO
-- ^ LA REGLA DE ORO: hacé SPLIT y MERGE SOLO sobre particiones VACÍAS.
--   Si splitás una partición con datos, SQL Server MUEVE físicamente las filas
--   al nuevo límite y lo REGISTRA todo en el log: justo el costo que el switch
--   venía a evitar, y peor, porque ocurre con la tabla viva. La secuencia
--   correcta siempre vacía primero (switch out / truncate) y recién entonces
--   mueve la frontera. RANGE RIGHT (como acá) vs RANGE LEFT cambia a qué lado
--   pertenece el valor límite: con RIGHT, 20260501 ABRE la partición de mayo.

/* =============================================================================
   RESUMEN DE LA CARD
   - Partition switching reemplaza una ventana (un mes) por METADATA: instantáneo,
     sin mover data, sin locks largos, sin log de filas. El DELETE/INSERT masivo
     hace lo contrario (sección B vs C).
   - Patrón de tres tablas del EDW: main + Empty (para vaciar) + Switch (lo nuevo).
     Vaciar la partición destino, luego switchear la nueva.
   - $PARTITION.<fn>(<valor>) resuelve el número de partición: nunca a ojo.
   - Alternativa para vaciar: TRUNCATE ... WITH (PARTITIONS(@p)) (SQL 2016+).
   - Requisitos que hacen fallar el switch: schema idéntico, TODOS los índices
     alineados al mismo PS, partición destino vacía, filegroup/constraints
     compatibles (+ CHECK si el origen no está particionado).
   - Ventana deslizante = SPLIT/MERGE RANGE para correr fronteras. Regla de oro:
     SOLO sobre particiones vacías, o el split mueve data y satura el log.
   - Fabric ❌: sin particionamiento ni SWITCH; el equivalente vive en Delta/Spark.
   ============================================================================= */
