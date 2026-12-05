# legacy/ — retired trees

Nothing in the active pipeline reads these directories. They are kept for
history, for the comments that cite them, and because each one still
documents a decision the current code depends on.

| directory        | what it was | why retired |
|------------------|-------------|-------------|
| `pride1/`        | the previous monolithic compiler (lex→parse→typecheck→SSI→LLVM 22) | superseded by `pfront/` + AIR |
| `pear2/`         | second backend: direct AIR → x64/ELF + opt driver (`pear2c`) | superseded; its tests are `tests/legacy/pear2/` |
| `lair/`          | AIR → LAIR → .ll/.bc vertical slice (`lairc`) | superseded; its gate is `tests/legacy/lair/` |
| `A2A/`           | agent-coordination notes, audits, reports | historical; XFAIL.tsv comments cite its findings |
| `experiments/`   | theory demo corpus (`make test-experiments`) | demo material, not a gate |
| `bench/`         | old benchmarking inputs | unused |

The planned successor to the retired backends: AIR → PIR → our LLVM fork —
see `docs/design/PIR_ROADMAP.md`.
