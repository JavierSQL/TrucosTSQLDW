/* =============================================================================
   00-setup-bd-demo.sql
   Cooperativa MuuSQL — "del hato al dato"
   =============================================================================
   BD sintética para la charla "Trucos de T-SQL para tu DW: kanban en vivo"
   (Charlemos de SQL Server 2026).

   Escenario: cooperativa lechera. ~3,000 productores entregan leche 2 veces al
   día durante 5 años -> ~11M filas en fact.Entregas, particionadas por mes.

   - 100% T-SQL set-based. Sin loops fila-por-fila, sin archivos externos.
   - Datos determinísticos (CHECKSUM/módulo, no RAND): cada corrida produce
     exactamente los mismos datos. Los outliers están plantados a propósito.
   - El propio setup usa varios trucos del board: tally con CROSS JOIN,
     (VALUES) como tabla, CROSS APPLY para cálculos inline, INSERT WITH(TABLOCK),
     SQL dinámico generado desde el catálogo.

   REQUISITOS: SQL Server 2017+ (CONCAT_WS, STRING_AGG), edición Developer.
   ESCALA:     editá @Escala más abajo. FULL ~11M filas (~2 GB, 2-4 min en SSD).
                                        DEMO ~1M filas (laptop modesta).
   ============================================================================= */

USE master;
GO

IF DB_ID(N'MuuSQL_DW') IS NOT NULL
BEGIN
    ALTER DATABASE MuuSQL_DW SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE MuuSQL_DW;
END
GO

CREATE DATABASE MuuSQL_DW;
GO

-- SIMPLE: habilita minimal logging para las demos de TABLOCK (card #1).
ALTER DATABASE MuuSQL_DW SET RECOVERY SIMPLE;
-- ALLOWED: necesario para el benchmark de Delayed Durability (card #9).
ALTER DATABASE MuuSQL_DW SET DELAYED_DURABILITY = ALLOWED;
GO

USE MuuSQL_DW;
GO

/* =============================================================================
   1. SCHEMAS + CONFIGURACIÓN DE ESCALA
   ============================================================================= */

EXEC ('CREATE SCHEMA dim');
EXEC ('CREATE SCHEMA fact');
EXEC ('CREATE SCHEMA stg');
EXEC ('CREATE SCHEMA etl');
EXEC ('CREATE SCHEMA cfg');
GO

CREATE TABLE cfg.SetupConfig (
    Escala         VARCHAR(4)  NOT NULL,
    NumProductores INT         NOT NULL,
    FactDesde      DATE        NOT NULL,
    FactHasta      DATE        NOT NULL
);
GO

-- ---------------------------------------------------------------------------
-- >>> EDITÁ ACÁ: 'FULL' (~11M filas) o 'DEMO' (~1M filas) <<<
-- ---------------------------------------------------------------------------
DECLARE @Escala VARCHAR(4) = 'FULL';

INSERT INTO cfg.SetupConfig (Escala, NumProductores, FactDesde, FactHasta)
SELECT @Escala,
       CASE @Escala WHEN 'FULL' THEN 3000 ELSE 600 END,
       CASE @Escala WHEN 'FULL' THEN '2021-07-01' ELSE '2024-07-01' END,
       '2026-06-30';

PRINT CONCAT('Escala seleccionada: ', @Escala);
GO

/* =============================================================================
   2. TALLY — etl.Numeros (inline TVF, el caballito de batalla del setup)
   ============================================================================= */
GO
CREATE FUNCTION etl.Numeros (@Hasta BIGINT)
RETURNS TABLE
AS RETURN
    WITH L0 AS (SELECT 1 AS c FROM (VALUES (1),(1),(1),(1),(1),(1),(1),(1),
                                           (1),(1),(1),(1),(1),(1),(1),(1)) v(c)), -- 16
         L1 AS (SELECT 1 AS c FROM L0 a CROSS JOIN L0 b),                           -- 256
         L2 AS (SELECT 1 AS c FROM L1 a CROSS JOIN L1 b),                           -- 65,536
         L3 AS (SELECT 1 AS c FROM L2 a CROSS JOIN L2 b)                            -- 4.2e9
    SELECT TOP (@Hasta)
           n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM L3;
GO

/* =============================================================================
   3. dim.Fechas — calendario completo 2021-07-01 a 2026-06-30
      (siempre rango completo: las particiones y precios no dependen de la escala)
   ============================================================================= */

CREATE TABLE dim.Fechas (
    FechaID        INT          NOT NULL CONSTRAINT PK_Fechas PRIMARY KEY,
    Fecha          DATE         NOT NULL,
    Anio           SMALLINT     NOT NULL,
    MesNum         TINYINT      NOT NULL,
    NombreMes      VARCHAR(15)  NOT NULL,
    Dia            TINYINT      NOT NULL,
    Quincena       TINYINT      NOT NULL,  -- 1 = día 1-15, 2 = día 16-fin
    DiaSemanaNum   TINYINT      NOT NULL,
    EsFinDeSemana  BIT          NOT NULL
);
GO

INSERT INTO dim.Fechas (FechaID, Fecha, Anio, MesNum, NombreMes, Dia, Quincena,
                        DiaSemanaNum, EsFinDeSemana)
SELECT CAST(CONVERT(CHAR(8), d.Fecha, 112) AS INT),
       d.Fecha,
       YEAR(d.Fecha),
       MONTH(d.Fecha),
       DATENAME(MONTH, d.Fecha),
       DAY(d.Fecha),
       CASE WHEN DAY(d.Fecha) <= 15 THEN 1 ELSE 2 END,
       DATEPART(WEEKDAY, d.Fecha),
       CASE WHEN DATENAME(WEEKDAY, d.Fecha) IN ('Saturday','Sunday','sábado','domingo')
            THEN 1 ELSE 0 END
FROM (
    SELECT DATEADD(DAY, n - 1, '2021-07-01') AS Fecha
    FROM etl.Numeros(DATEDIFF(DAY, '2021-07-01', '2026-06-30') + 1)
) AS d;
GO

/* =============================================================================
   4. dim.Rutas — 40 rutas de recolección
   ============================================================================= */

CREATE TABLE dim.Rutas (
    RutaID     INT         NOT NULL CONSTRAINT PK_Rutas PRIMARY KEY,
    CodigoRuta CHAR(3)     NOT NULL,
    NombreRuta VARCHAR(60) NOT NULL
);
GO

INSERT INTO dim.Rutas (RutaID, CodigoRuta, NombreRuta)
SELECT (z.i - 1) * 2 + s.j,
       CONCAT('R', RIGHT(CONCAT('0', (z.i - 1) * 2 + s.j), 2)),
       CONCAT('Ruta ', z.Zona, ' ', s.Sector)
FROM (VALUES
    ( 1,'San Carlos'),    ( 2,'Zarcero'),       ( 3,'Sarapiquí'),
    ( 4,'Monteverde'),    ( 5,'Turrialba'),     ( 6,'Coronado'),
    ( 7,'Poás'),          ( 8,'San Ramón'),     ( 9,'Tilarán'),
    (10,'Santa Cruz'),    (11,'Nicoya'),        (12,'Cartago'),
    (13,'Oreamuno'),      (14,'Grecia'),        (15,'Naranjo'),
    (16,'Upala'),         (17,'Guatuso'),       (18,'Los Santos'),
    (19,'Pérez Zeledón'), (20,'del Log')                    -- una de pun, solo una
) AS z(i, Zona)
CROSS JOIN (VALUES (1,'Norte'), (2,'Sur')) AS s(j, Sector);
GO

/* =============================================================================
   5. dim.Fincas — 250 fincas (50 nombres con pun x 5 réplicas)
      CodigoFinca queda SIN parsear a propósito: es la materia prima de la
      card #7 (CROSS APPLY parsing).
   ============================================================================= */

CREATE TABLE dim.Fincas (
    FincaID     INT         NOT NULL CONSTRAINT PK_Fincas PRIMARY KEY,
    CodigoFinca VARCHAR(20) NOT NULL,  -- formato 'R07-F042-T2' (ruta-finca-tanque)
    NombreFinca VARCHAR(60) NOT NULL,
    RutaID      INT         NOT NULL CONSTRAINT FK_Fincas_Rutas
                                     FOREIGN KEY REFERENCES dim.Rutas(RutaID)
);
GO

INSERT INTO dim.Fincas (FincaID, CodigoFinca, NombreFinca, RutaID)
SELECT f.FincaID,
       CONCAT('R',  RIGHT(CONCAT('0', f.RutaID), 2),
              '-F', RIGHT(CONCAT('00', f.FincaID), 3),
              '-T', f.FincaID % 3 + 1),
       CONCAT(p.Nombre, CASE r.n WHEN 1 THEN ''
                                 WHEN 2 THEN ' II'
                                 WHEN 3 THEN ' III'
                                 WHEN 4 THEN ' IV'
                                 ELSE ' V' END),
       f.RutaID
FROM (VALUES
    ( 1,'La Subconsulta'),     ( 2,'El Deadlock'),        ( 3,'Tres Joins'),
    ( 4,'La Vista Alegre'),    ( 5,'El Índice Agrupado'), ( 6,'La Recursiva'),
    ( 7,'Hato Cerrado'),       ( 8,'El Plan Estimado'),   ( 9,'Valle del Commit'),
    (10,'Lomas del Rollback'), (11,'El Trigger Dormido'), (12,'La Cláusula'),
    (13,'Potrero NOLOCK'),     (14,'La Llave Foránea'),   (15,'El Esquema Estrella'),
    (16,'Rincón del Merge'),   (17,'Alto Paralelismo'),   (18,'La Cardinalidad'),
    (19,'Brisas del Buffer'),  (20,'Monte Cursor'),       (21,'El Checkpoint'),
    (22,'La Colmena Agrupada'),(23,'Finca Sin Filtro'),   (24,'El Espejo'),
    (25,'La Bitácora'),        (26,'Cumbre del Failover'),(27,'El Heap'),
    (28,'La Estadística'),     (29,'Cerro Particionado'), (30,'El Snapshot'),
    (31,'La Colación'),        (32,'Bajo Latch'),         (33,'El Predicado'),
    (34,'La Semilla'),         (35,'Monte Escalar'),      (36,'El Spool'),
    (37,'La Tabla Temporal'),  (38,'Paso del Pivote'),    (39,'El Agregado'),
    (40,'La Correlación'),     (41,'Hato Distribuido'),   (42,'El Cuello de Botella'),
    (43,'La Ventana'),         (44,'Llano Secuencial'),   (45,'El Optimista'),
    (46,'La Persistencia'),    (47,'Alturas del Cache'),  (48,'El Lote'),
    (49,'La Concurrencia'),    (50,'Punto de Control')
) AS p(i, Nombre)
CROSS JOIN (SELECT n FROM etl.Numeros(5)) AS r
CROSS APPLY (SELECT FincaID = (p.i - 1) * 5 + r.n,
                    RutaID  = ((p.i - 1) * 5 + r.n) % 40 + 1) AS f;
GO

/* =============================================================================
   6. dim.PreciosLitro — precio por quincena x categoría
      SOLO VigenciaDesde: el fin de vigencia se deriva con LEAD() (card #4).
   ============================================================================= */

CREATE TABLE dim.PreciosLitro (
    PrecioID      INT          NOT NULL IDENTITY(1,1) CONSTRAINT PK_PreciosLitro PRIMARY KEY,
    Categoria     CHAR(1)      NOT NULL,
    VigenciaDesde DATE         NOT NULL,
    PrecioLitro   DECIMAL(8,2) NOT NULL,
    CONSTRAINT UQ_PreciosLitro UNIQUE (Categoria, VigenciaDesde)
);
GO

INSERT INTO dim.PreciosLitro (Categoria, VigenciaDesde, PrecioLitro)
SELECT c.Categoria,
       f.Fecha,
       -- base por categoría + tendencia inflacionaria + ruido determinístico
       c.Base
       + q.IdxQuincena * 0.90
       + (ABS(CHECKSUM(c.Categoria, f.FechaID)) % 60 - 30) / 10.0
FROM dim.Fechas AS f
CROSS APPLY (SELECT IdxQuincena = DATEDIFF(MONTH, '2021-07-01', f.Fecha) * 2
                                + f.Quincena - 1) AS q
CROSS JOIN (VALUES ('A', 285.0), ('B', 255.0), ('C', 225.0)) AS c(Categoria, Base)
WHERE f.Dia IN (1, 16);
GO

/* =============================================================================
   7. dim.Productores — SCD2 manual
      - LoadHash BINARY(32): detección de cambios con SHA2_256 (card #1)
        (SHA1 está deprecado desde SQL 2016; SHA2_512 sería overkill acá)
      - Índice UNIQUE filtrado: garantiza UNA versión vigente por BK (card #1)
      - ~50% con 1 versión histórica, ~17% con 2 (cards #1, #8 tienen historia real)
   ============================================================================= */

CREATE TABLE dim.Productores (
    ProductorID            INT          NOT NULL IDENTITY(1,1)
                                        CONSTRAINT PK_Productores PRIMARY KEY,
    CodigoProductor        CHAR(5)      NOT NULL,  -- BK: 'P0001'
    NombreProductor        VARCHAR(80)  NOT NULL,
    Categoria              CHAR(1)      NOT NULL,  -- A / B / C (calidad-volumen)
    CertificacionOrganica  BIT          NOT NULL,
    RutaID                 INT          NOT NULL CONSTRAINT FK_Productores_Rutas
                                        FOREIGN KEY REFERENCES dim.Rutas(RutaID),
    FincaID                INT          NOT NULL CONSTRAINT FK_Productores_Fincas
                                        FOREIGN KEY REFERENCES dim.Fincas(FincaID),
    LoadHash               BINARY(32)   NOT NULL,
    DimStart               DATE         NOT NULL,
    DimEnd                 DATE         NULL,      -- NULL = versión vigente
    Deleted                BIT          NOT NULL CONSTRAINT DF_Productores_Deleted DEFAULT (0)
);
GO

-- La defensa contra "dos versiones vigentes del mismo productor" (card #1)
CREATE UNIQUE NONCLUSTERED INDEX UQ_Productores_Vigentes
    ON dim.Productores (CodigoProductor)
    INCLUDE (ProductorID, LoadHash)
    WHERE DimEnd IS NULL;
GO

DECLARE @NumProductores INT = (SELECT NumProductores FROM cfg.SetupConfig);

-- Base determinística: atributos actuales + fechas de cambio por productor
WITH Nombres(i, Nombre) AS (SELECT * FROM (VALUES
    ( 1,'José'),     ( 2,'María'),    ( 3,'Carlos'),  ( 4,'Ana'),      ( 5,'Luis'),
    ( 6,'Carmen'),   ( 7,'Jorge'),    ( 8,'Rosa'),    ( 9,'Manuel'),   (10,'Marta'),
    (11,'Rafael'),   (12,'Elena'),    (13,'Gerardo'), (14,'Patricia'), (15,'Álvaro'),
    (16,'Silvia'),   (17,'Rodrigo'),  (18,'Flor'),    (19,'Marvin'),   (20,'Xinia'),
    (21,'Óscar'),    (22,'Grettel'),  (23,'Freddy'),  (24,'Hazel'),    (25,'Olman')
) v(i, Nombre)),
Apellidos(i, Apellido) AS (SELECT * FROM (VALUES
    ( 1,'Rodríguez'),( 2,'Vargas'),   ( 3,'Jiménez'), ( 4,'Solano'),   ( 5,'Araya'),
    ( 6,'Mora'),     ( 7,'Castro'),   ( 8,'Rojas'),   ( 9,'Quesada'),  (10,'Salas'),
    (11,'Alfaro'),   (12,'Chacón'),   (13,'Picado'),  (14,'Ulate'),    (15,'Barrantes'),
    (16,'Cordero'),  (17,'Gurdian'),   (18,'Sibaja'),  (19,'Murillo'),  (20,'Villalobos'),
    (21,'Arguedas'), (22,'Esquivel'), (23,'Camacho'), (24,'Zúñiga')
) v(i, Apellido)),
Base AS (
    SELECT t.n,
           CodigoProductor = CONCAT('P', RIGHT(CONCAT('000', t.n), 4)),
           NombreProductor = CONCAT(nb.Nombre, ' ', a1.Apellido, ' ', a2.Apellido),
           Categoria       = CASE WHEN t.n % 10 <= 2 THEN 'A'
                                  WHEN t.n % 10 <= 6 THEN 'B'
                                  ELSE 'C' END,
           Organica        = CAST(CASE WHEN t.n % 7 = 0 THEN 1 ELSE 0 END AS BIT),
           RutaID          = (t.n * 13) % 40 + 1,
           FincaID         = (t.n * 17) % 250 + 1,
           FechaCambio1    = DATEADD(DAY, (t.n * 37) % 500, '2022-01-01'), -- 2022-01..2023-05
           FechaCambio2    = DATEADD(DAY, (t.n * 53) % 500, '2023-08-01')  -- 2023-08..2024-12
    FROM etl.Numeros(@NumProductores) AS t
    INNER JOIN Nombres   nb ON nb.i = (t.n * 7)  % 25 + 1
    INNER JOIN Apellidos a1 ON a1.i = (t.n * 11) % 24 + 1
    INNER JOIN Apellidos a2 ON a2.i = (t.n * 17) % 24 + 1
),
Versiones AS (
    -- v1 cerrada: existe para n%2=0 (categoría anterior distinta)
    SELECT b.CodigoProductor, b.NombreProductor,
           Categoria = CASE b.Categoria WHEN 'A' THEN 'B' WHEN 'B' THEN 'C' ELSE 'A' END,
           b.Organica,
           RutaID   = CASE WHEN b.n % 6 = 0 THEN b.RutaID % 40 + 1 ELSE b.RutaID END,
           b.FincaID,
           DimStart = CAST('2021-07-01' AS DATE),
           DimEnd   = DATEADD(DAY, -1, b.FechaCambio1),
           Orden    = 1
    FROM Base b WHERE b.n % 2 = 0
    UNION ALL
    -- v2 cerrada: solo para n%6=0 (además cambió de ruta)
    SELECT b.CodigoProductor, b.NombreProductor, b.Categoria, b.Organica,
           RutaID   = b.RutaID % 40 + 1,
           b.FincaID,
           DimStart = b.FechaCambio1,
           DimEnd   = DATEADD(DAY, -1, b.FechaCambio2),
           Orden    = 2
    FROM Base b WHERE b.n % 6 = 0
    UNION ALL
    -- versión vigente (todos)
    SELECT b.CodigoProductor, b.NombreProductor, b.Categoria, b.Organica, b.RutaID,
           b.FincaID,
           DimStart = CASE WHEN b.n % 6 = 0 THEN b.FechaCambio2
                           WHEN b.n % 2 = 0 THEN b.FechaCambio1
                           ELSE CAST('2021-07-01' AS DATE) END,
           DimEnd   = NULL,
           Orden    = 3
    FROM Base b
)
INSERT INTO dim.Productores (CodigoProductor, NombreProductor, Categoria,
                             CertificacionOrganica, RutaID, FincaID,
                             LoadHash, DimStart, DimEnd)
SELECT v.CodigoProductor, v.NombreProductor, v.Categoria, v.Organica,
       v.RutaID, v.FincaID,
       -- CONCAT_WS con separador: la lección de la card #1 aplicada al setup
       HASHBYTES('SHA2_256', CONCAT_WS('|',
           v.CodigoProductor, v.NombreProductor, v.Categoria,
           v.Organica, v.RutaID, v.FincaID)),
       v.DimStart, v.DimEnd
FROM Versiones v
ORDER BY v.CodigoProductor, v.Orden;
GO

-- Los protagonistas de la card #6 viven en Monte Cursor (FincaID 96-100).
-- P0101 / P0404 / P0555: aguarán la leche en mar-abr 2025 (litros arriba, grasa abajo).
UPDATE dim.Productores
SET FincaID = 96
WHERE CodigoProductor IN ('P0101', 'P0404', 'P0555');
GO

/* =============================================================================
   8. dim.ProductoresTemporal — temporal table con historia retro-fechada (card #10)
      Truco de seed: la tabla de historia se llena ANTES de encender
      SYSTEM_VERSIONING (las filas GENERATED ALWAYS no se pueden retro-fechar).
   ============================================================================= */

CREATE TABLE dim.ProductoresTemporal (
    CodigoProductor        CHAR(5)      NOT NULL
                           CONSTRAINT PK_ProductoresTemporal PRIMARY KEY,
    NombreProductor        VARCHAR(80)  NOT NULL,
    Categoria              CHAR(1)      NOT NULL,
    CertificacionOrganica  BIT          NOT NULL,
    RutaID                 INT          NOT NULL,
    FincaID                INT          NOT NULL,
    ValidFrom              DATETIME2(0) GENERATED ALWAYS AS ROW START NOT NULL,
    ValidTo                DATETIME2(0) GENERATED ALWAYS AS ROW END   NOT NULL,
    PERIOD FOR SYSTEM_TIME (ValidFrom, ValidTo)
);
GO

-- Historia: tabla "normal" (sin PERIOD) que después se engancha como HISTORY_TABLE
CREATE TABLE dim.ProductoresTemporal_Hist (
    CodigoProductor        CHAR(5)      NOT NULL,
    NombreProductor        VARCHAR(80)  NOT NULL,
    Categoria              CHAR(1)      NOT NULL,
    CertificacionOrganica  BIT          NOT NULL,
    RutaID                 INT          NOT NULL,
    FincaID                INT          NOT NULL,
    ValidFrom              DATETIME2(0) NOT NULL,
    ValidTo                DATETIME2(0) NOT NULL
);
GO

-- 1) Fila actual de cada productor (ValidFrom = ahora, lo pone el motor)
INSERT INTO dim.ProductoresTemporal
       (CodigoProductor, NombreProductor, Categoria, CertificacionOrganica, RutaID, FincaID)
SELECT CodigoProductor, NombreProductor, Categoria, CertificacionOrganica, RutaID, FincaID
FROM dim.Productores
WHERE DimEnd IS NULL;

-- 2) Historia retro-fechada, encadenada SIN huecos hasta el ValidFrom actual
DECLARE @Ahora DATETIME2(0) = (SELECT MIN(ValidFrom) FROM dim.ProductoresTemporal);

INSERT INTO dim.ProductoresTemporal_Hist
       (CodigoProductor, NombreProductor, Categoria, CertificacionOrganica,
        RutaID, FincaID, ValidFrom, ValidTo)
-- versiones cerradas del SCD2 (ValidTo = inicio de la siguiente versión)
SELECT p.CodigoProductor, p.NombreProductor, p.Categoria, p.CertificacionOrganica,
       p.RutaID, p.FincaID,
       CAST(p.DimStart AS DATETIME2(0)),
       CAST(DATEADD(DAY, 1, p.DimEnd) AS DATETIME2(0))
FROM dim.Productores p
WHERE p.DimEnd IS NOT NULL
UNION ALL
-- puente: atributos actuales desde su DimStart hasta el instante del INSERT de arriba
SELECT p.CodigoProductor, p.NombreProductor, p.Categoria, p.CertificacionOrganica,
       p.RutaID, p.FincaID,
       CAST(p.DimStart AS DATETIME2(0)),
       @Ahora
FROM dim.Productores p
WHERE p.DimEnd IS NULL;
GO

ALTER TABLE dim.ProductoresTemporal
    SET (SYSTEM_VERSIONING = ON (
        HISTORY_TABLE = dim.ProductoresTemporal_Hist,
        DATA_CONSISTENCY_CHECK = ON));
GO

/* =============================================================================
   9. PARTICIONAMIENTO MENSUAL — función y esquema generados desde un tally
      (adelanto de la card #12: el SQL que escribe SQL)
   ============================================================================= */

DECLARE @Limites NVARCHAR(MAX);

SELECT @Limites = STRING_AGG(
           CONVERT(CHAR(8), DATEADD(MONTH, n - 1, '2021-07-01'), 112), ', ')
           WITHIN GROUP (ORDER BY n)
FROM etl.Numeros(61);   -- 2021-07-01 ... 2026-07-01 -> 62 particiones

EXEC ('CREATE PARTITION FUNCTION PF_EntregasMes (INT) AS RANGE RIGHT FOR VALUES ('
      + @Limites + ')');
EXEC ('CREATE PARTITION SCHEME PS_EntregasMes AS PARTITION PF_EntregasMes ALL TO ([PRIMARY])');
GO

/* =============================================================================
   10. fact.Entregas — el corazón: ~11M entregas de leche en 5 años
   ============================================================================= */

CREATE TABLE fact.Entregas (
    FechaID          INT           NOT NULL,
    ProductorID      INT           NOT NULL,
    FincaID          INT           NOT NULL,
    Turno            TINYINT       NOT NULL,  -- 1 = ordeño AM, 2 = ordeño PM
    Litros           DECIMAL(8,2)  NOT NULL,
    TemperaturaC     DECIMAL(4,1)  NOT NULL,  -- tanque de frío, ideal 3.5-5.0
    PctGrasa         DECIMAL(4,2)  NOT NULL,
    PctProteina      DECIMAL(4,2)  NOT NULL,
    CelulasSomaticas INT           NOT NULL,  -- células/ml, >800K = alerta sanitaria
    CodigoBoleta     VARCHAR(25)   NOT NULL,
    CONSTRAINT PK_Entregas PRIMARY KEY CLUSTERED (FechaID, ProductorID, Turno)
        ON PS_EntregasMes (FechaID)
) ON PS_EntregasMes (FechaID);
GO

DECLARE @FactDesde DATE = (SELECT FactDesde FROM cfg.SetupConfig),
        @FactHasta DATE = (SELECT FactHasta FROM cfg.SetupConfig),
        @Anio      INT,
        @Filas     BIGINT = 0;

SET @Anio = YEAR(@FactDesde);

-- Carga por año: progreso visible y transacciones razonables
WHILE @Anio <= YEAR(@FactHasta)
BEGIN
    INSERT INTO fact.Entregas WITH (TABLOCK)
           (FechaID, ProductorID, FincaID, Turno, Litros, TemperaturaC,
            PctGrasa, PctProteina, CelulasSomaticas, CodigoBoleta)
    SELECT f.FechaID,
           p.ProductorID,
           p.FincaID,
           t.Turno,
           -- outlier "agua añadida" (mar-abr 2025): litros suben, grasa baja
           CASE WHEN o.EsAguador = 1
                THEN ROUND(c.LitrosBase * 1.35, 1)
                ELSE c.LitrosBase END,
           c.Temperatura,
           CASE WHEN o.EsAguador = 1
                THEN ROUND(c.Grasa * 0.65, 2)
                ELSE c.Grasa END,
           c.Proteina,
           -- outlier sanitario (sep-oct 2024): células somáticas x9
           CASE WHEN o.EsSanitario = 1
                THEN c.Celulas * 9
                ELSE c.Celulas END,
           CONCAT('B-', f.FechaID, '-', p.CodigoProductor, '-', t.Turno)
    FROM dim.Fechas AS f
    INNER JOIN dim.Productores AS p
        ON p.DimEnd IS NULL AND p.Deleted = 0
    CROSS JOIN (VALUES (CAST(1 AS TINYINT)), (CAST(2 AS TINYINT))) AS t(Turno)
    -- cálculo inline reutilizable: el patrón de la card #7 trabajando en el setup
    CROSS APPLY (
        SELECT LitrosBase = CAST(ROUND(
                   CASE WHEN x.Calc < 5 THEN 5 ELSE x.Calc END, 1) AS DECIMAL(8,2)),
               Temperatura = CAST(3.5
                   + (ABS(CHECKSUM(t.Turno, f.FechaID, p.ProductorID)) % 16) / 10.0
                   AS DECIMAL(4,1)),
               Grasa = CAST(3.40
                   + (p.ProductorID * 3) % 80 / 100.0
                   + (ABS(CHECKSUM(f.FechaID, p.ProductorID)) % 31 - 15) / 100.0
                   AS DECIMAL(4,2)),
               Proteina = CAST(3.00
                   + (p.ProductorID * 5) % 45 / 100.0
                   + (ABS(CHECKSUM(p.ProductorID, f.FechaID)) % 21 - 10) / 100.0
                   AS DECIMAL(4,2)),
               Celulas = 150000
                   + p.ProductorID % 17 * 12000
                   + ABS(CHECKSUM(f.FechaID, p.ProductorID, 7)) % 120000
        FROM (
            SELECT Calc =
                -- base por categoría x factor personal x estacionalidad + ruido
                CASE p.Categoria WHEN 'A' THEN 130.0 WHEN 'B' THEN 95.0 ELSE 70.0 END
                * (0.80 + p.ProductorID % 41 / 100.0)
                * CASE WHEN f.MesNum BETWEEN 5 AND 11 THEN 1.12 ELSE 0.95 END
                + (ABS(CHECKSUM(p.ProductorID, f.FechaID, t.Turno)) % 3001 - 1500) / 100.0
        ) AS x
    ) AS c
    CROSS APPLY (
        SELECT EsAguador = CASE WHEN p.CodigoProductor IN ('P0101','P0404','P0555')
                                 AND f.FechaID BETWEEN 20250301 AND 20250430
                                THEN 1 ELSE 0 END,
               EsSanitario = CASE WHEN p.CodigoProductor IN ('P0077','P0230')
                                   AND f.FechaID BETWEEN 20240901 AND 20241031
                                  THEN 1 ELSE 0 END
    ) AS o
    WHERE f.Fecha >= @FactDesde
      AND f.Fecha <= @FactHasta
      AND f.Anio   = @Anio;

    SET @Filas += @@ROWCOUNT;
    PRINT CONCAT('  fact.Entregas — año ', @Anio, ' cargado. Acumulado: ',
                 FORMAT(@Filas, 'N0'), ' filas.');
    SET @Anio += 1;
END
GO

-- Índice alineado (mismo partition scheme: requisito para SWITCH en card #11)
CREATE NONCLUSTERED INDEX IX_Entregas_Productor
    ON fact.Entregas (ProductorID, FechaID)
    INCLUDE (Litros, PctGrasa, PctProteina, CelulasSomaticas)
    ON PS_EntregasMes (FechaID);
GO

/* =============================================================================
   11. Tablas para PARTITION SWITCHING (card #11)
       - fact.EntregasSwitch: mayo 2026 "re-liquidado", listo para switchear
       - fact.EntregasEmpty:  para vaciar particiones por metadata
       Requisito: schema + índices idénticos + mismo partition scheme.
   ============================================================================= */

CREATE TABLE fact.EntregasSwitch (
    FechaID          INT           NOT NULL,
    ProductorID      INT           NOT NULL,
    FincaID          INT           NOT NULL,
    Turno            TINYINT       NOT NULL,
    Litros           DECIMAL(8,2)  NOT NULL,
    TemperaturaC     DECIMAL(4,1)  NOT NULL,
    PctGrasa         DECIMAL(4,2)  NOT NULL,
    PctProteina      DECIMAL(4,2)  NOT NULL,
    CelulasSomaticas INT           NOT NULL,
    CodigoBoleta     VARCHAR(25)   NOT NULL,
    CONSTRAINT PK_EntregasSwitch PRIMARY KEY CLUSTERED (FechaID, ProductorID, Turno)
        ON PS_EntregasMes (FechaID)
) ON PS_EntregasMes (FechaID);

CREATE NONCLUSTERED INDEX IX_EntregasSwitch_Productor
    ON fact.EntregasSwitch (ProductorID, FechaID)
    INCLUDE (Litros, PctGrasa, PctProteina, CelulasSomaticas)
    ON PS_EntregasMes (FechaID);
GO

CREATE TABLE fact.EntregasEmpty (
    FechaID          INT           NOT NULL,
    ProductorID      INT           NOT NULL,
    FincaID          INT           NOT NULL,
    Turno            TINYINT       NOT NULL,
    Litros           DECIMAL(8,2)  NOT NULL,
    TemperaturaC     DECIMAL(4,1)  NOT NULL,
    PctGrasa         DECIMAL(4,2)  NOT NULL,
    PctProteina      DECIMAL(4,2)  NOT NULL,
    CelulasSomaticas INT           NOT NULL,
    CodigoBoleta     VARCHAR(25)   NOT NULL,
    CONSTRAINT PK_EntregasEmpty PRIMARY KEY CLUSTERED (FechaID, ProductorID, Turno)
        ON PS_EntregasMes (FechaID)
) ON PS_EntregasMes (FechaID);

CREATE NONCLUSTERED INDEX IX_EntregasEmpty_Productor
    ON fact.EntregasEmpty (ProductorID, FechaID)
    INCLUDE (Litros, PctGrasa, PctProteina, CelulasSomaticas)
    ON PS_EntregasMes (FechaID);
GO

-- Mayo 2026 re-liquidado: mismas boletas, litros corregidos +0.5%
INSERT INTO fact.EntregasSwitch WITH (TABLOCK)
       (FechaID, ProductorID, FincaID, Turno, Litros, TemperaturaC,
        PctGrasa, PctProteina, CelulasSomaticas, CodigoBoleta)
SELECT FechaID, ProductorID, FincaID, Turno,
       ROUND(Litros * 1.005, 2),
       TemperaturaC, PctGrasa, PctProteina, CelulasSomaticas, CodigoBoleta
FROM fact.Entregas
WHERE FechaID BETWEEN 20260501 AND 20260531;
GO

/* =============================================================================
   12. stg.ProductoresNuevos — lote de staging para las demos de carga (#1, #8)
       Mezcla: 30 nuevos + 60 con cambios + 60 idénticos + 20 idénticos-pero-sucios
       (espacios y casing: para que la normalización del hash demuestre su valor)
   ============================================================================= */

CREATE TABLE stg.ProductoresNuevos (
    CodigoProductor        VARCHAR(10) NOT NULL,  -- VARCHAR ancho: viene "del origen"
    NombreProductor        VARCHAR(80) NOT NULL,
    Categoria              VARCHAR(5)  NOT NULL,
    CertificacionOrganica  BIT         NOT NULL,
    RutaID                 INT         NOT NULL,
    FincaID                INT         NOT NULL
);
GO

DECLARE @NumProductores INT = (SELECT NumProductores FROM cfg.SetupConfig);

-- 30 productores nuevos (códigos posteriores al último existente)
INSERT INTO stg.ProductoresNuevos
SELECT CONCAT('P', RIGHT(CONCAT('000', @NumProductores + n), 4)),
       CONCAT('Productor Nuevo ', n),
       CASE n % 3 WHEN 0 THEN 'A' WHEN 1 THEN 'B' ELSE 'C' END,
       CAST(n % 5 / 4 AS BIT),
       n % 40 + 1,
       n % 250 + 1
FROM etl.Numeros(30);

-- 60 existentes CON cambio real (suben de categoría)
INSERT INTO stg.ProductoresNuevos
SELECT TOP (60)
       p.CodigoProductor, p.NombreProductor,
       CASE p.Categoria WHEN 'C' THEN 'B' WHEN 'B' THEN 'A' ELSE 'A' END,
       p.CertificacionOrganica, p.RutaID, p.FincaID
FROM dim.Productores p
WHERE p.DimEnd IS NULL AND p.ProductorID % 11 = 0 AND p.Categoria <> 'A'
ORDER BY p.ProductorID;

-- 60 existentes idénticos (el hash debe decir "nada que hacer")
INSERT INTO stg.ProductoresNuevos
SELECT TOP (60)
       p.CodigoProductor, p.NombreProductor, p.Categoria,
       p.CertificacionOrganica, p.RutaID, p.FincaID
FROM dim.Productores p
WHERE p.DimEnd IS NULL AND p.ProductorID % 13 = 0
ORDER BY p.ProductorID;

-- 20 idénticos PERO sucios: espacios + lowercase
-- (sin UPPER/LTRIM/RTRIM en el hash, esto generaría falsos cambios)
INSERT INTO stg.ProductoresNuevos
SELECT TOP (20)
       CONCAT('  ', p.CodigoProductor, ' '),
       LOWER(p.NombreProductor),
       LOWER(p.Categoria),
       p.CertificacionOrganica, p.RutaID, p.FincaID
FROM dim.Productores p
WHERE p.DimEnd IS NULL AND p.ProductorID % 17 = 0
ORDER BY p.ProductorID;
GO

/* =============================================================================
   13. cfg.Bonificaciones — seed PARCIAL a propósito
       La card #2 completa el set con (VALUES) EXCEPT SELECT, idempotente.
   ============================================================================= */

CREATE TABLE cfg.Bonificaciones (
    Codigo        VARCHAR(10)  NOT NULL CONSTRAINT PK_Bonificaciones PRIMARY KEY,
    Concepto      VARCHAR(60)  NOT NULL,
    MontoPorLitro DECIMAL(8,2) NOT NULL
);

INSERT INTO cfg.Bonificaciones (Codigo, Concepto, MontoPorLitro)
VALUES ('ORG',  'Certificación orgánica', 12.50),
       ('FRIO', 'Tanque de frío',          4.00),
       ('VOL',  'Volumen >200 L/día',      6.00);
GO

/* =============================================================================
   14. Soporte para cards #3 y #9
   ============================================================================= */

-- Log de ejecuciones ETL: lo usa la plantilla TRY/CATCH + XACT_ABORT (card #3)
CREATE TABLE etl.EjecucionesLog (
    EjecucionID    INT            NOT NULL IDENTITY(1,1)
                                  CONSTRAINT PK_EjecucionesLog PRIMARY KEY,
    Proceso        SYSNAME        NOT NULL,
    Inicio         DATETIME2(3)   NOT NULL CONSTRAINT DF_EjecucionesLog_Inicio
                                  DEFAULT (SYSDATETIME()),
    Fin            DATETIME2(3)   NULL,
    FilasAfectadas INT            NULL,
    Estado         VARCHAR(20)    NOT NULL CONSTRAINT DF_EjecucionesLog_Estado
                                  DEFAULT ('EN PROCESO'),
    Mensaje        NVARCHAR(2048) NULL
);
GO

-- Destino del benchmark de Delayed Durability (card #9): pesajes de romana
CREATE TABLE fact.PesajesBenchmark (
    PesajeID    BIGINT        NOT NULL IDENTITY(1,1)
                              CONSTRAINT PK_PesajesBenchmark PRIMARY KEY,
    FechaHora   DATETIME2(3)  NOT NULL,
    ProductorID INT           NOT NULL,
    PesoKg      DECIMAL(8,2)  NOT NULL
);
GO

/* =============================================================================
   15. RESUMEN FINAL — sanity check
   ============================================================================= */

SELECT Tabla = 'dim.Fechas',              Filas = COUNT_BIG(*) FROM dim.Fechas
UNION ALL SELECT 'dim.Rutas',                     COUNT_BIG(*) FROM dim.Rutas
UNION ALL SELECT 'dim.Fincas',                    COUNT_BIG(*) FROM dim.Fincas
UNION ALL SELECT 'dim.PreciosLitro',              COUNT_BIG(*) FROM dim.PreciosLitro
UNION ALL SELECT 'dim.Productores (total)',       COUNT_BIG(*) FROM dim.Productores
UNION ALL SELECT 'dim.Productores (vigentes)',    COUNT_BIG(*) FROM dim.Productores WHERE DimEnd IS NULL
UNION ALL SELECT 'dim.ProductoresTemporal',       COUNT_BIG(*) FROM dim.ProductoresTemporal
UNION ALL SELECT 'dim.ProductoresTemporal_Hist',  COUNT_BIG(*) FROM dim.ProductoresTemporal_Hist
UNION ALL SELECT 'fact.Entregas',                 COUNT_BIG(*) FROM fact.Entregas
UNION ALL SELECT 'fact.EntregasSwitch',           COUNT_BIG(*) FROM fact.EntregasSwitch
UNION ALL SELECT 'stg.ProductoresNuevos',         COUNT_BIG(*) FROM stg.ProductoresNuevos
UNION ALL SELECT 'cfg.Bonificaciones',            COUNT_BIG(*) FROM cfg.Bonificaciones
ORDER BY Tabla;

-- Distribución por partición (las primeras y últimas deben tener datos según escala)
SELECT p.partition_number  AS Particion,
       prv.value           AS LimiteInferior,
       p.rows              AS Filas
FROM sys.partitions AS p
LEFT JOIN sys.partition_range_values AS prv
    ON prv.function_id = (SELECT function_id FROM sys.partition_functions
                          WHERE name = 'PF_EntregasMes')
   AND prv.boundary_id = p.partition_number - 1
WHERE p.object_id = OBJECT_ID('fact.Entregas')
  AND p.index_id  = 1
  AND p.rows > 0
ORDER BY p.partition_number;

PRINT '=============================================================';
PRINT ' MuuSQL_DW lista. Del hato al dato.';
PRINT ' Outliers plantados: P0101/P0404/P0555 (agua, mar-abr 2025,';
PRINT ' finca Monte Cursor) y P0077/P0230 (sanitario, sep-oct 2024).';
PRINT '=============================================================';
GO
