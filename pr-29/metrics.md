### Cua Driver Bench: the three failing tasks

Measured on Apple M5 Ultra, macOS 27.2, debug build, Serein's built-in Linux computer (Debian 13 arm64, 1920x1080), Cua Driver cua-driver-rs v0.53.2; one live run per task.

| Metric | Before (median) | After (median) | Change | Verdict | Runs | Range before → after |
|---|---:|---:|---:|---|---:|---|
| MB-09 score (drag to reorder) | 0.05 score | 1.00 score | +1900.0% | better | 1 / 1 | 0.05–0.05 → 1.00–1.00 |
| CDB-G02 score (calendar, chat, Calc workbook) | 0.80 score | 1.00 score | +25.0% | better | 1 / 1 | 0.80–0.80 → 1.00–1.00 |
| CDB-G03 score (mail, Calc, GnuCash reconciliation) | 0.45 score | 0.45 score | +0.0% | within noise | 1 / 1 | 0.45–0.45 → 0.45–0.45 |

How each number was measured:

- MB-09 score (drag to reorder): `SEREIN_BENCH_CUA=1 Serein --bench-cua MB-09`
- CDB-G02 score (calendar, chat, Calc workbook): `SEREIN_BENCH_CUA=1 Serein --bench-cua CDB-G02`
- CDB-G03 score (mail, Calc, GnuCash reconciliation): `SEREIN_BENCH_CUA=1 Serein --bench-cua CDB-G03`
