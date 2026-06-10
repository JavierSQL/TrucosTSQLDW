# Trucos de T-SQL para tu DW — demos

Código de demostración de la serie **Cuadernos Primus — Trucos de T-SQL para tu DW**, nacida de la charla del mismo nombre (*Charlemos de SQL Server 2026*). Cada script `NN-*.sql` es el acompañante reproducible de un cuaderno de la serie: el truco completo, sus trampas, y los casos que se ven en producción.

## La Cooperativa MuuSQL

Los scripts corren sobre `MuuSQL_DW`, una base **sintética** que modela una cooperativa lechera —~3,000 productores que entregan leche dos veces al día durante cinco años, ~11M filas en `fact.Entregas`—. MuuSQL no es un cliente: es un escenario que construimos para **reproducir casos reales de un EDW auditado sin exponer al cliente**. Los datos son determinísticos (se generan con `CHECKSUM`/módulo, no `RAND`), así que cada corrida produce exactamente las mismas filas, con los outliers plantados a propósito.

## Requisitos

- **SQL Server 2017+** (los generadores usan `CONCAT_WS` y `STRING_AGG`). Edición **Developer** (gratis) sirve de sobra.
- Algunos trucos individuales corren en versiones anteriores —el mínimo está indicado en cada cuaderno—, pero el *harness* de datos de este repo necesita 2017+.

## Cómo correrlo

1. **Corré primero `00-setup-bd-demo.sql`.** Crea (y recrea) la base `MuuSQL_DW` con todo el esquema y los datos. Adentro, editá `@Escala`:
   - `FULL` → ~11M filas (~2 GB, 2-4 min en SSD).
   - `DEMO` → ~1M filas (laptop modesta).
2. **Cada `NN-*.sql` es independiente.** Abrílo y `F5`. Casi todos van envueltos en `BEGIN TRAN ... ROLLBACK`, así que son **repetibles**: la base queda intacta después de cada corrida.

## Mapa de demos

| # | Script | Truco |
|---|--------|-------|
| 00 | `00-setup-bd-demo.sql` | Construye `MuuSQL_DW` (correr primero) |
| 01 | `01-hashbytes-loadhash.sql` | HASHBYTES + LoadHash: detectar cambios sin comparar 30 columnas |
| 02 | `02-values-except-insert.sql` | `(VALUES) EXCEPT SELECT`: el INSERT idempotente |
| 03 | `03-trycatch-xactabort-throw.sql` | TRY/CATCH + XACT_ABORT + THROW: la plantilla del SP de ETL |
| 04 | `04-lead-lag-vigencias.sql` | LEAD/LAG: vigencias sin self-join |
| 05 | `05-window-frames.sql` | Las dos trampas del window frame |
| 06 | `06-outliers-stdev-zscore.sql` | Z-score con STDEV + window: outliers en una pasada |
| 07 | `07-cross-apply-parsing.sql` | CROSS APPLY: parsear un código empacado sin UDF escalar |
| 08 | `08-merge-output-scd2.sql` | MERGE + OUTPUT $action: SCD2 atómico sin pisar la historia |
| 09 | `09-delayed-durability-benchmark.sql` | Delayed Durability: el commit que no espera al disco |
| 10 | `10-temporal-tables-system-time.sql` | Temporal tables: el point-in-time que mantiene el motor |
| 11 | `11-partition-switching.sql` | Partition switching: reemplazar un mes por metadata |
| 12 | `12-metaprogramacion-information-schema.sql` | Meta-programación: el SQL que escribe el SQL desde el catálogo |

## Licencia

MIT — ver [LICENSE](LICENSE). Usalo, adaptalo, llevátelo a tu DW.
