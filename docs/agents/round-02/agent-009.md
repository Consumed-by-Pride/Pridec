# Agent 009 — a large real program: an interpreter for a small language

Round 02 · large project · **target: 800–1500 lines of Pride**

---

## Context

`pridec` compiles Pride to `.air`. Nothing reads `.air` yet. Everything in the
language that the emitter supports is therefore **untested by real code** — the
corpus is 196 small programs averaging ~40 lines.

Your job is to write a genuinely large, genuinely complex program in Pride and, in
doing so, find out where the language breaks under real use. **The program is the
test.** Every construct you reach that does not work is a finding worth more than
the code itself.

### Read these two files before writing any code

Both are in this round's folder, alongside this card:

- **`skeleton.pie`** — a 108-line program exercising every construct known to emit
  today. **Start from it.** It encodes four laws that took me an hour to discover;
  you will rediscover them the slow way if you skip it.
- **`feasibility-example.pie`** — a 379-line, 65-function program that emits clean,
  built only from the skeleton's constructs. **This is proof the target is
  reachable**, and a style reference: no cleverness, just stacking verified pieces.

### The four laws (breaking one means no `.air` at all)

1. **Multi-parameter functions need a tuple type AND a tuple pattern.**
   ```c3
   fn f : (i64, i64) -> i64
     | (a, b) -> a + b          -- correct
   ```
   A bare comma list (`fn f : i64, i64 ->` or `| a, b ->`) does **not** parse, and
   the error appears on the `|` line as `expected an expression`, which makes it
   look like your body is broken. Agent 006 is fixing the diagnostic this round.
2. **Enum payloads are i64-valued** — a scalar, a pointer, or the enum itself. A
   struct payload is illegal (`E3353`). Box it behind `*T`.
3. **Higher-order code passes a function by name**: `apply(f, x)`. A `|x| expr`
   closure literal inside a `let` does not parse.
4. **`.len` needs a named alias**: `type Str = str`, then `s.len` on a `Str`. It is
   refused on a raw `str` local.

### What is NOT available (do not design around it)

- Strings cannot be concatenated (`"a" ++ "b"` is refused) and cannot be indexed.
  Work with `Str` length and byte pointers, or use integer-keyed tables.
- `.len` is the only string operation verified. Check before relying on any other.

## Your goal

A **tree-walking interpreter** for a small expression language, written in Pride,
with its own syntax tree as a `struct` with an `enum` node tag (payloads boxed
behind `*T` per law 2), a lexer over a byte buffer, a parser, an evaluator, an
environment/scope table, and an error path. Roughly 800–1500 lines.

Push hard on: nested data structures, deep `match`, recursion (including mutual
recursion), loops with early exit, pointer-mediated mutation, function values
passed by name, and generic containers.

### Where it goes

- `tests/exec/90_interpreter.pie` — the program (the `90_` prefix keeps it sorted
  after round 01's numbering)
- `tests/exec/90_interpreter.notes.md` — your findings, see below

### Acceptance

```sh
# 1. it parses and type-checks with ZERO errors
./pfrontc tests/exec/90_interpreter.pie -I stdlib -I . --plain --quiet
#   must end:  ...pie: errors=0 warnings=<any>

# 2. it emits a valid .air
./pfrontc tests/exec/90_interpreter.pie -I stdlib -I . --emit-air-low --plain
./tmp/airtool verify-low tests/exec/90_interpreter.low.air
#   must print: verify-low: 0 error(s)

# 3. its size is real
wc -l tests/exec/90_interpreter.pie        # >= 800

# 4. it changes nothing else
make test-pfront && bash tests/pfront/audit.sh

# 5. it is added to the corpus gate
bash tests/pfront/audit.sh 2>&1 | grep -E "90_interpreter"
#   must appear with examined>0 and lowered=1
```

### Definition of done

- [ ] `errors=0` on the front end and `verify-low: 0 error(s)`
- [ ] `wc -l` >= 800, and the program does something real (not 800 lines of
      filler; a reviewer will read the structure)
- [ ] every function is reachable from `main` — dead weight is not "large"
- [ ] `90_interpreter.notes.md` lists, one line each: construct attempted → worked
      or refused → **exact error message** for each refusal. This is the most
      valuable part of the unit.
- [ ] you did **not** weaken or edit any existing test or `*.tsv`
- [ ] `make test-pfront` >= 191/0

### The rule that makes this unit valuable

**When a construct does not work, do not silently avoid it.** Note it, use the
workaround, and put it in the notes file with the exact error. A card that returns
"800 lines that avoid every rough edge" teaches the project nothing. A card that
returns "800 lines plus 14 named failures" is a map.

If you cannot reach 800 lines without hitting a blocker you judge unfixable, **stop
at the highest honest number**, write the blocker in the notes with a minimal
reproduction, and open the PR. 600 lines plus a real blocker is a success.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope.

Extra thoughts go in the PR description under:

```
## agent 009's words:
```

Include there: whatever this card got wrong, and the next step you would take.

---

## Getting the compiler (do not spend effort here)

`bash tests/grown/setup_toolchain.sh` — one command, no network. Then `make pfrontc`
and `make airtool` need **no arguments** (the binary is `./tmp/airtool`).
If a build tries to fetch from GitHub, the toolchain is missing.
