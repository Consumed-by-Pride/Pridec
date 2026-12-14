# The agent grid

Proposed by the owner 2026-12-13: one long-lived reviewer (me), N short-lived
workers, each handed one unit, each opening a PR into the session branch,
reviewer merges only what is perfect, owner reruns the rest.

This document is the grid spec. It is written the way the emitter is written: a
unit exists only if it has an **acceptance command**, not a description.

---

## 1. Why this works here, and the one way it fails

It works because the repo already has what multi-agent work normally lacks:
**106 executable gate scripts and 196 measured corpus files.** An agent can
prove its own work without asking anyone. Most repos cannot do this, so
"parallel agents" degenerates into parallel opinion; here a unit is a command
that exits 0 or not.

It fails in exactly one way, and it is not quality — it is **contention**:

> Two agents that both edit `Low.expr()` conflict, no matter how unrelated their
> topics. `pfront/pear_ir/air_low.c3` is 7,563 lines and **262 functions**, and
> it is where 5 of the 6 current emitter gaps live. "One agent per feature" would
> put five agents in one function.

So the partition rule is not topical, it is **blast radius**:

- **A unit owns a set of paths exclusively.** No two concurrently-running units
  may share a path.
- Units that must share a hot file are **serialised within a lane**, and lanes run
  in parallel. Parallelism comes from *lanes*, not from units.
- Hot file families (`air_low.c3` expression family, `air_low.c3` type family)
  are separate lanes **only if their function sets are disjoint**. They are:
  type materialisation (`struct_inst`/`union_ty`/`enum_for`/`slice_ty`) takes no
  expression argument and is never re-entered from `expr()`; expression lowering
  never emits a `data` decl.

## 2. The five hard rules

Given to every worker verbatim. A PR breaking any of these is rejected without
further reading.

1. **Never edit a baseline/TSV to go green.** These are generated and are the
   single worst conflict magnet in the repo: `tests/baselines.tsv`,
   `tests/pfront/LOWERING_BASELINE.tsv`, `tests/lowering/KNOWN.tsv`,
   `tests/air/VERIFY_KNOWN.tsv`, `conformance/KNOWN_FAILURES.tsv`. If your fix
   changes one, **say so in the PR body** and leave the file alone. I regenerate
   it once, centrally, after merge.
2. **Your unit's acceptance command must fail before your change and pass after.**
   Paste both transcripts in the PR. A test that has never been seen failing is
   not a test — this repo has shipped three of those, most recently a sabotage
   `sed` that matched nothing and reported a passing negative test.
3. **No new dependency, no new generated artifact, no new file outside your
   declared paths.** If you need a new file, it is in your unit card.
4. **`make test-pfront` and the 196-file audit must not go backwards.** Run them.
   Paste the tail. A unit that fixes its own gap and lowers `examined=` or raises
   `unlowered=` elsewhere is rejected.
5. **No stubs, no TODO, no "not implemented yet" that a test is expected to
   tolerate.** If the honest answer is "this cannot be done yet", close the PR and
   say why in one sentence. That is a *good* outcome and costs nothing.

## 3. Lanes and units

34 units. Numbers are unit IDs for PR titles: `unit/A7: posttest loop shape`.

### Lane A — type materialisation (`air_low.c3` type family) · 4 units · PARALLEL
Exclusive paths: `pfront/pear_ir/air_low.c3` **only** for
`struct_inst`, `union_ty`, `enum_for`, `slice_ty`, `type_in_root`, `lw.ty`,
`lw.nominal`. Disjoint from lane B.

| id | unit | acceptance |
|---|---|---|
| A1 | `alloc` of a type with no computed size | `examples/effect_demo.pie` emits + `verify-low` clean |
| A2 | `ty-negation` (`!T`) materialisation | `examples/generics_demo.pie` emits + clean |
| A3 | named alias (`ty-name`) in a value position | `examples/union_intersection_showcase.pie` emits + clean |
| A4 | `ty-name` resolution is memoised per decl; prove no duplicate `data` | new fixture + `airtool verify-low` rejects duplicate decl |

### Lane B — expression lowering (`air_low.c3` expression family) · 6 units · SERIAL
Exclusive: `Low.expr`, `Low.callee_fn_a`, `Low.stmt`. **One PR open at a time.**

| id | unit | acceptance |
|---|---|---|
| B1 | `p.T given, T wanted` coercion at call arguments | `tests/lowering/h01_prompt_stdlib.pie:9` emits; `examples/hybrid_scoped_effects_showcase.pie` 2 of 4 errors gone |
| B2 | same coercion, pointer arithmetic + deref position | new fixture; `verify-low` clean |
| B3 | quoted/staged code with no determinate type | `examples/sigils.pie` emits + clean |
| B4 | `unit` result of handler arm marked but not lowered | audit: 0 `UNLOWERED unit` on programs that emitted |
| B5 | `UNLOWERED ident` (15 corpus notes) — each is either a marker gap or a drop; classify all 15 | audit count for `ident` = 0 or every survivor documented in the PR |
| B6 | `UNLOWERED string` (12) — same discipline | same |

### Lane C — control-flow shape facts (rung 0.5) · 4 units · SERIAL
Exclusive: `air_write.c3`, `air_read.c3`, `air_verify.c3`, `air_low.c3`
control-flow sites only. Each unit serialises **one** fact end-to-end
(emit → write → read → verify → round-trip) and is a complete vertical slice.

| id | unit | acceptance |
|---|---|---|
| C1 | `NF_POSTTEST` → `.air` `posttest` marker | `airtool roundtrip` byte-identical on 196 files; a fixture with a `do..while` shows the marker |
| C2 | `NF_DENSE_SWITCH` → `.air` dense/sparse marker | as C1 |
| C3 | `NF_TAIL` → `.air` `tail` call marker (today only the *effect row* writes `tail`) | as C1 |
| C4 | `NF_BOUNDS_PROVEN` → `.air` `bounds ok` marker | as C1; plus a **negative** fixture where the check is emitted and the marker is absent |

C3 is deliberately one of the four: I found `tail` appears twice in the corpus
`.air` files and both are a *field named* `tail` in a constructor, not a tail
call. There is no tail-call marker in the format at all.

### Lane D — gates (new tests, no compiler edits) · 8 units · PARALLEL
Exclusive: one new file under `tests/` each. **Zero** overlap by construction.
This is the lane for agents with no compiler experience — the highest
value-per-risk in the grid.

| id | unit | acceptance |
|---|---|---|
| D1 | gate: no `.air` declares a `data` whose fields are never initialised | own script, red on a synthetic bad `.air`, green on corpus |
| D2 | gate: every program in `tests/exec` that emits also round-trips | own script |
| D3 | gate: `verify-low` cannot pass a duplicate ctor name | own script + fixture |
| D4 | gate: no `.air` references an undeclared nominal | own script |
| D5 | gate: corpus-wide, `examined=` never falls below the recorded floor | own script reading the TSV read-only |
| D6 | gate: every `unsup()` string in `air_low.c3` has a corpus fixture that triggers it, or is listed as unreachable | own script |
| D7 | gate: the 16 fact flags are each read at least once *and* the 13 discarded ones are listed with a reason | own script |
| D8 | gate: `--emit-air-low` is idempotent — same source twice, identical bytes | own script |

D6 and D7 are the interesting ones: D6 forces 85 `unsup` calls to be either
reachable or admitted dead. D7 is the `WHICH_FIRST.md` table turned into a gate,
so the "computed and discarded" set can only shrink deliberately.

### Lane E — the contract (docs only, no code) · 4 units · PARALLEL
Rung 4. Exclusive: one new file under `docs/specs/` each.

| id | unit | acceptance |
|---|---|---|
| E1 | census: every AIR construct the low profile can emit, with line ranges in `air_write.c3` | file exists, every construct has a sentence fixing its **evaluation**, or is marked `UNDEFINED` |
| E2 | the `data`/ctor/field layout rules: alignment, padding, boxing | same discipline |
| E3 | the handler/CPS lowering contract: what a `handler-arm` means operationally | same discipline |
| E4 | the `.air` numeric semantics: overflow, division by zero, shift range, comparison of `usz` vs `i64` | same discipline |

E4 is the one that decides rung 5 (arithmetic drift) and nobody has written it.

### Lane F — theory delivery or deletion (13 facts) · 4 units · PARALLEL
Exclusive: one file under `docs/dev/facts/` each, plus the ability to *propose*
code. Each unit answers, for its assigned facts: **deliver to `.air`, or delete
the computation?** Deliver = a C-lane-style vertical slice. Delete = a diff
removing it plus a gate preventing its return.

| id | facts | acceptance |
|---|---|---|
| F1 | `NF_SYNTHETIC` (17 files), `NF_RESOLVED` | decision + evidence |
| F2 | `NF_READONLY_PARAM`, `NF_QUALS_COMPLETE`, `NF_TYPED` | decision + evidence |
| F3 | `NF_EXHAUSTIVE`, `NF_MATCH_INEXHAUST`, `NF_REDUCTION` | decision + evidence |
| F4 | `NF_INDEPENDENT`, `NF_OPEN_ROW`, `NF_USED`, `NF_ERROR`, `NF_EXTERN` | decision + evidence |

`NF_SYNTHETIC` alone is referenced in 17 theory files and reaches nothing. Either
it is load-bearing for a decision I have not found, or it is the clearest example
of theory accrual in the tree. F1 is allowed to conclude "delete" and that is a
win, not a loss.

**Total: 4+6+4+8+4+4 = 30 units**, plus 4 reserve cards below.

## 4. Reserve cards (assign only after the first wave reports)

| id | unit | why it is reserve |
|---|---|---|
| R1 | `air_fold.c3` constant folding agrees with the front end's own folds | needs E4 first |
| R2 | `air_lint.c3` rules get negative fixtures | lint has 238 lines and no negative test |
| R3 | `air_low.c3` split: 7,563 lines / 262 fns into 3 files | pure refactor; highest conflict risk of anything in the grid, so it goes **last**, after lanes settle |
| R4 | corpus growth: 20 new programs each exercising one `unsup` string | feeds D6 |

R3 is deliberately last. A pure refactor of the hot file would conflict with
literally every lane.

## 4a. Rounds and numbering

Units are handed out as **one self-contained `.md` file per agent**, numbered
**globally and monotonically across rounds**:

```
docs/agents/round-01/agent-001.md … agent-005.md     this round
docs/agents/round-02/agent-006.md …                   next round starts at 006
```

A round's files are also published to Google Drive for distribution. The number is
a permanent ID: PR titles and review notes refer to `agent-042`, never to a lane, so
a unit that is rerun keeps its number with a `-r2` suffix on the branch
(`unit/agent-042-r2`) rather than getting a new one. Rejected-and-rerun must stay
traceable, otherwise "which attempt was this?" is unanswerable three rounds later.

Each file must be usable by an agent that has **no other context**: repo location,
toolchain bootstrap, the measured premise, exact paths it owns, acceptance command,
and the trap that names how the unit could be satisfied dishonestly.

## 4b. Cards

A unit is handed out **as a card**, not as a sentence. `docs/agents/cards/_TEMPLATE.md`
is the shape; four representative cards exist now as the standard:

- `cards/A1.md` — type materialisation, with the trap written out (do not fake
  an allocation size).
- `cards/B1.md` — the highest-value unit; one bug, two programs; trap is
  deleting the type check instead of correcting its rule.
- `cards/C1.md` — a complete vertical slice of rung 0.5, with the "reuse the
  existing attr form" hint so the agent does not invent syntax.
- `cards/D6.md` — pure gate work, no compiler edits, and a trap that names the
  exact way the card could be satisfied dishonestly.

A card without an acceptance command that has been **seen to fail** is not a
card. I write cards at the rate I can verify that, which is the real limit on
this grid.

## 4c. What round 01 taught the grid

Five units, five PRs, five merges. Recorded because the fixes are structural, not
per-agent.

**The toolchain was the largest single cost, and it was the repo's fault.** Agents
reported spending about half their effort getting a compiler. Three stacked traps:

1. `tests/grown/setup_toolchain.sh` extracted `google_drive/c3-linux-static.tar.gz`.
   That file does not exist. The tarball on disk and in Drive is
   `google_drive/c3-binaries.tar.gz`. The restore path was dead on arrival.
2. `make pfrontc` with no `C3C=` tries to **download** c3c v0.8.4 from GitHub.
   Sandbox has no route to `release-assets.githubusercontent.com`, so it fails with a
   TLS error that points at the Makefile rather than at the missing toolchain.
3. Compiler binaries live outside the persisted workspace, so every reset loses them.

Fixed at the root: toolchain resolution now lives in the `c3c:` rule —
local installs first (`~/.cache/c3tool/c3c087`, `~/c3bin/c3c`), the committed
workspace tarball second (0.8.7, no network), the network last. Verified by wiping
the toolchain and running a bare `make pfrontc`: it installs and builds. **Cards no
longer contain build arguments at all**, because there are none to contain.

**Every card now ends with the same two blocks**, so they stop being pasted in by
hand each round:

- *"You are good to open a PR once your explicitly stated task is complete"* — with
  the `## agent N's words:` heading, where N is the card's own number. Extra ideas go
  there, not into the diff.
- *"Getting the compiler"* — one command, and the explicit warning that a GitHub
  fetch means the toolchain is missing rather than slow.

**Cards under-promise blast radius.** Unit C4 was carded as
`air_write`/`air_read`/`air_verify` and legitimately needed ten files, because the
fact could not be carried without `air_ir`, `air_util` and `theory_absint`. That is
not scope creep, it is the card being wrong. Future cards for contract work should
say: *"expect to touch the writer, the reader, the verifier, and one supporting type
module; if you need more, say so."*

## 5. How the review works

The owner's rule is "keep only the absolute perfect ones". Made mechanical:

**Merge iff all of:**
1. Acceptance command: transcript shows **red before, green after**.
2. `make test-pfront` ≥ 191/0 and the audit's `unlowered_total` did not rise.
3. Diff touches only the unit's declared paths (`git diff --stat` checked).
4. No baseline/TSV edit (or a stated reason and no edit).
5. No new `unsup()` / no `TODO` / no test weakened to accommodate.

**Reject reasons, published in the PR, one of:**
`WRONG-RED` (the "before" transcript does not fail), `SCOPE` (touched another
lane), `BASELINE` (edited a TSV), `REGRESSION` (gate went down), `HOLLOW` (test
passes on broken input — this is the bug class that has bitten this repo three
times), `STUB`.

`HOLLOW` is the one I will check hardest, because it is invisible to the author:
a test that reports PASS on input it did not actually examine. The audit itself
had this disease this week — 60 emitted structs reported as unlowered, and it
survived because one of three code paths was already correct.

## 6. What I do, continuously, while workers run

- Own the grid: reassign, split a unit that turned out to be two, retire a unit
  that turned out to be nothing.
- Own the **hot files**: if a unit needs `Low.expr` changed and B-lane holds it,
  I serialise.
- Own the **baselines**: regenerated once, after merges, by me only.
- Own **integration**: run the full gate set on the merged branch, not per-PR,
  because a green PR can still break a neighbouring lane.
- Own **the number**: `N/N programs emit, 0 verify errors, 0 true UNLOWERED` is
  a single figure I publish each round. If it does not move, the round failed no
  matter how many PRs merged.

## 7. The honest cost

- **The grid is the bottleneck and it is my job.** Handing a vague unit to 30
  agents produces 30 plausible-looking PRs, which is worse than one good one. If
  I cannot state a unit's acceptance command, that unit is not ready to hand out.
  Expect me to under-fill lanes rather than invent work.
- **Parallelism is bounded by lanes, not agents.** Realistic concurrency: 5 lanes
  × ~1 open PR = **5–6 in flight**, not 30. The other 24 units queue. Budget buys
  *thoroughness per unit*, not throughput — and for this repo that is the better
  trade, because the failure mode so far has been breadth without proof.
- **Merge conflicts on the hot files are the tax.** The five rules minimise them;
  they do not eliminate them. Any unit that must touch `air_low.c3` beyond its
  declared function set gets bounced back to me to re-key.
- **Rejected work still costs.** A `HOLLOW` rejection at PR time is cheap; the
  same bug found three rounds later is expensive. That is why rule 2 (paste the
  red transcript) is not negotiable.
