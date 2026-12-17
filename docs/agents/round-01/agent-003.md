# Agent 003 — make the `.air` say `do..while`

Round 01 · unit C1 · lane C (the contract) · **may run in parallel with 001, 002, 005**

---

## Context

`pridec` lowers a language called Pride to a textual IR, `.air`. Nothing consumes
`.air` yet, by the owner's decision: the emitter is perfected first.

This unit is about a gap in the **contract**, not in the lowering.

### What I measured

The front end computes a large set of facts about each node (`NF_*` flags in
`pfront/pfront_core.c3`). The lowerer reads **16** of them to choose the *shape* of
the emitted code. Of those 16, **zero are written into the `.air` text.** They are
consumed inside the lowerer and then evaporate.

Concretely for control flow: a `do body while cond` loop is lowered to a
`body → head` block structure, and the only trace of "this was a post-test loop" in
the output is the **name of a label**:

```sh
$ ./pfrontc /tmp/dw.pie --emit-air-low --plain      # /tmp/dw.pie is a 3-line do..while
air-low: 1 function(s) lowered -> /tmp/dw.low.air

$ grep -nE 'dw\.' /tmp/dw.low.air
16:      label `dw.body5`().
21:              jump `dw.head6`()
24:        label `dw.head6`().
28:                jump `dw.body5`()
30:                jump `dw.exit7`();
```

`dw.body` / `dw.head` are an internal naming convention. A consumer reading this
`.air` cannot know it is a post-test loop without pattern-matching label strings.
There is no `posttest` anywhere in the format — verified across every `.air` in the
repo.

Meanwhile the fact already exists and is already used:
`air_low.c3:4387`, inside `Low.while_`:

```c3
bool post = (n.flags & pfront_core::NF_POSTTEST) != 0;
```

## Your goal

A post-test loop is stated **in the AIR text**, and it survives a round trip.

This is a complete vertical slice. Do not do half of it: emit-only is worthless
because `air_read` would drop the marker and `airtool roundtrip` would catch you.

### The four places that must agree

1. `air_low.c3` — the site above must record the fact on the emitted construct.
2. `air_write.c3` — must serialise it.
3. `air_read.c3` — must parse it back into the same in-memory representation.
4. `air_verify.c3` — must accept the well-formed form and reject a malformed one.

### Before you invent syntax — check for an existing form

`air_write.c3:725` already has:

```c3
fn void AirW.attrs(AirW* w, AirDecl* d)      // serialises: attr <name> [string|int]
```

and `air_read.c3` may already parse `attr`. **Check first.** If an existing
attribute form can carry the fact, reuse it: that probably means `air_read` needs no
change at all, and the diff stays small. Report which route you took and why.

### Paths you own

- `pfront/pear_ir/air_write.c3`, `pfront/pear_ir/air_read.c3`,
  `pfront/pear_ir/air_verify.c3`
- `pfront/pear_ir/air_low.c3` — **only** the `NF_POSTTEST` site in `Low.while_`
  (~line 4387) and whatever minimal plumbing it needs. Do **not** touch
  `Low.expr`, `Low.callee_fn_a`, `Low.alloc*`, or the type-materialisation
  functions — four other agents own those this round.
- `tests/lowering/posttest_marker.pie` — new fixture containing a real `do..while`
- `docs/specs/AIR.md` — **one sentence** defining what the marker means at
  evaluation time. This is required: a marker whose meaning is not written down is
  not part of the contract.

### Before any corpus-wide command: generate the corpus

**`.low.air` files are not in git** — `.gitignore` line 25 excludes `*.low.air`.
On a fresh clone the globs below match **nothing**, and a loop over nothing "passes"
without checking anything. That is precisely the HOLLOW failure mode. Generate first:

```sh
for f in tests/exec/*.pie tests/lowering/*.pie examples/*.pie; do
  ./pfrontc "$f" -I stdlib -I . --emit-air-low --plain >/dev/null 2>&1
done
ls tests/exec/*.low.air tests/lowering/*.low.air examples/*.low.air | wc -l
# expect roughly 120+ files; if you see 0, the generation step failed -- stop
```

This takes about 10 seconds. Verified: 63 of 63 `tests/exec` programs produce a
`.low.air` in 3.4s total.

### Acceptance

```sh

# 1. the marker exists and says the right thing
./pfrontc tests/lowering/posttest_marker.pie -I stdlib -I . --emit-air-low --plain
grep -c '<your marker>' tests/lowering/posttest_marker.low.air       # >= 1

# 2. the whole corpus survives the round trip
for f in tests/exec/*.low.air tests/lowering/*.low.air examples/*.low.air tests/air3/prog/*.ai[r]; do
  ./tmp/airtool roundtrip "$f" || echo "ROUNDTRIP FAIL $f"
done 2>&1 | grep -E "FAIL|not identical" ; echo "no output above = all identical"

# 3. gates
./tmp/airtool verify-low tests/lowering/posttest_marker.low.air      # 0 errors
make test-pfront
bash tests/pfront/audit.sh
```

### Definition of done

- [ ] a `do..while` program's `.air` **states** that the loop is post-test
- [ ] `airtool roundtrip` is byte/structure-identical on the corpus (paste the
      hash lines — it prints `structure identical (<hash>)`)
- [ ] a **negative** fixture: a malformed use of the new syntax is rejected by
      `verify-low`. Give the exact message. (A checker that accepts everything is
      HOLLOW.)
- [ ] `docs/specs/AIR.md` has the one-sentence definition
- [ ] no pre-existing `.air` fixture under `tests/air3/prog/` edited by hand —
      if the new marker changes their content, say so; do not regenerate them
- [ ] no `*.tsv` edits

### Traps

- **Do not mark by label name.** If your implementation is "the label starts with
  `dw.`", you have encoded a naming convention as semantics and the next renaming
  silences it. Use the flag.
- **Do not emit the marker only on functions that contain a loop** and assume the
  rest are unaffected — check that `roundtrip` still passes on a file with *no*
  loops (most of the corpus).
- Label names in the emitted AIR come from a counter; if your change perturbs that
  counter, other `.low.air` files change. That is expected — report the count, and do
  not "fix" it by pinning counters.

### Environment (first)

See **Getting the compiler** at the end of this file. One command, no network,
no build arguments.

### PR

Title: `unit/C1: posttest marker in .air`. Body: transcripts, the route you chose
(existing attr form vs new syntax) and why, the hash lines proving round trip, the
negative-test message, and the files touched.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope to prove diligence.

If you could solve other things, know more than the task asked, or have suggestions,
put them **in the PR description** under this exact heading:

```
## agent X's words:
```

with `X` your task file's number (this file is `agent-003.md`, so `## agent 003's words:`).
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

