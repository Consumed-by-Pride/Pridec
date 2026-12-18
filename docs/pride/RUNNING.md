# Running a Pride program

The documents in this directory describe code; this one describes how to run
the compiler over it — and, since the round-15 boundary, what "run" means.

```
prog.pie --pfrontc--> prog.low.air --airtool verify-low / verify / lint--> checked
```

**The campaign boundary is the `.air` emission (2026-11-27).** `pfrontc`
produces checked AIR and stops; the translators that turned `.air` into LLVM
IR, C or C3 — and every executor below them — were deleted and are being
rebuilt. Until the rebuilt backend lands, a program is "proven" when its
`.low.air` passes `verify-low`, `verify` and `lint`. The consumer-correctness
statement of the profile is docs/specs/AIR3.md; a rebuilt consumer is correct
when it agrees with those rules on `tests/air3/`, `tests/exec/` and the corpus.

---

## 1. Toolchain (once per machine)

```sh
# c3c 0.8.6 + C3 stdlib (the archive is google_drive/c3-linux-static.tar.gz;
# the recipe is in docs/README.md, 'Environment')
export C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
make            # ./pfrontc   (no LLVM is needed or linked)
make airtool    # tmp/airtool
```

`pfrontc` links no LLVM and no consumer. The only external tool the test
battery needs is a C3 compiler; gcc is used by the docs' static checker only.

---

## 2. One program, end to end

```sh
# 1. parse, resolve, type check, lower  (the artifact is FILE.low.air)
./pfrontc prog.pie --emit-air-low --quiet

# 2. the AIR 3.0 low profile is well formed
tmp/airtool verify-low prog.low.air     # the profile's rules, exit 0 iff clean
tmp/airtool verify    prog.low.air      # the AIR-level V5 rules
tmp/airtool lint     prog.low.air       # the low-profile lint (H/M/T rules)
```

Step 1 is the whole pipeline today: if `pfrontc` prints `errors=0` and writes
`prog.low.air`, the program is inside the language. Step 2 answers "is the
emission a legal module" — a VERIFY there is a lowering bug, not a program bug
(report it with the `.low.air` attached).

When step 1 fails, it prints the source construct the lowering has not reached
yet. That diagnostic is the definition of "outside the executable subset" — the
same check `docs/pride/EXECUTABLE_SUBSET.md` was written against.

`prog.low.air` lands next to the source. Set `PFRONT_LOW_OUT=path.air` to put it
elsewhere, which is what `tests/air3/low_corpus.sh` does. Exit codes: 0 = clean
emission, 2 = an honest refusal (always with a diagnostic), ≥ 3 = a crash (never
acceptable).

---

### 2b. Before that: the static checks

```sh
python3 scripts/pride-lint.py prog.pie            # checks + pfrontc, if ./pfrontc exists
python3 scripts/pride-lint.py --no-compile prog.pie
python3 scripts/pride-lint.py --docs docs/pride   # every code block in the docs
make lint-pride                                    # both of the above, no compiler needed
```

It catches the mistakes that cost the most turns — a tab in indentation (the lexer
rejects it outright), `func` instead of `fn`, `print`/`println`/`format`, `::`,
a `syscall` string whose byte count disagrees with the literal next to it, a
keyword used as a variable, a missing `main`, no `-- EXIT:` header. Over the 35
must-pass programs in `tests/air3/prog/` it reports zero errors; that is the
false-positive budget it was written to. `--docs` applies the same rules to every
`pride` block in this directory, so an edited example is checked by the same pass
that checks a program.

---

## 3. The gates

```sh
make test-air3        # low_corpus (emit -> verify-low -> verify -> lint) over the
                      # corpora; floors in tests/air3/GATE_FLOORS; no VERIFY, no CRASH
make test-lowering    # tests/lowering: exit code + verifier counts per case
make test             # everything, including conformance (171/91 floor), fmt,
                      # the harnesses and the boundary checker itself
bash scripts/sweep-air.sh   # the whole-repo census: every .pie emitted + verified;
                            # 8 known rifts recorded, unrecognised VERIFY must be 0
```

`make test-air3` is the one that decides whether a program written to these
documents is real: `tests/air3/gate.sh` fails on any `VERIFY` or `CRASH` result,
on any `prog/` program that does not pass, and on a drop below the recorded
floors in `tests/air3/GATE_FLOORS`. It also runs `tests/air3/fiber_abi.sh`,
which re-emits the eight `tests/air3/prog_native/ef*.pie` effect fixtures and
requires the exact set of `extern declare __pride_fiber_*` lines the lowering
must emit (the four spawn/resume/yield/release symbols for the seven fiber
fixtures, none for the tail-only `ef02_return_arm`) — that is the emitter side of
the contract in `docs/specs/RUNTIME_ABI.md` §1a.

---

## 4. What the boundary suspended

The execution consumers this document used to describe (the LLVM translator
`airtool emit-ll` + `scripts/ll-exe.py`, the C target `air_c`, the C3 target
`air_c3`, the `pear2c` backend, `runtime/`) are deleted; their sections are
kept as history in the round ledger (docs/design/FRONTEND_150K.md, round 15).
The `-- EXPECT:` / `-- EXIT:` headers across `tests/exec/`, `tests/air3/prog*`
and `tests/grown/` stay in place: they are the rebuilt backend's acceptance
tests, written down before it exists.

* **first thing to run against a rebuilt backend:** the corpora in §3, then
  `tests/exec/` with its headers, then `docs/specs/AIR3.md`'s pinned semantics.

---

## 5. When it breaks

| symptom | cause | fix |
|---|---|---|
| `pfrontc` prints `errors=N` and writes no `.low.air` | the program uses a construct outside the lowered subset | read the diagnostic; `EXECUTABLE_SUBSET.md` §2 lists the known ones |
| `pfrontc` exits 2 with no `.low.air` | an honest refusal (normal) | the diagnostic names the construct; rc ≥ 3 is a crash — report it |
| `airtool verify-low` rejects the file | a lowering bug, not a program bug | report it with the `.low.air` attached |
| conformance IMPROVED / REGRESSION nag | the measured counts moved | update `tests/baselines.tsv` and `conformance/KNOWN_FAILURES.tsv` — never lower a floor, record the reason |
| the sweep reports an unrecognised VERIFY row | a new producer/consumer rift | fix the producer or record the rift in `scripts/sweep-air.sh`'s KNOWN list with the case name |
