/* =============================================================================
   CARD #9 — Delayed Durability: el commit que no espera al disco (benchmark)
   =============================================================================
   Nivel: 300 | Demo: ~5 min | Fuente: Vol. 1 + SQL 2014 docs
                (ancla de campo: el patrón de MUCHAS transacciones chicas —
                 retry loops, logging fila-por-fila, commits por iteración —
                 que vimos volver WRITELOG el cuello de botella en un EDW)

   El escenario: la romana de la cooperativa pesa camión por camión y graba
   un pesaje por cada uno. Miles de transacciones diminutas, una atrás de
   otra. Cada COMMIT, por defecto, espera a que el log se grabe en disco
   (un log flush) antes de devolver el control. Con suficientes commits
   chicos, ese flush sincrónico — el wait WRITELOG — se vuelve el techo.

   Delayed Durability le dice a SQL Server: "confirmá la transacción ya, y
   vaciá el log cuando se llene el buffer". El COMMIT deja de esperar al
   disco. El precio: ante una caída no limpia, perdés las transacciones
   cuyo log todavía no se había vaciado.

   Incluye:
     A. El síntoma: 25,000 pesajes, uno por transacción, durabilidad plena
     B. La medición honesta: WRITELOG y los log flushes hechos visibles
     C. El truco (nivel BD): DELAYED_DURABILITY = FORCED, mismo loop, A/B
     D. El truco (bisturí): COMMIT ... WITH (DELAYED_DURABILITY = ON)
     E. Trampa 1: NO es asíncrono gratis — la ventana de pérdida de datos
     F. Trampa 2: no acelera lotes; el verdadero fix suele ser agrupar commits
        (+ sp_flush_log: forzar el vaciado a mano)

   Fabric: ❌  Delayed Durability NO existe en Fabric Warehouse: el
               almacenamiento es distribuido (OneLake/Parquet), no hay log
               transaccional clásico ni knob de durabilidad que ajustar.
               Es un truco solo-SQL-Server (2014+) / Azure SQL DB. Justo el
               tipo de palanca por la que las demos de esta charla corren en
               SQL Server local y no en la nube.

   Requisitos: SQL Server 2014+ (Delayed Durability) y 2016+ para
               sys.dm_exec_session_wait_stats (la medición por sesión).
               La BD quedó en DELAYED_DURABILITY = ALLOWED desde el setup.

   IMPORTANTE — correr el script COMPLETO de una vez (o al menos hasta la
   limpieza final): la sección C deja la BD en FORCED. La limpieza la devuelve
   a DISABLED (el default del motor). Si cortás a media sección C, restaurá la
   durabilidad a mano (ver LIMPIEZA al final).
   ============================================================================= */

USE MuuSQL_DW;
GO

-- Confiamos en que la BD admite delayed durability (la dejó así el setup).
-- Si corrés esto en otra BD, descomentá:
-- ALTER DATABASE MuuSQL_DW SET DELAYED_DURABILITY = ALLOWED;
-- GO

SET NOCOUNT ON;
GO

/* =============================================================================
   Helpers de medición (los reusan A y C)
   - #Flushes: snapshot del contador acumulado "Log Flushes" de la BD
   - #Waits:   snapshot de WRITELOG para ESTA sesión
   Los dos contadores son acumulativos; medimos el DELTA antes/después.
   ============================================================================= */

DECLARE @dbid INT = DB_ID();   -- el contador de perf usa el nombre de instancia

IF OBJECT_ID('tempdb..#Bench') IS NOT NULL DROP TABLE #Bench;
CREATE TABLE #Bench (
    Corrida     VARCHAR(20)  NOT NULL,
    Filas       INT          NOT NULL,
    ElapsedMs   INT          NULL,
    LogFlushes  BIGINT       NULL,
    WritelogMs  BIGINT       NULL
);
GO

/* =============================================================================
   A. EL SÍNTOMA — 25,000 pesajes, uno por transacción, durabilidad PLENA
      Cada INSERT en autocommit es su propia transacción -> su propio COMMIT
      -> su propio log flush sincrónico. Así graba la romana hoy.
   ============================================================================= */

TRUNCATE TABLE fact.PesajesBenchmark;
GO

DECLARE @N INT = 25000, @i INT = 1;

-- snapshot ANTES
DECLARE @flush0 BIGINT = (
    SELECT cntr_value FROM sys.dm_os_performance_counters
    WHERE counter_name = 'Log Flushes/sec'        -- es un acumulado, pese al nombre
      AND instance_name = DB_NAME());
DECLARE @wl0 BIGINT = ISNULL((
    SELECT wait_time_ms FROM sys.dm_exec_session_wait_stats
    WHERE session_id = @@SPID AND wait_type = 'WRITELOG'), 0);
DECLARE @t0 DATETIME2(3) = SYSDATETIME();

WHILE @i <= @N
BEGIN
    INSERT INTO fact.PesajesBenchmark (FechaHora, ProductorID, PesoKg)
    VALUES (SYSDATETIME(),
            @i % 3000 + 1,
            CAST(180 + (ABS(CHECKSUM(@i)) % 4200) / 10.0 AS DECIMAL(8,2)));
    SET @i += 1;
END

INSERT INTO #Bench (Corrida, Filas, ElapsedMs, LogFlushes, WritelogMs)
SELECT 'PLENA (default)', @N,
       DATEDIFF(MILLISECOND, @t0, SYSDATETIME()),
       (SELECT cntr_value FROM sys.dm_os_performance_counters
        WHERE counter_name = 'Log Flushes/sec' AND instance_name = DB_NAME()) - @flush0,
       ISNULL((SELECT wait_time_ms FROM sys.dm_exec_session_wait_stats
               WHERE session_id = @@SPID AND wait_type = 'WRITELOG'), 0) - @wl0;
GO

/* =============================================================================
   B. LA MEDICIÓN HONESTA — qué acabamos de pagar
      No mirés solo el reloj: mirá DE DÓNDE sale el tiempo.
   ============================================================================= */

SELECT * FROM #Bench WHERE Corrida = 'PLENA (default)';
GO
-- ^ Leelo así:
--   - LogFlushes ~ 25,000: un vaciado de log POR transacción. Esa es la mecánica.
--   - WritelogMs: el tiempo que la sesión pasó ESPERANDO a que el disco
--     confirmara cada flush. Es el cuello de botella, no la CPU.
--   En un EDW que auditamos, este patrón aparecía en logging fila-por-fila y
--   en retry loops: transacciones diminutas, una atrás de otra, toda la noche.

/* =============================================================================
   C. EL TRUCO (nivel BD) — DELAYED_DURABILITY = FORCED
      Misma carga, mismo loop. Lo único que cambia: el COMMIT ya no espera
      al disco. SQL Server agrupa los flushes y los hace cuando el buffer de
      log se llena (~60 KB), cuando corre sp_flush_log, o cuando CUALQUIER
      transacción plenamente durable en la misma BD confirma (y arrastra las
      diferidas pendientes). También intenta vaciar por tiempo, pero SIN
      intervalo garantizado: no es "cada ~1 s".
   ============================================================================= */

ALTER DATABASE MuuSQL_DW SET DELAYED_DURABILITY = FORCED;
GO

TRUNCATE TABLE fact.PesajesBenchmark;
GO

DECLARE @N INT = 25000, @i INT = 1;

DECLARE @flush0 BIGINT = (
    SELECT cntr_value FROM sys.dm_os_performance_counters
    WHERE counter_name = 'Log Flushes/sec' AND instance_name = DB_NAME());
DECLARE @wl0 BIGINT = ISNULL((
    SELECT wait_time_ms FROM sys.dm_exec_session_wait_stats
    WHERE session_id = @@SPID AND wait_type = 'WRITELOG'), 0);
DECLARE @t0 DATETIME2(3) = SYSDATETIME();

WHILE @i <= @N
BEGIN
    INSERT INTO fact.PesajesBenchmark (FechaHora, ProductorID, PesoKg)
    VALUES (SYSDATETIME(),
            @i % 3000 + 1,
            CAST(180 + (ABS(CHECKSUM(@i)) % 4200) / 10.0 AS DECIMAL(8,2)));
    SET @i += 1;
END

INSERT INTO #Bench (Corrida, Filas, ElapsedMs, LogFlushes, WritelogMs)
SELECT 'DELAYED (FORCED)', @N,
       DATEDIFF(MILLISECOND, @t0, SYSDATETIME()),
       (SELECT cntr_value FROM sys.dm_os_performance_counters
        WHERE counter_name = 'Log Flushes/sec' AND instance_name = DB_NAME()) - @flush0,
       ISNULL((SELECT wait_time_ms FROM sys.dm_exec_session_wait_stats
               WHERE session_id = @@SPID AND wait_type = 'WRITELOG'), 0) - @wl0;
GO

-- El veredicto, lado a lado:
SELECT Corrida, Filas, ElapsedMs,
       LogFlushes,
       FlushesPorFila = CAST(LogFlushes AS DECIMAL(10,3)) / Filas,
       WritelogMs
FROM #Bench
ORDER BY CASE Corrida WHEN 'PLENA (default)' THEN 1 ELSE 2 END;
GO
-- ^ Lo esperable (los números exactos dependen del subsistema de disco):
--   - LogFlushes cae de ~25,000 a unos pocos cientos: de 1-por-fila a
--     1-por-buffer-lleno. Esa es la palanca.
--   - WritelogMs casi desaparece: el COMMIT dejó de esperar al disco.
--   - ElapsedMs baja en consecuencia (en discos lentos, drásticamente; el
--     beneficio es proporcional a cuánto pesaba WRITELOG en el total).
--   Si en TU disco WRITELOG ya era chico, la mejora será chica: ese es
--   justamente el diagnóstico que hay que hacer ANTES de tocar durabilidad.

/* =============================================================================
   D. EL TRUCO (bisturí) — por transacción, sin tocar toda la BD
      FORCED afecta CADA transacción de la BD. Si solo querés relajar la
      durabilidad de UN proceso (la carga de la romana) y dejar el resto
      plenamente durable, dejá la BD en ALLOWED y decidilo en el COMMIT.
   ============================================================================= */

ALTER DATABASE MuuSQL_DW SET DELAYED_DURABILITY = ALLOWED;   -- vuelve a "vos decidís"
GO

-- En ALLOWED, el COMMIT manda. Transacción explícita, durabilidad diferida
-- solo acá. (Agrupar varias filas por transacción ya ayuda; el WITH le quita
-- además la espera del flush a ESTE commit.)
BEGIN TRAN;
    INSERT INTO fact.PesajesBenchmark (FechaHora, ProductorID, PesoKg)
    VALUES (SYSDATETIME(), 7, 312.40);
COMMIT TRAN WITH (DELAYED_DURABILITY = ON);
GO
-- ^ Útil cuando NO podés (o no querés) cambiar el modo de toda la BD:
--   - En ALLOWED, este COMMIT es diferido; el resto de la BD sigue pleno.
--   - En FORCED, el WITH se ignora (FORCED gana siempre).
--   - En DISABLED, el WITH se ignora (nadie difiere nada).
--   Tres estados de BD, una regla: FORCED y DISABLED mandan; ALLOWED delega.

/* =============================================================================
   E. TRAMPA 1 — NO es "asíncrono gratis": hay una ventana de pérdida
      Delayed Durability NO relaja atomicidad, consistencia ni aislamiento.
      Relaja la D de ACID: la DURABILIDAD. La transacción se reporta
      confirmada ANTES de que su log toque el disco.

      Si el motor cae de forma no limpia (corte de energía, kill -9, falla
      de hardware) entre el COMMIT y el siguiente flush, esas transacciones
      "confirmadas" se PIERDEN en el recovery. No es corrupción —la BD queda
      consistente— pero perdés trabajo que el cliente creyó guardado.
   ============================================================================= */

-- Regla de uso: NUNCA donde la pérdida de la última transacción sea
-- inaceptable o irrecuperable (pagos, asientos contables, una boleta que
-- no podés volver a leer del origen). SÍ donde el dato es reproducible:
-- staging, logs de telemetría, cargas que podés volver a correr desde la
-- fuente. La romana de pesajes califica: si se cae, se re-pesa o se re-carga
-- desde el archivo del día.
PRINT 'Trampa 1: delayed durability cambia la D de ACID, no la A/C/I.';
GO

/* =============================================================================
   F. TRAMPA 2 — no acelera lotes; primero arreglá el patrón de commits
      Delayed Durability ataca el costo de MUCHOS flushes. Si tu carga ya es
      un solo INSERT set-based (un commit, un flush), no hay nada que diferir.
      Antes de relajar durabilidad, preguntá: ¿por qué hay 25,000 commits?
      Muchas veces el fix correcto es AGRUPAR — convertir el fila-por-fila en
      set-based, o meter N filas por transacción.
   ============================================================================= */

-- Prueba: las MISMAS 25,000 filas en UN INSERT set-based, durabilidad PLENA.
ALTER DATABASE MuuSQL_DW SET DELAYED_DURABILITY = ALLOWED;
GO
TRUNCATE TABLE fact.PesajesBenchmark;
GO

DECLARE @t0 DATETIME2(3) = SYSDATETIME();

INSERT INTO fact.PesajesBenchmark (FechaHora, ProductorID, PesoKg)
SELECT SYSDATETIME(),
       n % 3000 + 1,
       CAST(180 + (ABS(CHECKSUM(n)) % 4200) / 10.0 AS DECIMAL(8,2))
FROM etl.Numeros(25000);

SELECT Corrida = 'SET-BASED (1 commit, durab. plena)',
       Filas = 25000,
       ElapsedMs = DATEDIFF(MILLISECOND, @t0, SYSDATETIME());
GO
-- ^ Suele ganarle a TODO lo anterior, y SIN renunciar a la durabilidad:
--   un commit, un flush, cero espera repetida. Moraleja: delayed durability
--   es para cuando NO podés re-arquitectar el patrón de commits (un ORM que
--   inserta fila por fila, un proceso de terceros). Si podés agrupar, agrupá.

-- Bonus operativo: forzar el vaciado de lo diferido a mano (p. ej. al final
-- de una ventana de carga, para acotar la ventana de pérdida).
EXEC sys.sp_flush_log;
GO

/* =============================================================================
   LIMPIEZA — la BD vuelve a DISABLED, el default del motor. NUNCA dejarla en
   FORCED. (El setup la deja en ALLOWED para habilitar esta demo; si querés ese
   estado de vuelta, re-corré 00-setup o cambiá la línea de abajo a ALLOWED.)
   ============================================================================= */

ALTER DATABASE MuuSQL_DW SET DELAYED_DURABILITY = DISABLED;
GO

SELECT DurabilidadActual = CASE delayed_durability
                                WHEN 0 THEN 'DISABLED'
                                WHEN 1 THEN 'ALLOWED'
                                WHEN 2 THEN 'FORCED' END
FROM sys.databases WHERE database_id = DB_ID();
GO

/* =============================================================================
   RESUMEN DE LA CARD
   - El COMMIT por defecto espera al disco (log flush sincrónico = WRITELOG).
     Con muchas transacciones chicas, ese wait es el techo de rendimiento.
   - Delayed Durability difiere el flush: el COMMIT no espera. Relaja la D de
     ACID (durabilidad), no la atomicidad ni la consistencia.
   - Tres estados de BD: DISABLED / ALLOWED / FORCED. FORCED y DISABLED mandan
     sobre el COMMIT; ALLOWED delega al COMMIT ... WITH (DELAYED_DURABILITY=ON).
   - El precio: ante caída no limpia, perdés las transacciones aún no vaciadas.
     Solo para datos reproducibles (staging, telemetría, cargas re-corribles).
   - Antes de relajar durabilidad, medí WRITELOG y preguntá por qué hay tantos
     commits: agrupar (set-based / N filas por TRAN) suele ganar sin riesgo.
   - Fabric ❌: no existe el control; almacenamiento distribuido sin log clásico.
   ============================================================================= */
