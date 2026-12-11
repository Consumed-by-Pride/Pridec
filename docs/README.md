# Pride — Documentation Index

Pride is a hobby systems language. Its compiler is written in **C3** and its
front end (`pfront/`) ends at a checked, typed `.air` module — nothing below
that boundary is built yet.

---

## Start here

| If you want to… | Read |
|---|---|
| Write a program that runs | [`pride/EXECUTABLE_SUBSET.md`](pride/EXECUTABLE_SUBSET.md), then [`pride/AI_BRIEF.md`](pride/AI_BRIEF.md) |
| Learn the language | [`reference/v.md`](reference/v.md) — the language spec; [`pride/SYNTAX.md`](pride/SYNTAX.md) — the syntax as implemented |
| Work on the front end | [`pfront/README.md`](pfront/README.md) |
| Understand the analyses | [`pfront/THEORY.md`](pfront/THEORY.md) |
| Read the `.air` contract | [`specs/AIR.md`](specs/AIR.md) and [`specs/AIR3.md`](specs/AIR3.md) |
| Track the frontend campaign | [`design/FRONTEND_150K.md`](design/FRONTEND_150K.md) |

---

## Layout

```
docs/
├── README.md            ← you are here
├── pride/               writing and running a Pride program today
│   ├── SYNTAX.md        the syntax as parsed
│   ├── EXECUTABLE_SUBSET.md  what is proven to run, with the test for each feature
│   ├── AI_BRIEF.md      self-contained brief for a model writing a large program
│   ├── COOKBOOK.md      recipes: printing, collections, hashing, strings
│   └── RUNNING.md       build the toolchain, execute, and debug the failures
├── pfront/              the front end
│   ├── README.md        architecture, module map, how to build
│   ├── THEORY.md        every analysis pass, what it proves, what it costs
│   └── REPORT.md        measured results and known gaps
├── design/              how a subsystem is built, and why
│   ├── FRONTEND_150K.md the campaign ledger: per-round decisions and floors
│   ├── MSP_DESIGN.md    multi-stage programming core
│   ├── MSP_STAGE5_6_DESIGN.md
│   ├── SASI_DESIGN.md   / SASI_OPT_DESIGN.md
│   ├── CMTT_AND_MODAL.md contextual modal type theory
│   └── HOSE_AND_EFFECTS.md algebraic effects and handlers
├── specs/               the .air boundary contract
│   ├── AIR.md           AIR 2.0
│   └── AIR3.md          AIR 3.0, and the low profile pfrontc emits
├── dev/                 working notes for lowering and the conformance gate
└── reference/           stable, user-facing
    ├── v.md             the language specification
    └── STDLIB.md
```

---

## One front end, one boundary

`pfront/` is the compiler. It parses, resolves, checks, runs its theory passes
and emits a typed **AIR 3.0 low profile** module. Everything below that line —
the C emitter, the C3 emitter, the LLVM text printer, the native backend — was
**deleted** in round 15 of the frontend campaign and is slated to be rebuilt
against the `.air` contract, not against the old code.

`pfrontc --emit-air-low` is the whole output surface. `airtool` is the reference
consumer: `verify-low`, `verify`, `lint`.

---

## Design commitment: Pride is untyped

**The compiler does not reject a program because types disagree.** It assumes
the developer knows what they are doing.

Analyses still run — intervals, nullness, liveness, effects — but a fact they
compute is an **optimization opportunity**, never grounds for refusal. An
index proven out of bounds marks the path unreachable so the optimizer can
delete it; it does not fail the build.

Type, arity, mutability and bounds advice is available under `--lint`, always
as warnings. See [`pfront/THEORY.md`](pfront/THEORY.md) for the full policy
and the chokepoint that enforces it.

There is **no borrow checker, no lifetime checker and no ownership analysis**,
and none is planned.

---

## Environment

`/tmp` does not persist between sessions, and neither does `$HOME`. The
toolchain archive is kept in the workspace:

```sh
mkdir -p ~/.cache/c3tool /tmp/c3x
tar -xzf google_drive/c3-linux-static.tar.gz -C /tmp/c3x
cp /tmp/c3x/c3/c3c ~/.cache/c3tool/c3c086 && chmod +x ~/.cache/c3tool/c3c086
cp -r /tmp/c3x/c3/lib ~/c3lib086

export C3C=$HOME/.cache/c3tool/c3c086 C3C_LIB=$HOME/c3lib086
make pfrontc airtool
```

Workspace snapshots drop the exec bit — `chmod +x pfrontc` after a restore.
