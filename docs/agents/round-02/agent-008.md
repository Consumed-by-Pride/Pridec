# Agent 008 — named-alias types and negated types in value position

Round 02 · bug · **two refusals, one root cause family**

---

## Context

`pridec` lowers Pride to `.air`. Three of the four remaining emitter refusals are
`ty-name` / type-materialisation failures in `Low.ty` (`pfront/pear_ir/air_low.c3`).

```sh
$ ./pfrontc examples/union_intersection_showcase.pie -I stdlib -I . --emit-air-low --plain
air-low: error: 25:18: in `user_id_val`: not lowered yet (UserId): ty-name

$ ./pfrontc examples/generics_demo.pie -I stdlib -I . --emit-air-low --plain
air-low: error: 25:16: in `as_notbool`: not lowered yet (type): ty-negation
```

Both come from the same place: `Low.ty` reaches its final
`lw.unsup(t, nm != null ? nm : "type")` because nothing above it matched.

- **`UserId`** — a named alias used where the lowerer expects an expanded type.
  `Low.ty` already has an arm for `N_DECL_TYPE` with a `type_ann`; find out why it
  does not fire for this declaration. Look at
  `examples/union_intersection_showcase.pie:25` and how `UserId` is declared.
- **`ty-negation`** — `!T` in a position that must be materialised.
  `examples/generics_demo.pie:25`. Negated types are used for the "not this type"
  constraints; the question is whether a *value's* type can legitimately be a
  negation, or whether the lowerer is asking for a representation of a
  compile-time-only construct. **If the latter, the fix is not in `Low.ty`** — it
  is that some earlier pass should have erased the negation. Determine which.

## Your goal

Both programs emit a valid `.air`, **or** a precise finding explaining why one of
them cannot be lowered and what information is missing. Half of this unit is
acceptable if the finding is real; do not fake the other half.

### Paths you own

- `pfront/pear_ir/air_low.c3` — the type-materialisation family only:
  `Low.ty`, `Low.type_in_root`, `Low.nominal`, `Low.struct_ty`. **Not**
  `Low.expr`, not `Low.coerce_arg`, not `Low.alloc*` (other lanes).
- `tests/lowering/alias_value.pie`, `tests/lowering/negation_value.pie` — one
  minimal fixture each (only for the part you fix)

### Acceptance

```sh
./pfrontc tests/lowering/alias_value.pie  -I stdlib -I . --emit-air-low --plain
./pfrontc tests/lowering/negation_value.pie -I stdlib -I . --emit-air-low --plain
./pfrontc examples/union_intersection_showcase.pie -I stdlib -I . --emit-air-low --plain
./pfrontc examples/generics_demo.pie -I stdlib -I . --emit-air-low --plain
# each that you fixed: emits, and verify-low is clean
make test-pfront && bash tests/pfront/audit.sh
```

### Definition of done

- [ ] each fixed program emits and `verify-low` reports 0 errors
- [ ] each *unfixed* one has a finding in the PR: which pass should have erased
      the construct, and why it did not
- [ ] minimal fixtures for what you fixed
- [ ] `make test-pfront` >= 191/0, audit no file got worse
- [ ] no `*.tsv` edits
- [ ] no new `unsup()` call added anywhere

### Traps

- **`lw.unsup(t, ...)` in `Low.ty` is not a place to add a fallback.** If you make
  the last line return a default type instead of refusing, every unresolved type
  in the compiler silently becomes that default. This is the single most
  dangerous change available in this file.
- The alias arm already exists. If it does not fire, the bug is in *why*
  (`resolved` null? `type_ann` identical to `t`? an `N_EXPR_IDENT` where an
  `N_TY_NAME` was expected?), not in the arm's absence. Fix the cause.
- If a negation reaches value position, check whether `theory_*` erases it and
  whether that pass ran. `--no-theory` will tell you: if the program lowers with
  theory on but refuses with it off, the erasure is a theory pass and your fix
  belongs there, not in the lowerer.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope.

Extra thoughts go in the PR description under:

```
## agent 008's words:
```

Include there: anything this card got wrong, and the next step you would take.

---

## Getting the compiler (do not spend effort here)

`bash tests/grown/setup_toolchain.sh` — one command, no network. Then `make pfrontc`
and `make airtool` need **no arguments** (the binary is `./tmp/airtool`).
If a build tries to fetch from GitHub, the toolchain is missing.
