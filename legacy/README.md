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
| `bench/`    | performance fixtures (C vs Pride kernels); the runner scripts expected a backend |
| `examples/` | retired example programs kept for reference |
| `experiments/` | theory contract probes (the `test-experiments` make target runs these) |
| `tests/air/` | the AIR 3.1 text contract suite: good/bad/forged fixtures, the boundary checker, the source audits, and the lowering-table bounds proofs. (`test_depth_limit.py`, a live frontend guard, moved back out to `tests/pfront/`.) |
| `tests/air3/` | the AIR 3.0/3.1 low-profile suite: `.low.air` fixtures, corpus gates, fiber ABI checks |
| `tests/modules/` | the multi-file module pipeline driven through the low-profile emitter + airtool verify |
| `tests/lowering/` | the one-feature-per-file lowering table (audit + verify ledger, `KNOWN.tsv`) |
| `tests/pfront/` | `audit.sh` + `LOWERING_BASELINE.tsv`: the `--air-audit` lowering-coverage gate that used to run inside `make test-pfront` |
| `tools/air/` | the `airtool` + `airc` sources (check/fmt/verify/roundtrip, the LLVM emitter) |
| `specs/` | `AIR.md` (the 3.1 syntax freeze), `AIR3.md` (the low profile), `RUNTIME_ABI.md` (the 3.1 backend contract) |
| `scripts/` | `air-coverage.py`, `air-lint.py`: airtool-era corpus metrics |

The AIR 3.1 path retired here wholesale in rung 14: its gates left `make
test`, and the producer sources followed in rung 14b. The boundary it served —
pfrontc emits one `.air` file per entry (`FILE.pie → FILE.air`, exit 0/1/2/3),
text format in `specs/AIR.md`, validity authority `airtool verify` — is now
inherited by AIR 4: `pfrontc` writes the AIR 4 text to `FILE.air` by default
and `AIR/build/air4 check` is the authority.
