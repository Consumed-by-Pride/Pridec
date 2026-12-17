# Agent 006 — multi-parameter functions are silently mis-parsed

Round 02 · bug · **highest-value unit this round**

---

## Context

`pridec` compiles Pride to `.air`. The parser is `pfront/pfront_parse.c3`.

Three agents in round 01 all hit the same wall and none of them could name it,
because the error message points at the wrong place. I found it while writing a
known-good skeleton for the large-project units. **It is a parser defect, not a
user error**, and it silently costs every newcomer hours.

### The bug, exactly

```sh
$ printf 'fn f : i64, i64 -> i64\n  | a, b -> a + b\n\nfn main : () -> i64\n  | () -> f(1i64, 2i64)\n' > /tmp/bug.pie
$ ./pfrontc /tmp/bug.pie -I stdlib -I . --plain
  /tmp/bug.pie:1:11: error [E1050/parse] expected an expression
                       ^^^^^ column 11 is the COMMA in the type list
```

Note where the error lands: **column 11, on the signature**, but the message and
the visual context make it look like the `| a, b ->` body is broken. People then
"fix" the body for a long time.

The correct syntax (what the whole test corpus uses) is a tuple type **and** a
tuple pattern:

```c3
fn f : (i64, i64) -> i64
  | (a, b) -> a + b
```

Verified combinations:

| signature | clause | result |
|---|---|---|
| `: (i64, i64) -> i64` | `\| (a, b) ->` | **works** |
| `: (i64, i64) -> i64` | `\| a, b ->` | 2 parse errors |
| `: i64, i64 -> i64` | `\| (a, b) ->` | 1 parse error |
| `: i64, i64 -> i64` | `\| a, b ->` | 2 parse errors |

So a bare comma list is accepted by **neither** side, and mixing them is worse
than being consistently wrong.

### Two possible root causes — measure, do not guess

1. The type-position comma is genuinely not part of the grammar, and the error is
   merely *reported* badly. Then the fix is a diagnostic: "multi-parameter
   signatures need a tuple type `(A, B)`", and the programme is to make the
   message point at the real problem.
2. The grammar accepts it and the parser mis-recovers. Then it is a real parse bug.

**Start by determining which.** `--dump-ast` and the error column will tell you.
Your PR must state which one it was; the rest of the unit follows from that.

## Your goal

Either the form parses correctly, **or** it fails with a diagnostic that says what
to write instead. Both are acceptable outcomes. A silent, mis-located error is not.

### Paths you own

- `pfront/pfront_parse.c3` — the parameter/clause parsing paths only
- `pfront/pfront_lex.c3` and `pfront/pfront_core.c3` **only if** the fix genuinely
  requires it; say so explicitly in the PR if you touch them
- `tests/pfront/` — one new fixture for the diagnostic or the fix

### Acceptance

```sh
# 1. whichever outcome you chose, this must be honest:
./pfrontc tests/pfront/<your fixture>.pie -I stdlib -I . --plain
#    if you FIXED it:      errors=0
#    if you DIAGNOSED it:  the message names the tuple-type fix and points at the
#                          comma, not at the `|` line

# 2. nothing else changed
make test-pfront            # >= 191/0
bash tests/pfront/audit.sh  # no file got worse
```

### Definition of done

- [ ] the PR states **which** root cause it was, with the evidence (`--dump-ast`
      fragment or the error column)
- [ ] the four combinations in the table above behave consistently afterwards
- [ ] `make test-pfront` >= 191/0 (if your fix changes an `errors=` count in an
      existing fixture, that fixture's expectation must be justified in the PR,
      not silently edited)
- [ ] no `*.tsv` edits
- [ ] the PR body contains a before/after transcript

### Traps

- **Do not make the comma form "work" by a hack in one path.** If the type list
  and the clause list disagree, fixing only one produces the
  `1 parse error` cell of that table — the worst cell, because the error moves.
- **Do not relax the tuple-pattern form** to accommodate the comma form. The
  corpus is 100% tuple-pattern (`tests/exec/09_higher_order.pie`,
  `tests/exec/13_irdl_lowering.pie`); whatever you do must keep those emitting.
- If the honest answer is "the grammar is fine and only the message is wrong",
  say so and fix the message. A better diagnostic here is worth more than a
  grammar change, because it is what every future agent hits first.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope.

Extra thoughts go in the PR description under:

```
## agent 006's words:
```

Include there: anything this card got wrong, and the next step you would take.

---

## Getting the compiler (do not spend effort here)

`bash tests/grown/setup_toolchain.sh` — one command, no network. Then `make pfrontc`
and `make airtool` need **no arguments** (the binary is `./tmp/airtool`).
If a build tries to fetch from GitHub, the toolchain is missing: run the setup
script again. This sandbox cannot reach GitHub release assets.
