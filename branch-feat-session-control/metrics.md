### Assistant checks: no regressions

Measured on Apple silicon Mac, macOS 27.2, debug build (swift build), merge-base 668e720 vs feat/session-control.

| Metric | Before (median) | After (median) | Change | Verdict | Runs | Range before → after |
|---|---:|---:|---:|---|---:|---|
| Assistant core check parts passing | 132 parts | 132 parts | +0.0% | within noise | 1 / 1 | 132–132 → 132–132 |
| Assistant core check parts failing (noQueue, swarm, modelRegistry on both sides) | 3.00 parts | 3.00 parts | +0.0% | within noise | 1 / 1 | 3.00–3.00 → 3.00–3.00 |

How each number was measured:

- Assistant core check parts passing: `for each of the 135 suites: SEREIN_ONLY=<suite> .build/debug/Serein --verify-assistant-core`
- Assistant core check parts failing (noQueue, swarm, modelRegistry on both sides): `same run; failures counted`
