# Sovereignty audit — every refusal in the default build (2026-12-30)

Mandate (owner, 2026-12-30): *hunt down everything which goes against
"programmer knows what they are doing, no mandatory disciplines" and report.*
No verdicts were changed; this is the inventory, the classification, and the
contradictions the hunt turned up.

## Method

1. Every diagnostic-emitting call site was enumerated by script:
   **81 `.error()`/`SEV_ERROR` sites across 14 files** (raw extract in
   `error_sites_raw.txt`, one block per site with 7 lines of guard context).
2. The enforcement point was read in full: `DiagBag.add` /
   `add_labeled` in `pfront/pfront_core.c3` (the sovereignty downgrade),
   `theory_refusal_code` (the gated-code list), and `error_hint_firm`
   (the deliberate bypass).
3. The harness's own default-build classification was extracted from
   `tests/pfront/run.sh`: the `EXPECT` table is scored under `--refuse`
   (the refusal contract); the `SOVEREIGN` list then re-runs the same
   fixtures **with no flags** and asserts `rc == 1`, `0 error lines`.
   Fixtures with `EXPECT > 0` that are **not** in `SOVEREIGN` are the ones
   that stay errors in the default build. At the audited HEAD (`478289a`)
   the full suite was green (rc=0), so this classification is verified
   behaviour, not intent.
4. `docs/reference/ERRORS.md` (162 codes, `make test-codes`-generated) was
   cross-checked against the call sites. Empirical binary checks of the
   fixture verdicts were NOT re-run this pass — the sandbox toolchain
   (c3c 0.8.7) was lost to a reset; the last verified full gate is the one
   at `478289a`. Everything below is consistent across code, harness and
   the generated index.

## The gate

`pfront_core.c3`, `DiagBag.add`:

```c3
// Sovereignty: a proven theory finding is advice unless the owner asked
// for refusals (`--refuse`). See g_theory_refuse above.
if (sev == Severity.SEV_ERROR && !g_theory_refuse && theory_refusal_code(code))
    sev = Severity.SEV_WARNING;
```

`theory_refusal_code` gates 14 codes to warnings by default:
`E3100, E3104, E3111, E3290, E3293, E4055, E4057, E4160, E4161, E4166,
E4240, E4243, E4250, E4274`. The 24-fixture `SOVEREIGN` list pins the
default build to warnings (rc 1, no error lines) for every seam that used
to be a refusal question. `error_hint_firm` temporarily forces
`g_theory_refuse = true` and is used exactly twice, both for E3100, both
when the programmer's own annotation asked for strictness: `--strict-types`
(`inf.strict`) or the per-expression `@int(...)` annotation
(`NF_STRICT_INT`, `pfront_core.c3`: "an integer mismatch is an error even
in permissive mode"). That bypass is sovereignty-consistent: the
programmer wrote the annotation; the compiler is not inventing it.

Opt-in enforcements (never default): `--refuse` (the 14 gated codes),
`--strict-types` (promotes E3100 shape mismatches), `--strict-vis`
(E3050/E3051 privacy — `VisibilityCheck.enforce`, default off, comment:
"Pride's stdlib predates `pub`"), `--lint` (advisories), `--deny-leaks`,
and the `theory_gate` promotion of ownership/division proofs.

## What still refuses in the default build (no flags)

### Class 1 — the compiler cannot proceed (not discipline)

The program has no meaning the compiler could compute, or the compiler
would not terminate. Refusing here is forced; the alternative is emitting
garbage or hanging.

- **Lexer/parser**: E1001 (nesting), E2010 lex, the 5 syntax errors of
  fixture 168, E1002.
- **Modules/links**: E2001 circular import, E2002/2003/2004 module files,
  E3001/3002/3004 unresolved import/export.
- **Name/shape resolution**: E3003, E3006, E3011 (anytype position),
  E3007 (break/continue outside a loop), E3040 (binding used in its own
  initialiser — fixtures 19/142/143), E3107 (cast target uninferrable),
  E3108 (`.{} ` with no expected type), E3109 (aggregate cast).
- **Constant arithmetic** (fixtures 11/15): E3030 negative array length,
  E3031 overflow, E3032/E3034 division by zero in a constant expression,
  E3033 non-constant discriminant, E3035 shift range. The compiler must
  compute these values to lay out the type; "sovereign" cannot mean
  inventing a value for `10i64 / 0i64`.
- **Layout**: E3020 recursive type of infinite size, fixture 08 type cycle,
  fixture 15 array cycle. Same reason as above.
- **Declaration ambiguity**: E3350 duplicate field, E3351 duplicate
  variant, E3352 duplicate discriminant (fixtures 36/37). The declaration
  has no single meaning to compile.
- **Representation contract**: E3353 (enum payload must be one word — the
  enum repr is i64-valued; the message says how to box), E3354 (pattern
  binder count vs payload count). Arguably design, arguably forced: the
  repr is the language's, and the alternative is silent corruption.
- **Metaprogramming well-formedness**: E3200/E3250 (stage nesting limits —
  compiler resource caps), E3203/E3202 (box capture not in Γ, fixture 266),
  E3280 (CTFE over a dynamic body, fixture 267), E3412–E3427 (IRDL rules
  with no executable meaning, fixtures 29/32/104/28). The macro/dialect
  code itself does not run; refusing is the same class as a syntax error
  in the generated program.
- **Internal certificates**: E4034 (e-graph certificate failure), the
  lattice-law failure paths. If these fire, the compiler's own reasoning
  is broken; refusing is the only sound option. (E4274, the record-lattice
  certificate, is on the gated list instead — inconsistent classification,
  same nature.)

### Class 2 — termination guards, wrongly labelled in the source

E4240 (alias cycle) and E4243 (non-regular generic recursion) protect
monomorphisation from non-termination. Both are on the gated list, so the
default build warns and `--refuse` rejects — the correct sovereignty
verdict for a program the programmer may know more about than the
compiler (a family that is never instantiated does not hang anything).

Two stale claims say otherwise and should not be trusted:
- `pfront/theory_stratified.c3` comment: "Rejected by default (Phase 2)" —
  false in the default build; fixture 106 is in `SOVEREIGN`.
- (`docs/pfront/THEORY.md` has its own stale sentence; see
  "Contradictions" below.)

### Class 3 — policy refusals (the genuine disciplines)

Three behaviours refuse a program that has a perfectly computable
meaning. These are the audit's real findings. Nothing was changed; the
owner decides.

1. **E3230 — `ub!` outside `unsafe`** (fixture 27; 1 default error).
   `theory_modal.c3`: a `ub!` claim hidden *inside a larger expression*
   must be wrapped in `unsafe`; a `ub!` that is a whole clause/arm/statement
   body needs no wrapper ("already visible and named, and the signature
   carries `! [UB]`"). This is the one place the compiler demands an
   annotation. Note it disciplines the *claim*, not the program: `ub!` is
   already the programmer asserting power over the compiler, and the rule
   only says "say it where it hides". Sovereignty-consistent by the code's
   own argument, but it is the strictest remaining default and worth
   naming as such.
2. **E3705 — unknown field on a structural row** (fixture 145; emitted by
   the obligation solver, `ObFail.OB_NO_FIELD`). An error **in every
   mode**. This is the only static type mismatch that refuses by default:
   the parallel nominal miss (E3104) is a warning, the general HM mismatch
   (W3100) is a warning, and THEORY.md §7's own table says "unknown field
   on a nominal struct → warning; error under `--refuse`". The structural
   row is decided by the checker through the solver, and the solver path
   is not on `theory_refusal_code`. If the owner reads the row miss as a
   type mismatch like any other, this is the one code whose default
   contradicts §7's table; it is the top candidate for demotion to the
   gated list (which would move fixture 145 to `SOVEREIGN` and make the
   table self-consistent). Decision on record needed either way.
3. **E3060/E3061 — definite assignment** (`pfront_defassign.c3`: "read of
   a `let mut` on a path where it may still be unassigned", "compound
   assignment reads the variable it is about to write"). Runs
   unconditionally in `pfront_main.c3` on the final post-rewrite tree
   whenever no earlier error fired — a hard error in the default build.
   This is Rust-style init discipline: the program has a computable
   meaning (the value is simply unspecified), and the compiler refuses it.
   Two hygiene gaps compound the policy question:
   - **No suite coverage**: no fixture in `run.sh` expects 3060/3061, so
     the refusal is unpinned and could silently break or silently vanish.
   - **Missing from `ERRORS.md`**: `tools/error_index.py` does not see the
     sites because they pass the named constants `E_DEFASSIGN_USE` /
     `E_DEFASSIGN_RMW` instead of a literal, so the generated index (162
     codes) is silently incomplete — the same defect class the index gate
     was built to prevent.

### Not disciplines (verified, for the record)

- **Match exhaustiveness**: `pfront_exhaust.c3` emits warnings only
  (W4011/W4013); a non-exhaustive match compiles.
- **Immutability**: assignment to a non-`mut` binding is advisory E3008
  ("Pride allows this; `let mut` documents the intent"). `let`-by-default
  is intent annotation, not a refusal — the programmer writes `mut` and
  proceeds.
- **`=` vs `==`**: advisory E3110.
- **Type mismatches generally**: warnings (W3100–W3105, W3112), promoted
  only under `--strict-types` or the programmer's own `@int(...)`.
- **Privacy**: opt-in via `--strict-vis`.
- **No borrow/escape checker exists or is planned** (THEORY.md §0; the
  roadmap item is withdrawn).
- **Nothing requires `unsafe`** to be useful: `unsafe` exists only as the
  wrapper for the programmer's own `ub!` claims. No operation is gated
  behind it.
- **No inserted runtime checks** were found in the front end: the
  "index provably in range → elide the bounds check" row of the THEORY.md
  table describes optimizer facts; the front end inserts no bounds or null
  traps (AIR-level behaviour is Phase 5 recon, not audited here).

## Contradictions the hunt turned up (docs vs verified behaviour)

| Claim | Where | Reality |
|---|---|---|
| E3290 "is now an error in the default build" | `docs/pfront/THEORY.md` §7, Effect rows | Warning by default: `theory_refusal_code(3290)` gates it, and fixture 105 is in `SOVEREIGN` asserting rc 1 / 0 errors. The `(exits 2 under --refuse)` part of the same paragraph is correct. **Fixed in this commit.** |
| E4243 "Rejected by default (Phase 2)" | `pfront/theory_stratified.c3` comment | Refusal-gated (warning default; fixture 106 in `SOVEREIGN`). Comment fix deferred to the next code-touching commit so it lands with a compiled build. |
| 162 codes "complete" | `docs/reference/ERRORS.md` | E3060/E3061 exist and can fire but are absent (constant-named sites are invisible to `tools/error_index.py`). Generator fix deferred to a code-touching commit. |

## Bottom line

The default build's refusals split cleanly: everything except three codes
is forced (no computable meaning, ambiguous declaration, or non-terminating
compile) or metaprogramming whose generated program cannot run. The three
policy refusals are E3230 (mark hidden UB — defensible as honesty about the
programmer's own claim), E3705 (structural-row field miss — the one static
type mismatch refusing by default, contradicts §7's own table for the
nominal twin), and E3060/E3061 (definite assignment — a real discipline,
currently also untested and unindexed). Per the mandate nothing was
re-verdicted; each carries the decision note above.

## Resolution (owner directive, same day: "fix those which contradict pride's goals")

Applied, all verified against the built compiler:

- **E3705 demoted to the gate** (`theory_refusal_code`). Default build:
  warning; `--refuse` and `--strict-types` still reject (fixture 145
  keeps its EXPECT=1 and STRICT=1 rows and joins SOVEREIGN, where it
  measures rc 1 / 0 errors — and its AIR 4 lowering now succeeds, since
  the default run no longer refuses the emit). §7's table row corrected.
- **E3060/E3061 demoted to the gate.** Default build: warnings;
  `--refuse` rejects. New fixture `170_defassign` (one E3060, one E3061)
  pins both verdicts and joins SOVEREIGN. The audit's default run first
  exposed an AIR 4 emit-side gap — the emitter refused the
  declared-uninitialised binding, pushing the run to exit 3, outside the
  harness contract — and that gap is closed, not worked around: AIR 4 now
  lowers `let mut name : T` at the zero of the annotated type, the
  reading `N_EXPR_POISON` already documents for an undefined value, and
  the independent AIR4 checker accepts the artifact (fixture 170's
  default run is rc 1).
- **The diagnostic index now sees named code constants**
  (`tools/error_index.py` resolves `E_DEFASSIGN_USE`-style spellings and
  module-qualified ones, two-pass over the tree): 162 → 167 codes,
  including E3060/E3061/E3705. The defassign sites call the bag directly
  with their literal codes (the runtime-code wrapper `DefAssign.err` had
  no second user and is gone). Known remaining gap, recorded not fixed:
  wrapper-call sites with numeric literals (`Parser.err(1010, ...)`,
  `p.err(1220, ...)`) are still invisible to the generator.
- **E3230 kept as is.** It disciplines the programmer's own UB *claim*
  (say where it hides); a whole-path `ub!` needs no wrapper, and no
  operation is gated behind `unsafe`. Sovereignty-consistent by the code's
  own argument.
- Stale claims fixed: `theory_stratified.c3`'s "Rejected by default"
  comment now states the refusal-gated truth; THEORY.md §7's E3290 and
  E3705 rows state the gated verdicts.
- baselines pfront 360 → 361 (fixture 170). No verdict beyond the three
  codes moved; nothing else in the inventory changed behaviour.
