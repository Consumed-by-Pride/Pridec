# Agent 005 — every `unsup()` refusal is reachable or admitted dead

Round 01 · unit D6 · lane D (gates) · **may run in parallel with 001–004**

---

## Context

`pridec` lowers a language called Pride to a textual IR, `.air`.
`pfront/pear_ir/air_low.c3` is the lowerer. When it cannot handle a construct it
calls:

```c3
lw.unsup(node, "not lowered yet (some reason): <construct>");
```

That counts an error and the file emits **no `.air` at all**.

### What I measured

```sh
$ grep -oE 'lw\.unsup\([^,]+, "[^"]+"' pfront/pear_ir/air_low.c3 | grep -oE '"[^"]+"' | sort -u | wc -l
85
```

**85 distinct refusals.** Nobody knows how many are reachable from real source and
how many are defensive code that can never fire. That distinction decides whether the
emitter's "not lowered yet" messages are a roadmap or a fossil record — and right now
the repo cannot tell you, which means the 6 programs it refuses cannot be triaged
cheaply.

**This unit is a gate. You do not modify the compiler.** That is the point: it is
measurable work with no risk to the emitter, and it stays useful after everyone else's
PRs land.

## Your goal

A script that, from the **source of truth** (the `unsup` call sites), enumerates every
distinct refusal and prints a verdict for each: `REACHED <file:line>` (some real corpus
program triggers it) or `UNREACHED` (none do), plus a snapshot that fails when a *new*
refusal appears that nobody has triaged.

### Paths you own

- `tests/air/unsup_reach.sh` — one new script
- Uses, read-only: `tests/exec/*.pie`, `tests/lowering/*.pie`, `examples/*.pie`,
  `tests/air3/prog/*.pie`, `./pfrontc`
- Writes only to `tmp/` (see rule below)

### Acceptance

```sh
bash tests/air/unsup_reach.sh            # exit 0, prints one line per distinct refusal
bash tests/air/unsup_reach.sh --check    # exit 0 if the set of refusals matches the snapshot
```

### Definition of done

- [ ] the script derives the refusal set **from `air_low.c3` itself** (grep the
      `lw.unsup` call sites), so it cannot silently drift from the code
- [ ] `REACHED` verdicts are produced by **actually running programs** and reading
      the diagnostics — not by grepping fixtures for keywords
- [ ] each `REACHED` line names the fixture that reaches it
- [ ] the snapshot lives in `tmp/` and is created on first run; the script fails when
      a new refusal string appears that is not in the snapshot (**that is the whole
      value** — a gate that cannot fail is decoration)
- [ ] **prove the gate can fail**: add a temporary fake `lw.unsup(n, "deliberately
      bogus")` to `air_low.c3`, rebuild, show the script failing, then **revert** and
      confirm it passes. Paste both transcripts. A gate never seen red is not a gate.
- [ ] runs in under 3 minutes on the full corpus (time it; report the number)

### Rule about generated files

**Do not commit any `.tsv` or snapshot into the repo from this unit.** Five agents
regenerating generated files collide on merge; the reviewer regenerates baselines
centrally. Your snapshot goes in `tmp/`. If you think it *must* be committed to be
useful, explain why in the PR and do not commit it anyway — the reviewer decides.

### Traps

- **"Unreached" does not mean "dead".** It means "no fixture exercises it yet". A
  script that quietly declares 70 refusals dead turns a measurement into an opinion
  and would be rejected as HOLLOW. Report `UNREACHED` and let the review triage.
- Some `unsup` strings are built dynamically (`lw.unsup(t, nm != null ? nm : "type")`).
  Handle them honestly: report the static ones and **list the dynamic ones
  separately** as `DYNAMIC` rather than silently dropping them. Say how many there
  are.
- Corpus compiles are about **10 seconds for 230 files** when each `pfrontc`
  invocation is separate (measured: 63 `tests/exec` programs in 3.4s). Do not assume
  it is slow enough to need caching; measure first.
- **`.low.air` files are not in git** (`.gitignore` line 25 excludes `*.low.air`). If
  your script globs for them on a fresh clone it will find nothing and report a
  vacuous pass. Generate them yourself before measuring, and make the script **fail
  loudly if it found zero `.air` files** — a reachability scan over an empty corpus
  would report all 85 refusals UNREACHED, which is the worst possible output.

### Environment (first)

See **Getting the compiler** at the end of this file. One command, no network,
no build arguments.

### PR

Title: `unit/D6: unsup reachability gate`. Body: the script's own output (truncated is
fine — paste the counts plus 10 sample lines), the red/green transcripts from the
deliberate-failure test, the timing, and the count split
`REACHED / UNREACHED / DYNAMIC`.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand scope to prove diligence.

If you could solve other things, know more than the task asked, or have suggestions,
put them **in the PR description** under this exact heading:

```
## agent X's words:
```

with `X` your task file's number (this file is `agent-005.md`, so `## agent 005's words:`).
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

