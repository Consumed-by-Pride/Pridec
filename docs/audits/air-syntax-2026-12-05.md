# Does the AIR text format need another syntax upgrade? — 2026-12-05

Question (verbatim): **"see if the syntax of AIR needs any more upgrading"**.

Short answer: **no further *syntax* upgrade is needed; the syntax was not the
problem.** A grammar read of `docs/specs/AIR.md` against both sides of the
interface (`air_write.c3` prints it, `air_read.c3` parses it) finds the surface
expressive enough for every construct the producer emits, and the 3.1 revision
already fixed the only real ambiguities (`· k` vs `to k`, `infer` vs `?`,
version-overloaded `low`). What the audit *did* find is that a handful of
**implementation defects** were hiding underneath a format that looked
well-formed — most importantly a **silent 64-arm truncation** in the IR
constructors that no test could see, because the truncated file still *parsed*.
Those are fixed in this commit; this note is the ledger.

Method: static read of the spec and of every reader/writer/consumer site
(`air_ir`, `air_read`, `air_write`, `air_lower`, `air_low`, `air_ll`, `air_c`,
`air_c3`, `air_facts`, `air_verify`, `air_lint`, `air_fold`, `legacy/pear1`,
`legacy/pear2`), a comment-stripped tag census, and cross-checks of every
fixed-size array that can hold an arm, an operand or a switch case.

**Every fix in this ledger has now been compiled and executed** (§6). The first
build ever run against these sources found four defects the audit's static read
did not — a method-shaped helper with no receiver, a `@sizeof` on a type (C3
0.8.6 accepts only expressions), 12 mangled allocation expressions left by a
mechanical rewrite, and two functions releasing arrays they never declared. All
are fixed; both binaries build and every AIR suite runs green. §6 records the
exact commands and counts.

---

## 1. Verdict

| area | verdict | evidence |
|---|---|---|
| grammar vs producer | **adequate** | every tag in `AirCnsTag`/`AirCmdTag`/`AirPrdTag`/`AirPatTag`/`AirTypTag` produced by the lowerers has a writer production and a reader production, except the two documented-dead consumers (§2.6) |
| grammar vs consumers | **adequate** | `air_ll`, `air_c`, `air_c3`, `pear1`, `pear2` need nothing the text cannot carry; the one gap (`s_recursive`) is a *field* the text omits, not a syntax shortfall (§2.5) |
| ambiguity | **resolved in 3.1** | `store` command vs `store(…)·k` consumer, `;` vs `,` in consumer operand lists, `to`/`then`/`low`/`rangeex` reserved-word coverage — all readable with one token of lookahead and already documented |
| **implementation** | **defective (this commit)** | silent 64-arm drop; reader stricter than the writer; per-consumer arm/case ceilings; version constants drifted from the header; stale "AIR 2.0/2.2" names in code and docs |
| needs a **4.0**? | **no** | nothing found requires new grammar; the defects are container sizes, one omission, and naming |

The distinction matters because two of the three "upgrade" candidates were not
syntax at all. Adding a production would have hidden them.

## 2. Defect ledger

Severity is about *what a user loses*: **S1** = a legal program is compiled into
a different program, silently; **S2** = a legal program is refused; **S3** =
drift or dead surface (no user-visible wrong answer, but it misleads the next
reader).

### 2.1 S1 — the 64-arm silent drop (the reason for this audit)

`AIR_ARM_CAP` was **512** in the 2.x lowerer (`air_lower.c3:352`), the front end
accepts up to 500 arms in a match (`tests/pfront/syntax/x09_torture_scale.pie`),
and **three** other places disagreed:

| site | old behaviour | effect |
|---|---|---|
| `AirCns.branches[64]`, `AirCmd.branches[64]` (was `air_ir.c3:187,202`; now `:215,230`) | fixed arrays | storage could not hold what the lowerer built |
| `air_mk_case` / `air_mk_match` (was `air_ir.c3:488–493,583–586`) | `for (i=0; i<bc && i<64; i++)` | arms 65+ **vanished**, no diagnostic |
| `AirCmd.add_branch` (was `air_ir.c3:409`; removed) | `if (count>=64) return;` | silent drop on the append path too |
| text reader `Rd.branches(..., 64)` (`air_read.c3:767`) | `fail("more than 64 branches")` | the **reader was stricter than the producer**: `fmt` rejected a file `pfrontc` had just written |
| `PearCg` stack `AirCns` (`legacy/pear1/pear.c3:1590` (was)) | copied into `[64]`, set `branch_count = c.branch_count` | count said 300, only 64 slots filled → **read past the array** |
| `M1Gen.match_*` (`legacy/pear2/pear2_match.c3:113,262,404,843`) | refused `branch_count > 64` | legal wide matches fell off the backend |
| `PearCg.emit_scalar_dispatch` (`legacy/pear1/pear.c3:793`) | refused `> 64` | same |
| `Ll.emit_switch` (`air_ll.c3:949`, was `:945`) | `usz[64] bi; long[64] cv;` | case 65 was dropped, then "more than 64 cases" was reported *after* the loop had already lost it |
| `Ctx.emit_switch` / `C3Target.emit_switch` | no cap | emitted correctly — *the two backends disagreed* |

A match with 65..512 arms therefore lowered "successfully" and wrote a `case`
with 64 arms: every input above arm 64 matched **nothing** (or the wildcard,
if one survived). The artifact was well-formed, so `check`, `fmt` and `verify`
all passed it.

Why no test caught it: `tests/air/test_pattern_fail_closed.py::ArmCapTests`
regex-scanned **only `air_lower.c3`** for `&& bc < 64`, i.e. the one file that
was already correct. The constructors — where the copy happened — were not
scanned, and a runtime test could not see it because the output parsed.

### 2.2 S1 — the switch tables (same shape, downstream)

`air_low`'s block terminator stored a certified scalar dispatch in
`long[32] swvals; usz[32] swto` and `blk_cmd` re-guarded at `nb < 33`
(`air_low.c3:66,973,6852`). A switch that certified 40 cases emitted 32 and
sent the rest to the **default**. The string-switch path had the same 32-case
and 64-arm ceilings in its staging arrays.

### 2.3 S1 — silent prefixes in pattern/operand staging arrays

Same bug class, smaller blast radius, all in `air_lower.c3` (2.x path):

- tuple / array **literals**: `AirPrd*[64] s` / `AirPrd*[16] vars` staged the
  first 64/16 operands and *ended* the literal;
- **call arguments**: `AirPrd*[16] avars` (`air_lower.c3:2388`) — an 18-argument
  call emitted a 16-argument AIR call;
- **struct literals**: `AirFieldInit*[65] ordered` with `oi > 62` guards — the
  63rd+ declared field fell out of the declaration-order remap;
- **sub-patterns**: `AirPat.sub[64]` — a tuple/variant pattern wider than 64
  lost its tail in the constructors *and* the reader refused at 64;
- **gep indices** (`air_c.c3:845`, `air_c3.c3:576`): the "more than 15 indices"
  diagnostic fired **after** a loop that had already dropped index 16+.

### 2.4 S2 — reader/writer asymmetry

`Rd.branches` took a `cap` and refused past 64. This is a round-trip contract
violation independent of §2.1: **the writer could print more arms than the
reader would read**. Same for pattern sub-lists (§2.3).

### 2.5 S3 — a field the text cannot carry

`AirDecl.s_recursive` is set by `air_low` (`air_low.c3:423`, from
`NF_RECURSIVE_TY`) and consumed by `air_c` (`air_c.c3:2777`), but
`air_write` prints nothing for it and `air_read` has no production. It is a
**semantic hint on a declaration**, not a surface form, so the fix is either a
header attribute (like `readonly`) or to derive it in the consumer — *not* new
grammar. Not fixed here (see §5); recorded so the next audit does not
re-discover it.

### 2.6 S3 — dead consumers, no text form

`ACNS_SUBST` and `ACNS_LABEL` are enum members with no writer case and no reader
production; the writer's `default:` refused them while calling them "AIR 2.0".
They are unreachable from the producer (`ACMD_LABEL` is the low profile's
label). Left in place, relabelled honestly.

### 2.7 S3 — version drift

`AIR_TEXT_MAJOR=2 / MINOR=0` (`air_text.c3:18`) while `air_write` printed a
hard-coded `"air 3.1"`. The constants fed nothing, so they could not drift
*loudly* — they just sat there contradicting the format. The reader's accepted
range (2.0–2.2, 3.0, 3.1) is intentional and unchanged.

Doc drift in the same family: `README.md:13,42,121,166` and
`ARCHITECTURE.md:112,120` called the format "AIR 2.2" while the normative spec
has been 3.1; module banners in `air_read`/`air_write`/`air_verify` said
"AIR 2.0".

## 3. What was changed in this commit

Principle: **no stage may carry a prefix of a dispatch**, and the reader may not
be stricter than the writer.

| fix | file(s) | shape |
|---|---|---|
| arm list is grown, not fixed | `air_ir.c3` | `AirBranch** branches; usz branch_count` on `AirCns`/`AirCmd`; `air_set_arms` copies **all or fails**; `air_arm_push`/`air_cobranch_push` for the reader |
| no construction-time clamp | `air_ir.c3` | `air_mk_case`/`air_mk_match`/`air_mk_handle`/`air_mk_cocase` return `null` on failure instead of a shorter node (every caller already turns `null` into `note_oom`/refusal) |
| pattern sub-list grown | `air_ir.c3` | `AirPat** sub` + `air_pat_push`/`air_pat_set_subs`; `fields[64]` stays and **refuses** past 64 |
| other fixed caps refuse instead of dropping | `air_ir.c3` | `air_mk_jump`/`air_mk_label` > 16 args, `air_mk_lambda` > 16 binders, `air_mk_typ_tuple`/`air_mk_typ_sum`/`air_mk_typ_effrow_open` past their documented width → `null` |
| reader accepts any width | `air_read.c3` | `Rd.branches` grows; pattern lists grow; no 64s left on those paths |
| consumers sized to the match | `air_ll.c3`, `air_low.c3`, `pear.c3`, `pear2_match.c3` | `emit_switch` table, `t_switch`, `arms()` join list (was `[256]`), string-switch staging, pear1's stack `Cns` now *points at* the match's arms instead of copying |
| alignment with the spec's own limits | `air_low.c3` | clause list on a function (`Node*[256]`, previously a silent drop, later a refusal) is sized to the function |
| decl and docs | `air_text.c3`, `air_write.c3`, `README.md`, `ARCHITECTURE.md`, `docs/specs/AIR.md` | version constants are the single source the header is printed from; "AIR 2.2/2.0" → 3.1; the spec's limit list now says **branches have no separate limit** and consumers must reject rather than lower a prefix |

Tests added or tightened:

- `tests/air/test_pattern_fail_closed.py::ArmCapTests` — rewritten from
  *"fixed arrays must refuse"* (true of the old shape, wrong as an invariant) to
  *"no stage may carry a prefix"*: the IR node may not store arms in a fixed
  array; no carrier may copy a list with a literal bound **and** an arm-shaped
  source; the reader may not re-acquire a limit; the switch-table functions may
  not stage dispatches in fixed arrays.
- `tests/air/wide/wide_match.air` + a block in `tests/air/run.sh` — a 300-arm
  `case` that must survive `check` and `fmt` **arm-for-arm**. This is the test
  that would have caught §2.1: it counts arms on both sides instead of comparing
  bytes, because a truncated print can still be canonical.

## 4. What was deliberately *not* changed

- **`AIR_ARM_CAP = 512` in `air_lower.c3` stays as a scratch bound.** The IR no
  longer inherits it, so it no longer truncates anything; raising it is a
  separate question about the parser's own limit, not about the format.
- **`fields[64]`, `binders[16]`, `jump_args[16]`, `subs` on `AirTyp[64]`** stay
  fixed, because the *spec* fixes them (16 binders/operands, 64 fields, 8 type
  args). They now **refuse** instead of storing a prefix. Widening them would be
  a spec change with no evidence it is needed.
- **`s_recursive`** (§2.5) — design decision, not done: adding it to text means
  choosing between an attribute and a consumer-side derivation.
- **`ACNS_SUBST`/`ACNS_LABEL`** — deleting enum members touches every `switch`
  that lists them; they are now labelled as having no text form.

## 5. Answer to the question

**The syntax does not need upgrading.** The 3.1 surface already carries
everything the pipeline produces and every consumer needs, and the ambiguities
that a 2.x-era reader had to disambiguate are gone. What needed upgrading was
the **trustworthiness of the format as a contract** — a reader that accepted
what the writer wrote, constructors that never shortened a dispatch, and tests
that look at all the carriers rather than the one file that was already right.

If a 4.0 is ever warranted, the candidates from this audit are, in order:
(1) a home for `s_recursive` (attribute vs derived); (2) dropping the dead
consumers; (3) nothing else found.

## 6. Executed, not just argued (2026-12-05, second pass)

The audit above was written in a sandbox with no C3 compiler, so it could only
claim properties of the source. The compiler was then supplied (c3c 0.8.6, from
the user's Drive) and LLVM 23 (the `llvm-runtime-clang-linux-x64` npm runtime the
Makefile expects), and everything below was actually run.

### 6.1 Defects only compilation found

The first `c3c compile` of these sources rejected four things a static read
cannot see. None was in the audit's static defect list; all are fixed:

| # | defect | where |
|---|---|---|
| 1 | `fn void Low.ss_free(...)` declared as a method with no `Low` receiver | `air_low.c3` |
| 2 | `@sizeof(<type>)` — C3 0.8.6 accepts **only expressions**; types use `T::size` | 34 sites |
| 3 | a mechanical rewrite mangled 12 allocation expressions into `(((sz)T**)malloc(n) * T*::size)` | `air_low.c3`, `air_lower.c3` |
| 4 | two functions freed `end_blk`/`end_val` and `bodyb`/`endb`/`endv` that they never declared (copy-paste between the arm-chain and the switch lowerer) | `air_low.c3` |

(2) is a real portability note for the repo: the 0.8.4 spelling in the Makefile
header (`C3C_VER := v0.8.4`) accepts `@sizeof(T)`; 0.8.6 does not. The tree now
uses the form both accept, so either compiler works.

### 6.2 What ran, and the numbers

```
make test-air       10 python gates -> boundary.sh -> tests/air/run.sh
                    air tests: 299 passed, 0 failed   (corpus: 275 of 303 sources emit)
make test-air3      test_c3_target.py -> tests/air3/run.sh -> gate.sh
                    air3 tests: 31 passed, 0 failed
                    prog corpus 35/35, x86 2/2, freestanding 3/3 + 1/1,
                    syscall/bare/linkage PASS, stdlib 261 OK
                    exec corpus 104/104, internalized 104/104
```

The **wide dispatch is verified end to end**, which is what §2.1 existed for:

- `x09_torture_scale.pie` (the 500-arm source) lowers to a 5.4 MB
  `.low.air` with **0 errors** — the emitter no longer has a 64-arm ceiling;
- `tests/air/wide/wide_match.air` is now **generated by `pfrontc --emit-air`**
  from 300-arm source rather than hand-written, and all 300 arms are present
  and in order;
- `airtool fmt` round-trips it **byte-identically** — 300 arms in, 300 arms out.

An earlier hand-written draft of that fixture used `(int 0 : i64)` as a producer
form. That form does not exist: the writer prints a typed integer as
`0 : i64`, and `(name …)` is the operator/paren production. The fixture was
wrong, not the reader — generating it from the compiler removed the guesswork
and is why the check is trustworthy now.

### 6.3 Two failures that are *not* from this work

`tests/air3/gate.sh` ends with `WRONG=1` on
`tests/air3/prog_native/ef07_resume_twice_traps.pie` (the internalized run
reports the same file for the same reason). The program expects a one-shot
continuation resumed twice to trap (exit 132); it exits 5 instead.

**This is pre-existing.** A worktree at the base commit `8379aeb`, built with
the same c3c and LLVM 23, fails the identical file identically:

```
baseline: PASS=0 FRONT=0 NOLOWER=0 VERIFY=0 LLVM=0 WRONG=1 NOTARGET=0 of 1
branch:   PASS=0 FRONT=0 NOLOWER=0 VERIFY=0 LLVM=0 WRONG=1 NOTARGET=0 of 1
```

and the baseline's `tests/air/run.sh` reports 298 passed where this branch
reports 299 (the extra one is the new wide-dispatch check). The gate's recorded
floors (`EXEC_PASS_FLOOR=84`, `STDLIB_OK_FLOOR=260`, `WASM_EXEC_PASS_FLOOR=82`)
are all met or exceeded; only the strict `WRONG=0` clause trips. It is therefore
an open defect in the `handle`/fiber lowering, tracked here and not caused by the
AIR text work.

### 6.4 One stale test anchor, fixed

`tests/air3/test_c3_target.py` looked for `fn Val C3.prd(` / `fn void C3.cmd(`
but the module's receiver has been `C3Target` since before the base commit, so
the gate failed with "could not find the dispatch body". The anchor now names
`C3Target`; the test then passes and its agreement report is meaningful (19
command and 15 producer tags are legitimately out of the low profile and are
listed as notes, not failures).

### 6.5 Still unverified

The `wasm32` run is skipped without `ziglang`/`wasmtime`, and `boot` skips its
run without `qemu-system-i386`, exactly as the gate prints. Those are toolchain
absences, not source doubts, and the gate reports them rather than passing
silently.

## 7. Re-measured on the campaign tree (2026-12-06, bug-hunt round 9)

### 7.1 §6.3's WRONG=1 is a ghost on this tree

`tests/air3/prog_native/ef07_resume_twice_traps.pie` was re-measured after the
merge of the campaign branch (which carries the §11.7 repair from bug-hunt
round 1, commit 5e29d54, that this audit's sandbox predated): the file's own
header pins `-- EXIT: 5` — the multi-shot replay with the new answer planted at
the captured perform site — and the program exits 5. The name is the relic,
not the expectation. `tests/air3/gate.sh` on the merged tree:

```
native:         PASS=12 WRONG=0   (11 before round 9 — see §7.2)
exec:           PASS=104 WRONG=0
prog internalized: PASS=46 WRONG=0
exec internalized: PASS=104 WRONG=0
air3 lowering gate: PASS
```

The §6.3 baseline comparison (`8379aeb` vs branch, both WRONG=1) was measuring
the pre-repair header on both sides. Nothing to fix in the handle/fiber
lowering; the open-defect status is withdrawn.

### 7.2 §11.7's OTHER half was ungated — now pinned

ef07 gates the multi-shot replay, but the one-shot discipline ("only a
continuation captured BEHIND an answered request stays one-shot and traps")
had no corpus fixture. Round 9 reconstructed it and measured: the second
perform's continuation — captured during the replay after the first answer —
resumed twice exits **132** (SIGILL via `__pride_trap`), exactly the
contract. It is now a fixture:
`tests/air3/prog_native/ef08_one_shot_behind_answer.pie` (`-- EXIT: 132`),
picked up automatically by gate.sh's native and internalized runs (native
11 → 12). Both halves of §11.7 are gated now; ef07 keeps the misleading name
but its header governs.

### 7.3 §2.5 `s_recursive` got its home: derived, not carried

The audit's §5 candidate (1) — attribute vs derived — resolves to **derived**:
`air_c` now computes the recursion report from the module the consumer
actually received (a DFS over the data→data pointer edges; a decl counts iff
it sits in a pointer-guarded cycle — self-loop or mutual). This is
path-independent by construction: `s_recursive` has no text form (§2.5), so a
module rebuilt by `air_read` always carried `false` and the count differed by
path (in practice: always 0 through `--emit-c`). Measured on the merged tree:
member_demo's self-recursive `Node` counts 1, a mutual `Expr`/`Stmt` probe
counts 2, non-recursive data counts 0 — on the same binary, same path. The
forward typedefs themselves stay unconditional (always sound); the flag stays
as the stratified analysis' dormant hint. Emitted C is unchanged; only the
report counter became real.
