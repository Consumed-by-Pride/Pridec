# Agent 007 — `p.p.T`: the nested pointer wrapper

Round 02 · bug · **extends round-01 PR #44**

---

## Context

`pridec` lowers Pride to `.air`. `pfront/pear_ir/air_low.c3` is the lowerer.

Round 01's agent 002 fixed `p.T given, T wanted` at call boundaries: a parameter of
type `T` now accepts an argument of type `p.T` and unwraps it with a real
`alloca`/`store`/`load`. That merged (PR #44) and removed two of the six refusals.

**It handles one level of wrapping. The corpus contains two.**

### The remaining failure

```sh
$ ./pfrontc examples/hybrid_scoped_effects_showcase.pie -I stdlib -I . --emit-air-low --plain
air-low: error: 56:66: in `demo_scoped_prompt_continuations`: argument type differs from the parameter type: p.p.u8 given, p.Continuation wanted
air-low: 3 error(s) in 1 function(s); no .air written
```

Note the argument type: `p.p.u8` — a pointer **to** a pointer. And the parameter is
`p.Continuation`, a nominal type. So this is not simply "one more level": the
existing rule unwraps when `ty_eq(a.t.args[0], want)`. Here `a.t.args[0]` is
`p.u8`, not `Continuation`. Two things may be wrong at once:

- the wrapper depth (two `p.` levels), and/or
- the relationship between `p.u8` and a nominal `Continuation` (is a continuation
  value carried as an untyped `p.u8` slot by design?).

**Determine which before writing code.** Read how `Continuation` is declared and
how `demo_scoped_prompt_continuations` is written — `examples/hybrid_scoped_effects_showcase.pie`
line 47 onward. The answer decides whether this is a general "unwrap N levels"
rule or a specific "continuation slots are `p.u8`" rule. They are different fixes
and only one of them belongs in `Low.coerce_arg`.

### Where the round-01 rule lives

`Low.coerce_arg` (`air_low.c3`, look for the comment beginning `THE RULE:`). It was
written to a high standard: the comparison is intact, genuinely mismatched calls
still refuse, and the conversion is a real load. **Match that standard.** The PR
that used it as a template said:

> The comparison is NOT deleted: `i64 given, S wanted`, `p.S given, i64 wanted` and
> `bool given, i64 wanted` still refuse.

Your change must keep every one of those refusals. Verify each one and paste them.

## Your goal

`examples/hybrid_scoped_effects_showcase.pie` emits a valid `.air`, with no loss of
type-checking strictness.

### Paths you own

- `pfront/pear_ir/air_low.c3` — `Low.coerce_arg` only (and the one helper it needs)
- `tests/lowering/coerce_pp.pie` — a minimal fixture for `p.p.T`

### Acceptance

```sh
./pfrontc tests/lowering/coerce_pp.pie -I stdlib -I . --emit-air-low --plain
./tmp/airtool verify-low tests/lowering/coerce_pp.low.air

./pfrontc examples/hybrid_scoped_effects_showcase.pie -I stdlib -I . --emit-air-low --plain
./tmp/airtool verify-low examples/hybrid_scoped_effects_showcase.low.air

make test-pfront
bash tests/pfront/audit.sh
```

### Definition of done

- [ ] the showcase emits `.air` and `verify-low` is clean
- [ ] the minimal fixture emits and verifies
- [ ] these still refuse, pasted in the PR:
      `i64 given, S wanted`, `p.S given, i64 wanted`, `bool given, i64 wanted`,
      and **`p.p.S given, S wanted`** if you chose the "unwrap N levels" route
      (if you did not, say why that one is out of scope)
- [ ] the unwrap is a real `load`, visible in the emitted `.air` — paste the lines
- [ ] the rule you added is a one-sentence comment above the check
- [ ] `make test-pfront` >= 191/0, audit no file got worse
- [ ] no `*.tsv` edits

### Traps

- **Do not generalise to "strip all `p.` wrappers".** A pointer-to-pointer where a
  pointer is wanted is a real type error in most positions. If the rule is
  "N levels of `p.` acceptable where the value is expected", write down *why N is
  safe* and what N is.
- **Do not delete the `p.p.S given, S wanted` refusal** unless you can show it is
  legal. If a `p.p.S` can reach a `S` parameter by a chain of unwraps, it is
  legal; if it can only be produced under specific lowering, it is not.
- The showcase has **three** remaining errors after round 01 (4 -> 3). Fixing the
  one at `56:66` may reveal that the other two were downstream of it. Report the
  new count either way; do not chase them into another lane.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope.

Extra thoughts go in the PR description under:

```
## agent 007's words:
```

Include there: anything this card got wrong, and the next step you would take.

---

## Getting the compiler (do not spend effort here)

`bash tests/grown/setup_toolchain.sh` — one command, no network. Then `make pfrontc`
and `make airtool` need **no arguments** (the binary is `./tmp/airtool`).
If a build tries to fetch from GitHub, the toolchain is missing: run the setup
script again.
