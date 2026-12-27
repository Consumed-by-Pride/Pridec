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
| Work on the optimizer | [`dev/OPTIMIZER_BACKLOG.md`](dev/OPTIMIZER_BACKLOG.md) — C0–C17 evidence backlog from the HTP lab |
| Understand the analyses | [`pfront/THEORY.md`](pfront/THEORY.md) |
| Read the AIR contracts | [`../AIR/specs/air.md`](../AIR/specs/air.md) — the implemented format — with [`../AIR/specs/lowering.md`](../AIR/specs/lowering.md), [`../AIR/specs/optimization.md`](../AIR/specs/optimization.md) and [`../AIR/specs/text.md`](../AIR/specs/text.md) beside it |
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
│   ├── HOSE_AND_EFFECTS.md algebraic effects and handlers
│   ├── MEMORY_MODEL_V0.md   P1 substrate design + measured B2n2 floor
│   └── RUNTIME_PLAN.md      what runtime/ is, its measured gaps, the phased plan
├── runtime/            what a native backend links (src):
│   ├── pride_rt.{h,c}      P1 data stacks + B2 page policy
│   └── pride_fiber.{h,c}   the four __pride_fiber_* symbols the AIR lowering calls
├── specs/               the .air boundary contract
│   ├── AIR.md           AIR 2.0
│   ├── AIR3.md          AIR 3.0, and the low profile pfrontc emits
│   └── RUNTIME_ABI.md   what a native backend must link: fiber quartet, libc, owed
├── dev/                 working notes for lowering and the conformance gate
└── reference/           stable, user-facing
    ├── v.md             the language specification
    └── STDLIB.md
```

---

## One front end, one boundary

`pfront/` is the compiler. It parses and resolves Pride's untyped PNode AST,
runs its advisory analyses, and lowers to AIR 4.0: since rung 14b `pfrontc
FILE.pie` writes `FILE.air` in AIR 4 format by default, and nothing else is
linked in. The AIR 3.0/3.1 low-profile writers, `airtool`, and their gates
retired to `legacy/` (see `legacy/README.md`); the owner's direction is that
Runtime ABI, the recorded semantic deltas, and optimizations are the
remaining work, all against AIR 4.

`./pieparser FILE.pie` is the test wrapper over the same front end (it still
passes the accepted no-op `--emit-air4` alias). The independent AIR 4
grammar, specification, and verifier sources are checked in under `AIR/`;
build the checker manually with `make -C AIR build/air4`, or let
`make test-pfront-air4` build it automatically — `make test-pfront-air4-coverage`
lowers and checks every clean source in the Pfront + conformance corpus.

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
toolchain archive is kept in the workspace (`google_drive/`, gitignored):

```sh
mkdir -p ~/.cache/c3tool /tmp/c3x
tar -xzf google_drive/c3-binaries.tar.gz -C /tmp/c3x
cp /tmp/c3x/c3/c3c ~/.cache/c3tool/c3c087 && chmod +x ~/.cache/c3tool/c3c087
cp -r /tmp/c3x/c3/lib ~/c3lib087

export C3C=$HOME/.cache/c3tool/c3c087 C3C_LIB=$HOME/c3lib087
make pfrontc
```

`make c3c` does the same two steps for you when the tarball is present.

Workspace snapshots drop the exec bit — `chmod +x pfrontc` after a restore.
