# Agent 002 — `p.T given, T wanted` at a call boundary

Round 01 · unit B1 · lane B (expression lowering) · **highest value unit this round**

---

## Context

`pridec` compiles a language called Pride. `pfront/pear_ir/air_low.c3` is the
**lowerer**: it walks the type-checked AST and emits a textual IR called `.air`.
Nothing reads `.air` yet — by the owner's decision the emitter is perfected first.

The lowerer currently refuses **6 of 229** corpus programs. **Your unit fixes the
same defect in two of them**, which makes it the highest-value piece of work
available.

### The bug, exactly

```sh
$ ./pfrontc tests/lowering/h01_prompt_stdlib.pie -I stdlib -I . --emit-air-low --plain
air-low: error: 9:29: in `main`: argument type differs from the parameter type: p.i64 given, i64 wanted

$ ./pfrontc examples/hybrid_scoped_effects_showcase.pie -I stdlib -I . --emit-air-low --plain
air-low: error: 34:36: in `demo_fiber_generator`: argument type differs from the parameter type: p.u8 given, i64 wanted
air-low: error: 47:35: in `demo_scoped_prompt_continuations`: argument type differs from the parameter type: p.u8 given, i64 wanted
air-low: 4 error(s) in 2 function(s); no .air written
```

`p.i64` is the **parameter-passing representation** of `i64`. In this language a
value crossing a prompt/effect boundary is carried in a `p.T` slot; by the time the
call instruction is emitted the value is in `T`. The front end types both sides
correctly (`errors=0 warnings=0` — the checker accepts these files). The **lowerer**
is comparing a representation against a type and refusing.

### Where to look

The error string is generated where call arguments are checked against parameter
types. `Low.callee_fn_a` (`air_low.c3:686`) builds the call's signature; the argument
marshalling and the type comparison happen around it and in the argument loop of
`Low.expr` (`air_low.c3:3357`). Find the exact comparison yourself — grepping the
error text is the intended route — and **write the rule down** in a comment above
the check.

The rule will be something of the form: *a parameter of type `T` accepts an argument
whose type is `p.T`, because `p.T` is `T` after the boundary is crossed* — but the
representation must be unwrapped correctly, not merely ignored. Read how `p.T` is
constructed elsewhere in the file before deciding. `Low.hybrid` / prompt handling and
`air_low.c3:4384 Low.while_` are **not** your area (another agent owns control flow).

## Your goal

`p.T` arguments are accepted where `T` is expected **and actually converted**, so the
minimal fixture lowers to valid AIR.

### Paths you own

- `pfront/pear_ir/air_low.c3` — the **argument/parameter type comparison only**
  (the site that produces `argument type differs from the parameter type`), plus the
  smallest possible conversion call. **Not** `Low.while_`, not the type-materialisation
  functions (`struct_inst`, `union_ty`, `enum_for`, `slice_ty`, `alloc_elem`,
  `type_in_root`, `nominal`, `ty`) — agents 001, 003 and 004 own those this round.
- `tests/lowering/coerce_pt.pie` — one minimal fixture you construct (the smallest
  program that reproduces `p.i64 given, i64 wanted`). Keep it tiny; it becomes the
  reference reproduction for this bug class.

### Acceptance

```sh
# 1. the minimal fixture
./pfrontc tests/lowering/coerce_pt.pie -I stdlib -I . --emit-air-low --plain
./tmp/airtool verify-low tests/lowering/coerce_pt.low.air

# 2. the real program
./pfrontc tests/lowering/h01_prompt_stdlib.pie -I stdlib -I . --emit-air-low --plain
./tmp/airtool verify-low tests/lowering/h01_prompt_stdlib.low.air

# 3. the second program, reporting the exact remaining count
./pfrontc examples/hybrid_scoped_effects_showcase.pie -I stdlib -I . --emit-air-low --plain

# 4. gates
make test-pfront
bash tests/pfront/audit.sh
```

### Definition of done

- [ ] `tests/lowering/h01_prompt_stdlib.pie` emits `.air` and `verify-low` is clean
- [ ] `tests/lowering/coerce_pt.pie` emits and verifies (it is the regression fixture)
- [ ] `examples/hybrid_scoped_effects_showcase.pie` drops from 4 errors to **2 or
      fewer** — report the exact number and the remaining messages. Do not chase the
      remainder; it is a different defect and out of scope.
- [ ] the rule you implemented is written as a one-sentence comment above the check
- [ ] `make test-pfront` ≥ 191/0 and `tests/pfront/audit.sh` says no file got worse
- [ ] no `*.tsv` edits

### The trap, stated plainly

The cheap fix is to **delete the type comparison**. That makes every fixture pass and
silently accepts genuinely mismatched calls — a fake fix that looks like a win. Do not
do it. The comparison stays; what changes is the *rule* for when `p.T` satisfies `T`.
Your PR body must state that rule in one sentence. If you cannot state it, you do not
yet understand the bug.

A second trap: if you "fix" it by making the argument's type be `T` without
converting the representation, `verify-low` may still pass while the emitted code
reads a wrapper as a value. Say explicitly in the PR whether the conversion is a
no-op at this profile level (and why) or a real unwrap.

### Environment (first)

See **Getting the compiler** at the end of this file. One command, no network,
no build arguments.

### Do not

- edit any `.tsv` under `tests/` or `conformance/`
- touch another agent's functions (listed above)
- weaken `make test-pfront` or any existing fixture
- add a test that passes on input it did not examine (**HOLLOW**)

### PR

Title: `unit/B1: p.T accepted where T is expected`. Body: transcripts (red → green →
gates), the one-sentence rule, files touched, and the remaining-error count for
`hybrid_scoped_effects_showcase.pie`.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope to prove diligence.

If you could solve other things, know more than the task asked, or have suggestions,
put them **in the PR description** under this exact heading:

```
## agent X's words:
```

with `X` your task file's number (this file is `agent-002.md`, so `## agent 002's words:`).
The reviewer attributes feedback by that number, so your ideas are kept and credited
without being merged as unrequested code.

Always include there: anything the task file got wrong (a moved line number, a fixture
that did not reproduce, a card claim that was false), and the next step you would take.

---

## Getting the compiler (do not spend effort here)

The toolchain tarball is committed in the repo at `google_drive/c3-binaries.tar.gz`
(c3c **0.8.7**). One command restores it, no network:

```sh
bash tests/grown/setup_toolchain.sh
```

After that, **no build arguments are needed**:

```sh
make pfrontc          # -> ./pfrontc
make airtool          # -> ./tmp/airtool   (NOTE: tmp/airtool, not ./airtool)
```

If a build ever tries to fetch from `github.com`, the toolchain is missing — run the
setup script again rather than waiting on a download. This sandbox **cannot** reach
GitHub release assets; that failure has cost agents half their time before.

