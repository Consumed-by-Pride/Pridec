# Agent 010 — a large real program: an effects-driven event system

Round 02 · large project · **target: 800–1500 lines of Pride**

---

## Context

`pridec` compiles Pride to `.air`. Nothing reads `.air` yet, so the parts of the
language the emitter supports are tested only by 196 small programs averaging
~40 lines.

Agent 009 is writing an interpreter — data structures, `match`, recursion, loops.
**Your unit covers the axis 009 does not: the effect system, handlers, generics,
and modules.** If a language feature is only ever exercised by a 20-line showcase,
it is not tested; it is demonstrated.

### Read these two files before writing any code

Both are in this round's folder, alongside this card:

- **`skeleton.pie`** — a 108-line program exercising every construct known to emit
  today. **Start from it.** It encodes four laws that cost me an hour to find.
- **`feasibility-example.pie`** — a 379-line, 65-function program that emits clean,
  built only from the skeleton's constructs. Proof that the target is reachable.

### The four laws (breaking one means no `.air` at all)

1. **Multi-parameter functions need a tuple type AND a tuple pattern:**
   `fn f : (i64, i64) -> i64` with `| (a, b) ->`. A bare comma list does not parse,
   and the error appears on the `|` line, which misdirects you. Agent 006 is fixing
   the diagnostic this round.
2. **Enum payloads are i64-valued** — scalar, pointer, or the enum itself. A struct
   payload is illegal (`E3353`). **This matters most for you**: an effect/event
   payload carrying a struct must be boxed behind `*T`.
3. **Higher-order: pass a function by name** (`apply(f, x)`). A `|x| expr` literal
   in a `let` does not parse.
4. **`.len` needs `type Str = str`**; it is refused on a raw `str` local.

### What is NOT available

- String concatenation (`++`) is refused; strings cannot be indexed. Use `Str`
  length and integer keys, or a table of `enum`-tagged cells.
- No `.len`-equivalent beyond the alias form.

## Your goal

An **event system built on algebraic effects**: effects declared with `effect`,
handlers that interpret them, a scheduler that dispatches tagged events, a state
store keyed by integer ids, a generic container, and a module boundary — roughly
800–1500 lines.

Push hardest on the things strangers assume work and nobody has tested at scale:
- an effect handler that itself performs another effect (nesting)
- a handler installed around a loop that calls a function three modules deep
- generic structs instantiated at more than one type in one program
- an `enum` event type with several payload shapes, dispatched by `match`
- state threaded through handlers rather than globals

### Where it goes

- `tests/exec/91_effects_engine.pie`
- `tests/exec/91_effects_engine.notes.md` — your findings

### Acceptance

```sh
./pfrontc tests/exec/91_effects_engine.pie -I stdlib -I . --plain --quiet
#   must end:  ...pie: errors=0 warnings=<any>

./pfrontc tests/exec/91_effects_engine.pie -I stdlib -I . --emit-air-low --plain
./tmp/airtool verify-low tests/exec/91_effects_engine.low.air
#   must print: verify-low: 0 error(s)

wc -l tests/exec/91_effects_engine.pie     # >= 800
make test-pfront && bash tests/pfront/audit.sh
```

### Definition of done

- [ ] `errors=0`, `verify-low: 0 error(s)`, `wc -l` >= 800
- [ ] every function reachable from `main`; the structure is readable
- [ ] `91_effects_engine.notes.md` lists each construct attempted → worked or
      refused → the exact error, **one line each**
- [ ] at least 3 of the five "push hardest" items exercised; say which in the notes
- [ ] no existing test or `*.tsv` edited
- [ ] `make test-pfront` >= 191/0

### The rule that makes this unit valuable

**When something does not work, do not silently route around it.** Note it with the
exact error, take the workaround, and move on. The notes file is the deliverable
that outlives the code.

If you hit a blocker you judge unfixable, stop at the highest honest number, record
a minimal reproduction, and open the PR. **600 lines plus a real finding beats 900
lines that avoid the language.**

### A warning specific to this unit

The effect system is the least-exercised part of the emitter, and round 01's
`examples/hybrid_scoped_effects_showcase.pie` **still refuses to emit** (three
`p.p.u8 given, p.Continuation wanted` errors — agent 007 is on it this round).
So: expect the effect surface to be rough. If a handler form refuses, that is a
*finding*, and a valuable one. Do not assume you are using it wrong.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope.

Extra thoughts go in the PR description under:

```
## agent 010's words:
```

Include there: whatever this card got wrong, and the next step you would take.

---

## Getting the compiler (do not spend effort here)

`bash tests/grown/setup_toolchain.sh` — one command, no network. Then `make pfrontc`
and `make airtool` need **no arguments** (the binary is `./tmp/airtool`).
If a build tries to fetch from GitHub, the toolchain is missing.
