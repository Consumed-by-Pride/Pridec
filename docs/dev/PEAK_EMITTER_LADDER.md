# Peak emitter: the ladder

The owner's position, stated 2026-12-13 and respected here: **the front end that
emits `.air` gets perfected before anything consumes `.air`.** That is a real
architectural decision with a real cost (nothing runs yet) and a real payoff (a
consumer can only be debugged against an emitter that is already correct).

The problem with "perfect" is that it has no number. This file gives it seven,
one per rung. A rung is *done* when its check passes on the whole corpus, not on
the fixture written to demonstrate it. **Do not start rung N+1 to avoid finishing
rung N** — that is how this repository accumulated 46k lines of theory and no
executable.

Measured 2026-12-13 at `338d6e1`.

---

## The ladder

| # | rung | check | state |
|---:|---|---|---|
| 0 | **the audit tells the truth** | `tests/pfront/audit_instrument.sh` | **done** |
| 0.5 | **the facts are in the text** | 16 structural facts serialised into `.air`, round-tripped by `airtool` | **not started** (see `WHICH_FIRST.md`) |
| 1 | **every program emits** | 229 corpus programs, 0 refused at `--emit-air-low` | 223 OK + 6 NOLOWER |
| 2 | **every emission verifies** | `airtool verify-low` + `verify` + `lint`, 0 errors | 223/223 emitted verify |
| 3 | **no silent drops** | 0 UNLOWERED on a program that emitted | 263 notes / 196 files |
| 4 | **evaluation semantics** | every AIR construct downstream of `eval` has a *defined* meaning in `docs/specs/AIR.md` | not audited |
| 5 | **no arithmetic drift** | AIR-level constant folding reproduces the front end's own folded constants | not measured |
| 6 | **round trip** | `read(write(m)) == m` for the whole corpus | `airtool roundtrip` exists, not gated on corpus |

Rung 0.5 exists because of a measurement: the theory layer computes 29 `NF_*`
facts, the emitter reads 16 of them to choose shapes, and **zero of the 16 are
written into the `.air` text**. A consumer cannot see that a loop is `posttest`,
a call is tail, or a function is pure. Until those are in the text, "the emitter
is perfect" means "the emitter makes choices nobody downstream can read", which
is not the same thing. Details and the flag table: `WHICH_FIRST.md`.

Rung 3 is the one that looks like the finish line and is not. A node can be
consumed and still be consumed *wrongly*; rungs 4–6 are what catch that.

## Rung 0 — why it came first

An emitter cannot be measured by an instrument that scores its output as
unlowered. On `tests/exec/55_type_capacity.pie` the audit reported **171**
UNLOWERED notes for a file that emits **62** `data` declarations — because
`Low.struct_inst` and `Low.union_ty` emit the declaration but never call
`air_audit::mark`. `Low.enum_for` already did it, which is how the bug survived:
one of the three paths was correct, so spot checks passed.

Fixed: both functions now mark before their memo check (the same rule
`enum_for` follows). 171 → 110 on that file; the remaining 110 are genuine dead
declarations (`E0..E68` unused, only `E69` referenced). Corpus total 499 → 263.

The gate `tests/pfront/audit_instrument.sh` was verified by reverting the fix and
watching it fail (`false-unlowered[struct] false-unlowered[union]`), and it also
asserts the converse — a genuinely dead type must still be reported — so it
cannot pass by the audit being switched off.

`tests/pfront/audit.sh` now covers `tests/exec` and `tests/lowering` as well as
`tests/pfront`. It previously covered only the compiler's own fixtures, which is
why a 62-note instrument bug lived on an `exec` file unmeasured.

## Rung 1 — every program emits

Measured, not guessed. Six programs are refused at `--emit-air-low`, and **every
one is a real emitter gap**, not fixture rot. Each is a distinct missing rule:

| program | refusal | what is missing |
|---|---|---|
| `examples/effect_demo.pie` | `26:11 not lowered yet (alloc of this type): alloc` | `alloc` of a type the lowerer does not compute a size for |
| `examples/generics_demo.pie` | `25:16 not lowered yet (type): ty-negation` | a negated type (`!T`) in a position the lowerer must materialise |
| `examples/union_intersection_showcase.pie` | `25:18 not lowered yet (UserId): ty-name` | a named alias used where the lowerer expects the expanded type |
| `examples/hybrid_scoped_effects_showcase.pie` | `34:36 p.u8 given, i64 wanted` | pointer/immediate coercion at a call boundary |
| `tests/lowering/h01_prompt_stdlib.pie` | `9:29 p.i64 given, i64 wanted` | the same coercion bug, in its minimal form |
| `examples/sigils.pie` | `31:22 cannot determine the type of the quoted code` | staged code has no type until staged; the lowerer needs the staged type |

Two of the six are the **same** defect (`p.T given, T wanted`), which makes
`h01_prompt_stdlib.pie` the minimal reproduction for four of the six failures
if the coercion is fixed first. That ordering is the rung's work list:

1. `p.i64` ↔ `i64` coercion at call arguments → fixes 2 programs.
2. `alloc` of an arbitrary type → 1.
3. `ty-negation` materialisation → 1.
4. named-alias type in a value position → 1.
5. staged/quoted code typing → 1.

## Rung 4 — the most under-rated rung

This is where "the emitter is correct" is actually decided, and it cannot be
checked by `verify-low`: the verifier checks shape, not meaning. A construct can
be well-formed, verifiable, and still mean something other than what the source
said.

The measure: enumerate the AIR command/term kinds the low profile can emit,
and for each one require a sentence in `docs/specs/AIR.md` that fixes its
evaluation. Anything without a sentence is an emitter decision that was never
written down, and a consumer author would have to guess it. That list is the
real specification of the contract being "perfected".

## What "peak" is not

- Not "all of `tests/exec` lowers". That is rung 1.
- Not "the theory layer is bigger". Nothing on this ladder counts theory lines.
- Not a date. Every rung is a command, and the command either exits 0 or it does
  not.
