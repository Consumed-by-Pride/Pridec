# legacy/ — retired trees

The backend layer (`pear1c`, `pear2c`, `lairc` and their test fixtures) was
**deleted** at the owner's request — the backend is being reworked from
scratch against the `.air` boundary that `pfrontc` ends at. Everything
removed is recoverable from git history (see the deletion commit and the
commits before it).

What still lives here is history, not pipeline:

| directory   | what it is |
|-------------|------------|
| `pride1/`   | the previous monolithic compiler (lex→parse→typecheck→SSI→LLVM 22), superseded by `pfront/` + AIR |
| `A2A/`      | agent-coordination notes, audits, reports |
| `bench/`    | performance fixtures (C vs Pride kernels); the runner scripts expected a backend |
| `examples/` | retired example programs kept for reference |
| `experiments/` | theory contract probes (the `test-experiments` make target runs these) |

The boundary the reworked backend must implement: pfrontc emits one `.air`
file per entry (`FILE.pie → FILE.air`, exit 0/1/2/3), the text format is
documented in `docs/specs/AIR.md`, and `airtool verify` / `airtool verify-low`
are the validity authorities a producer is checked against.
