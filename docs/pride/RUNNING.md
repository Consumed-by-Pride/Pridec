# Running a Pride program

There are two different verbs in this tree, and they are not the same one:

- **compile** — `.pie` source to verified AIR 4. This works, and it is what the
  gates hold.
- **execute** — run that program as a process. There is **no native backend in
  this tree yet**; the only executor is `aireval`, an interpreter over lowered
  AIR that evaluates a function with one integer parameter.

So "run" today means "compute a value from the compiled program", not "start a
process". This page describes the real thing rather than the aspiration.

```
prog.pie --pfrontc--> prog.air --air4 lower--> prog.lair --aireval--> value
```

Every tool prints the same version (`VERSION` at the repository root):

```sh
./pfrontc  --version     # pfront (Pridec) 0.0.1-alpha.1
./pieparser --version
./AIR/build/air4 --version
./AIR/build/aireval --version
./pride-run --version
```

---

## 1. The one command

```sh
./pride-run examples/fib.pie fib 0 10
```

```
@fib(0) = 0
@fib(1) = 1
...
@fib(10) = 55
steps 1270 checksum 0xdcb8de665758cc94
```

`pride-run FILE.pie FN [LO HI]` puts the three stages together, keeps the
intermediate files in a temporary directory (unless you pass `--keep`), and
shows you the front end's diagnostics if it refuses. `FN` is a **one-integer
parameter** function; `LO..HI` defaults to `0..8`.

What it will not do: evaluate `main`, allocate, call a syscall, or run an
effect. Those lower and verify — `tests/pfront/air4` proves the lowering — but
the interpreter has no heap and no kernel.

## 2. The stages, one at a time

```sh
./pfrontc prog.pie -o prog.air            # parse, resolve, type, theory, AIR 4
./AIR/build/air4 check prog.air           # the AIR 4 checker accepts it
./AIR/build/air4 lower prog.air > prog.lair
./AIR/build/air4 optimize prog.air > prog.opt.lair   # middle end (on by default)
./AIR/build/aireval prog.lair @fn 0 8         # sweep one integer parameter
./AIR/build/aireval prog.lair @combine --at 3,4  # one call, arguments written out
./AIR/build/aireval prog.lair @main --at ""      # zero arguments
```

`aireval` takes exactly two shapes: a sweep of a ONE-parameter function over an
inclusive range, and `--at A,B,...` for a single call whose argument count must
match the function's arity (`--at ""` for a `() -> T` function). A sweep over a
function with any other arity is refused and points at `--at`.

Useful front-end flags (`./pfrontc --help` for all of them):

| flag | what it shows |
|---|---|
| `--dump-ast` | the resolved, post-theory AST |
| `--emit-cps` | each function's CPS term after eta/beta contraction |
| `--emit-dtree` | the decision DAG compiled for every `match` |
| `--emit-api` | the module contract: signatures only, `pub` = exported |
| `--print-src` | re-emit the tree as `.pie` source; `make test-roundtrip` compiles what it prints (800 files, 0 failures) |
| `--time-passes` | wall time per pass |

## 3. What "proven" means here

A program is proven when the pipeline holds at both ends:

| corpus | gate | number |
|---|---|---|
| valid Pfront + conformance sources | `make test-pfront-air4-coverage` | 506/506 lower and verify |
| emitted corpus (all four source trees) | `make test-opt-gate` | 666 optimized + verified, 0 ledgered gaps |
| semantic conformance | `make test-conform` | 262 cases, 0 fail |
| stdlib | `./pfrontc stdlib/*.pie` | 261/261 compile, 0 errors |

`tests/pfront/air4/run.sh` closes the loop on values: eight tables (the match
dispatch and its boundaries) are evaluated through `aireval`, so a lowering that
verifies but computes the wrong arm fails there.

## 4. Where the old backend went

The AIR 3.1 translators and executors (`pear1c`, `airtool verify-low`, the
`tests/exec` value tables) were deleted at the AIR 4 boundary — rung 14b in
`docs/dev/AIR4_NEEDS.md`. Anything in `docs/` that still shows `.low.air`,
`airtool` or `tests/air3/gate.sh` describes that retired pipeline and is kept
only as history.

Since 2026-01-02 the boundary has a backend slice again, on the owner's
instruction: `pfrontc --emit-bc IN.air -o OUT.bc` lowers the verified
in-memory model through the LLVM C API (LLVM 23.1.8 substrate) and publishes
LLVM bitcode directly — no textual LLVM IR, no llvmlite, no middle formats.
pfrontc is what links LLVM (static archives from `google_drive/llvm23`,
overridable via `LLVM23_STATIC_DIR`); the gate is real LLVM tools
(`opt -verify-each`, `llvm-dis`). The `.ll` emitter and its `--emit-ll` flag
are gone; `--emit-exe` remains removed (an end-to-end exe link is a later
slice). The `scripts/pie-exe.sh` placeholder named by the old `--emit-bc`
refusal message never existed and is not part of this slice.
