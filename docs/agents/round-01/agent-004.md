# Agent 004 — make the `.air` say which regions are proven bounds-safe

Round 01 · unit C4 · lane C (the contract) · **may run in parallel with 001, 002, 003, 005**

---

## Context

`pridec` lowers a language called Pride to a textual IR, `.air`. Nothing consumes
`.air` yet, by the owner's decision: the emitter is perfected first.

The front end computes facts about each node (`NF_*` flags), the lowerer reads 16 of
them to choose the shape of the emitted code, and **none of the 16 appear in the
`.air` text**. Your unit is about the single most valuable one to leak outward.

### What I measured

`NF_BOUNDS_PROVEN` is set in two places (`pfront/pfront_core.c3`,
`pfront/theory_absint.c3` — the abstract-interpretation layer), and read twice by
the lowerer. It means: *the proof layer has shown this index is within bounds, so no
runtime check is required here.*

That decision is invisible downstream. Two `.air` files that differ only in whether a
bounds check was emitted are indistinguishable to a consumer, and — more importantly —
a consumer **cannot verify the claim**. A backend that wanted to re-use the proof
would have to re-derive it.

This is the test of the owner's rule. A fact that changes emitted code but is not in
the emitted text is a compiler-internal trick, not a contract.

## Your goal

The AIR text distinguishes **a region where bounds are proven from one where the
check is emitted**, and a round trip preserves the distinction.

### The four places that must agree

1. `air_low.c3` — record the fact on the emitted construct at the `NF_BOUNDS_PROVEN`
   read sites.
2. `air_write.c3` — serialise it.
3. `air_read.c3` — parse it back.
4. `air_verify.c3` — accept well-formed, reject malformed.

### Check for an existing form before inventing syntax

`air_write.c3:725` already serialises declaration attributes:
`attr <name> [string|int]`. If that form can carry this fact, reuse it — `air_read`
may already parse it and your diff may be much smaller. Report the route you chose.

### Paths you own

- `pfront/pear_ir/air_write.c3`, `air_read.c3`, `air_verify.c3`
- `pfront/pear_ir/air_low.c3` — **only** the two `NF_BOUNDS_PROVEN` read sites and
  the minimal plumbing they need. Not `Low.while_` (agent 003 owns the
  `NF_POSTTEST` site), not `Low.expr`, not `alloc*`, not type materialisation.
- `tests/lowering/bounds_proven.pie` — a fixture where the proof holds
- `tests/lowering/bounds_checked.pie` — a fixture where it does not
- `docs/specs/AIR.md` — one sentence defining the marker's meaning

**Note the conflict risk with agent 003**: you and 003 both edit `air_write.c3` /
`air_read.c3` / `air_verify.c3`. You are *meant* to run in parallel, so your diffs
will both touch those files. Keep your change **additive and local** — one writer
function, one reader branch, one verifier rule — and do not reformat or reorganise
anything in those files. If you find yourself restructuring, stop and say so.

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

./pfrontc tests/lowering/bounds_proven.pie  -I stdlib -I . --emit-air-low --plain
./pfrontc tests/lowering/bounds_checked.pie -I stdlib -I . --emit-air-low --plain
diff <(grep -c '<your marker>' tests/lowering/bounds_proven.low.air) \
     <(grep -c '<your marker>' tests/lowering/bounds_checked.low.air)
# the two counts must differ -- one file is proven, the other is not

for f in tests/exec/*.low.air tests/lowering/*.low.air examples/*.low.air; do
  ./tmp/airtool roundtrip "$f" | grep -v "structure identical" && echo "FAIL $f"
done; echo "no output above = all round-trip"

./tmp/airtool verify-low tests/lowering/bounds_proven.low.air   # 0 errors
make test-pfront
bash tests/pfront/audit.sh
```

### Definition of done

- [ ] the two fixtures produce **different** AIR that states the difference
- [ ] `roundtrip` identical across the corpus (paste hashes)
- [ ] a **negative** fixture: malformed use of the new syntax rejected by
      `verify-low`, with the exact message
- [ ] `docs/specs/AIR.md` one sentence
- [ ] no `*.tsv` edits; no hand-editing of `tests/air3/prog/*.air`

### Traps

- **The dangerous version of this unit**: emitting the marker on *every* access
  because "most are proven", or emitting nothing because "the consumer can check".
  Both are HOLLOW — one lies, the other changes no observable text. The two fixtures
  exist to catch exactly this.
- If `NF_BOUNDS_PROVEN` turns out to be set on a *declaration* rather than an
  access site, the granularity is wrong for a per-access marker. Report that; it is a
  finding about the fact, not a reason to fake the marker.
- Do not reformat `air_write.c3`. Agent 003 is editing the same file.

### Environment (first)

See **Getting the compiler** at the end of this file. One command, no network,
no build arguments.

### PR

Title: `unit/C4: bounds-proven marker in .air`. Body: transcripts, route chosen, the
two-fixture diff proving the marker discriminates, round-trip hashes, negative-test
message, files touched.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope to prove diligence.

If you could solve other things, know more than the task asked, or have suggestions,
put them **in the PR description** under this exact heading:

```
## agent X's words:
```

with `X` your task file's number (this file is `agent-004.md`, so `## agent 004's words:`).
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

