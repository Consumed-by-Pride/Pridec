# Pride: the programmer owns the front end

**Owner direction and engineering review · 2026-12-13 · For the orchestrator, reviewers and workers**

> **Historical (2026-12-13, before the backend retirement).** This is the owner's
> direction and review of the tree as it stood then. The `pear_ir/air_*.c3` files
> and `tools/air/airtool.c3` it links to went away with the AIR 3.1 backend (see
> `docs/dev/ALPHA_ROADMAP.md`); those links are the record, not a map.

A programmer should be able to write an ordinary `.pie` file without studying compiler theory. Another programmer should be able to use Pride to change what a program means, how it is checked, how it is transformed and how it becomes `.air`. Neither should have to fork Pfront or write a machine-code generator.

**The test of this vision is what a programmer can change from Pride without asking us to change C3.**

If you are assigning work, read [the decisions](#1-what-the-owner-has-decided) and [the proposed queue](#8-proposed-queue-for-the-orchestrator). If you are reviewing a capability claim, read [the evidence](#4-what-the-compiler-actually-does) and [the probes](#6-reproduce-the-findings). If you are discussing language design with the owner, start with [the open questions](#9-questions-for-the-owner-not-decisions-for-a-worker).

This document separates **owner direction** (§1), **engineering interpretation** (§§2–3), **dated observations** (§§4–6) and **recommendations** (§§7–9). Only text attributed as a quotation is verbatim. The examples and proposed tests do not reserve syntax, authorize a rewrite or settle future plans.

## 1. What the owner has decided

> “The genuinely most complex language of all time which works better than any other language if you could use it”

> “my real goal isnt just the theories. its just a layer which makes it easier”

> “i want the programmer to follow no discipline. he will create his own.”

> “i want pride to give the programmer full access to the underlying pfront stage which emits .air (anything lower would be auto handled)”

Read these together. A longer feature list cannot compensate for denying the programmer control. A sophisticated analysis earns its place by making something expressible, understandable, faster, easier to implement or easier to check. The ability to invent a discipline matters just as much as the ability to ignore one.

| Decision | Consequence for an agent today |
|---|---|
| **Pfront and AIR first.** Perfect the front end and emitter before writing backend code. | Work through AIR construction, target-independent transformation, serialization and verification. No C emitter, LLVM adapter, MLIR integration, native generator or runtime project now. A missing executable is not permission to change phase. |
| **The programmer chooses the discipline.** | Do not introduce a compulsory borrow checker, lifetime notation, exclusivity regime or an equivalent restriction under a different name. Do not remove useful alias analysis merely because Rust also reasons about aliases. |
| **Pfront itself is programmable.** | Inspection, construction, transformation, extension and replacement are different capabilities. Exposing reports alone does not meet the goal. The programmer may ultimately take over the pipeline through AIR emission. |
| **IRDL, PGN and unrestricted multi-stage programming are central.** | Treat user-defined semantics and user-defined compilation as product features, not special cases added to demonstrations. Do not turn today's evaluator limits into permanent language rules. |
| **Beat Rust.** | Rust is a competitor, not the template. Demonstrate advantages with comparable workloads, stated guarantees and measured costs. Popularity is not an argument for importing a restriction. |
| **Downstream work should be automatic.** | A new source abstraction must not require its author to learn LLVM, modify a backend or negotiate private side channels into Pfront. |

**For conflicting instructions:** the current scope above supersedes earlier suggestions to start a C backend immediately. Preserve the owner's original words; distinguish them from commentary added by other authors. A historical implementation, stale quick start, command-line help string or open PR is not a mandate. Bring contradictions to the orchestrator rather than choosing whichever document makes a task easiest.

### Later, explicitly not this campaign

The owner's first preference for bootstrapping is Pride-owned AIR optimizations followed by systematic lowering to textual LLVM IR (`.ll`) and LLVM. The second is MLIR, attractive for extensible dialects and transformations but with open compilation-time and complexity costs. C is not the preferred direction. These are preferences, not a request to build three competing paths.

After one bootstrap route is perfected, the intended next major implementation is a native backend **written in Pride**, followed by gradual self-hosting of Pfront and the rest. The long-term aim is toolchain independence. Keep the language's meaning independent of a temporary implementation. Do not build a speculative backend abstraction today to anticipate that transition. The owner decides when the phase changes.

## 2. What it means to own the front end

Consider two modules in one project. The first author wants manual memory management, ordinary mutable aliases and precise reports about actual mistakes. The second wants a local discipline that forbids two mutable aliases even if this particular program happens to use them safely. A third author might package a borrowing discipline as a library. Pride should let them disagree. **The compiler team should not have to pick one winner for every program.**

Now consider a programmer implementing a dimension-aware array dialect. They want to define an operation, infer its result shape, explain an invalid composition at the caller's source span, specialize a known shape and lower the remaining computation into ordinary AIR. Another team may use an incompatible array notation. Installing one should not silently change the other. The author should not need a C3 patch per opcode, a special flag per diagnostic, or a backend change per dialect.

That example requires authority at several distinct points:

| Capability | A convincing demonstration in `.pie` | What would not establish it |
|---|---|---|
| Inspect | Ask for the resolved declaration, inferred information and provenance of a particular expression in the compilation in progress. | Parsing a CLI dump or constructing an unrelated AST arena. |
| Construct | Generate a binding and a reference to that binding; preserve their identity under shadowing. | Concatenating source text without a binding test. |
| Transform | Replace a selected subtree, rerun dependent analyses and show the change in the resulting AIR. | A rewrite counter or an unchanged snapshot. |
| Extend | Introduce an operation with its own validation, diagnostics and lowering from a reusable module. | Registering a name that still needs a compiler case. |
| Replace | Substitute a policy or pass for a chosen scope; show the default did not run there and still runs elsewhere. | A global switch that simply disables the default. |
| Take over | Select an alternative sequence of stages, or construct a valid AIR module directly, without rebuilding Pfront. | Editing the C3 driver, hand-editing its output file or bypassing verification. |

These are dimensions, not mandatory implementation layers. A programmer may want to replace only one diagnostic policy. They should not have to rewrite the parser to do so. At the other extreme, an alternative front end for another language should be possible without pretending that language is merely new spelling for Pride's defaults.

### Why the theory matters

Pride's sequent-calculus foundation gives producers, consumers and cuts a common representation. The practical question is whether a user can *work with* those structures: examine a continuation, define a transformation and see that the intended binding and evaluation order survive. The same applies to effects, semantic subtyping, recursive types, pattern compilation and proofs. An internal proof engine may be valuable today. Making it available as a tool for a programmer's own language is a distinct deliverable.

### Unrestricted MSP is more than a bigger constant folder

A useful end-to-end demonstration would have a Pride program inspect a declaration, generate a transformation, apply that transformation at a later stage and leave a residual program whose AIR depends on the generated decision. Change the declaration, and the residual program must change. A hardcoded answer, a count of quotes or a closure that simply delays execution does not demonstrate this.

Unrestricted expressive power does not imply infinite physical resources. A user may deliberately spend minutes specializing a program. A build service may need cancellation and budgets. Report **invalid under the selected semantics**, **unsupported in this compiler**, **budget exhausted** and **intentionally residual** as different outcomes. Do not silently truncate an expansion or treat a fuel limit as a theorem. Measure ordinary `.pie` compilation separately from deliberately expensive metaprograms.

## 3. The boundary that makes this freedom useful

```text
Programmer chooses a front end, or uses Pride's defaults
   syntax and binding → semantics and policy → staging and transformations
   → user-defined or default lowering → AIR construction
                                      │
                      self-contained .air contract
                                      │
              everything downstream handled automatically
```

The arrows describe responsibilities, not an immutable schedule. If a custom pipeline needs different steps, the contract is at the output. Requiring it to run every default pass first would defeat replacement.

**Three kinds of statement must stay distinct:**

1. **Meaning:** what the operation does, including evaluation order, binding, effects and control transfers. Lower it to defined constructs or supply a specified representation. Do not silently substitute zero, a no-op or a convenient unrelated primitive.
2. **Policy:** what a programmer chooses to prohibit or warn about. Name the responsible policy and scope. A library's preference is not automatically a law of Pride.
3. **Evidence:** what is proven about this exact program, what is assumed and what is unknown. A programmer can request an unchecked operation without having proved it safe. A failed proof is not a proof of failure, and silence is not a safety guarantee.

For example, a transformation that replaces a literal array index with a dynamic expression cannot blindly retain the literal's bounds certificate. It must invalidate, recompute or explicitly reclassify dependent claims. A proof attached to an inner access cannot justify an outer one. A count of post-test loops may be a useful summary, but it does not identify the loops. Choose the representation according to the question a consumer needs to answer.

The programmer may redefine arithmetic for their own dialect. A custom saturating add and an ordinary add may have identical surface syntax; they must not become indistinguishable in AIR where they differ in meaning. **Full control before the boundary is compatible with precise meaning at the boundary.** Invalid experimental IR may be worth inspecting; it must not be published as a successful contract artifact.

Compiler control and host-machine permissions are separate design decisions. The ability to replace the checker need not imply that every imported dependency can read the developer's files or change unrelated builds. The owner has not specified a permissions model here.

## 4. What the compiler actually does

### Scope of the review

Two snapshots were examined, not one imaginary merged repository:

- **M** — [`f6d89a2`](https://github.com/Consumed-by-Pride/Pridec/tree/f6d89a24513477a760684be55d19379909412e39), `main` at review time.
- **D** — [`fd54b77`](https://github.com/Consumed-by-Pride/Pridec/tree/fd54b7743f384b3e78cbd78b98c40671650fc4e7), the orchestrator's development history after Round 01. This includes work later than the advisor's starting snapshot. **D-only findings are not claims about M.**

I traced the driver, parser, resolver, theory pipeline, staging evaluator, dialect elaborator, rewrite sites, pattern-tree builder, resource gate, AIR emission paths, reader, validators, pass driver, relevant library surfaces and fixtures. This is a targeted source and behavior review, not a line-by-line certification of every theory or of the whole language. The tests below are front-end tests; no Pride executable was generated or run.

**Verdict:** a `.pie` author can already change real emitted computation in some cases. I did not find a general Pride-level interface to acquire the current compilation, replace the driver schedule, substitute arbitrary semantic passes or build and publish the active AIR module. That is the largest gap between the product described above and the implementation inspected here.

### 4.1 Who drives compilation?

In [`pfront_main.c3`](pfront/pfront_main.c3) the C3 driver loads modules, calls `resolve_all`, invokes analyses on `entry.ast`, runs `TheoryPipeline.run`, finalizes qualifiers after later transformations and dispatches emission. [`theory_check.c3`](pfront/theory_check.c3) selects and orders specific analyses and transformations. The driver also calls `DialectTable.elaborate` when the optional theory pipeline is unavailable. Disabling analyses is not the same as giving users their own pipeline.

The entry tree and the collection of loaded roots are not interchangeable. The driver passes multiple roots to the emitters. Seeing `resolve_all()` or a whole-program output file does not establish that every module received equivalent semantic transformations. The imported dialect probe in §6 exposes a concrete difference.

The lexer, parser and [`pfront_ext.c3`](pfront/pfront_ext.c3) recognize a rich language, including `macro`, `rewrite`, `pgen` and `irdl`. Recognizing a metaprogramming declaration establishes that the parser can represent it, not that a source module can replace the parser. Similarly, the D-side [obligation system](https://github.com/Consumed-by-Pride/Pridec/blob/fd54b7743f384b3e78cbd78b98c40671650fc4e7/pfront/pfront_obligation.c3) is useful internal infrastructure; a C3 query function is not evidence of a `.pie` query against the active compilation.

### 4.2 What is already genuinely programmable?

**Scoped rewrites.** [`theory_rwsite.c3`](pfront/theory_rwsite.c3) resolves rewrite values, combines rule sets with `++`, applies them at selected pipeline sites and distinguishes a single application from a fixed point. `RwSites.apply` can also search an e-graph for a fixed-point site. In [`79_trs_scoped.pie`](tests/pfront/79_trs_scoped.pie) the selected zero becomes one while another function's zero stays zero. Both values were visible in low AIR. This is a strong example of programmer choice with a control case.

**IRDL.** [`theory_irdl.c3`](pfront/theory_irdl.c3) registers dialects and lowerings, validates uses, matches operands and guards, instantiates templates and recursively lowers results. It checks template forms and possible operand duplication or reordering. `MAX_RULES_PER_OP = 8`, depth limits and fuel show that this is a bounded mechanism. Changing one rule in Pride changed `add` to `sub` in low AIR without touching C3. That is meaningful semantic control, not yet an arbitrary pass API.

**PGN / `pgen` / PGL.** The owner uses “PGN”; the parser spells a declaration `pgen` and several implementation files call the decision-tree machinery PGL. This review does not assume those names specify the same complete future feature. `TheoryPipeline.build_pgen_trees` invokes `PgenCompiler.build_from_clauses` and redundancy reporting. [`theory_trs.c3`](pfront/theory_trs.c3) explicitly excludes `p.aux == 2` from ordinary rewrite blocks. Do not infer that a `pgen` declaration is automatically applied like a scoped rewrite. [`55_pgen_rule_shapes.pie`](tests/grown/regress/55_pgen_rule_shapes.pie) tests rule shapes; its `main` returns a literal 41 independently of the rules. Removing the declarations left the same low body in D. This is not evidence against every use of pattern compilation. It means this particular fixture cannot establish application semantics.

### 4.3 Staging, reflection and the library boundary

[`theory_msp.c3`](pfront/theory_msp.c3) tracks stage scopes, quotations and cross-stage use. `MSP_MAX_STAGE` is 64. `rewrite_open_code` has an implementation; I found no call to it elsewhere in Pfront in the inspected snapshots. [`theory_stage.c3`](pfront/theory_stage.c3) distinguishes residual code from quoted values. `ComptimeRunner.run` forces selected expressions and reports E3280 when they cannot be evaluated. D additionally handles a subset of function calls, including a single-clause static example; its evaluator limits include 64 nested calls and 32 arguments. These limits describe an implementation, not the language's ambition.

There are several meanings of “code” here. [`air_lower.c3`](pfront/pear_ir/air_lower.c3) represents surviving staging operators through `msp_expr`; [`air_low.c3`](pfront/pear_ir/air_low.c3) can represent a quotation as a delayed computation and splice/eval as a closure call. On D, `let q = quote 4i64` followed by `eval q` produced a closure with `fn` and `env` and an indirect call in low AIR. That is not a demonstration of an editable, resolved AST made available to a metaprogram.

Look past library names:

- [`stdlib/pride.pie`](stdlib/pride.pie) forwards `stage_level` and `is_comptime` to [`pride/msp.pie`](stdlib/pride/msp.pie). The latter's `msp_stage_level()` literally returns `0i64`; `msp_is_comptime()` tests whether it is positive. The `AstQuote` constructor stores a caller-provided ID and pointer. I found no corresponding live-stage intrinsic in the paths reviewed. This source is not evidence that a program can query its current compiler stage.
- [`stdlib/ast.pie`](stdlib/ast.pie) provides an arena; [`reflect.pie`](stdlib/reflect.pie) describes runtime types; [`pride/irdl.pie`](stdlib/pride/irdl.pie) builds schema values. [`ir.pie`](stdlib/ir.pie) and [`opt.pie`](stdlib/opt.pie) expose library SSA structures and operations. Useful data structures are not by themselves access to the active `PNode`, `DialectTable` or `AirModule`.

**Missing proof:** a Pride program reads a fact it did not supply, changes the active compilation using that fact and demonstrably changes emitted AIR. A library self-clean count cannot answer that question.

### 4.4 AIR, analyses and the limits of the gates

> **Rung 14 status (2026-12-15):** the emission flags in this table are
> retired. `pfrontc` writes AIR 4.0 to `FILE.air` by default through
> `air4_emit.c3`; `--emit-air`, `--emit-air-low`, `--emit-air-pretty`,
> `--air-audit` and `--air-roundtrip` now exit 2 with a removal message, and
> the 3.1 writer/reader stack plus `airtool` live under `legacy/`. The table
> stays as the record of what those paths proved while they existed.

| Path | What to inspect | What not to infer |
|---|---|---|
| `--emit-air` | [`air.c3`](pfront/pear_ir/air.c3) `emit_air_program`, whole-program lowering, fact screening, canonical writer | That the low-profile path ran. |
| `--emit-air-low` | `air_low.c3` `emit_low_program`, entry-reachable lowering to `.low.air` | That this was obtained by reading the previous `.air` file. The driver supplies AST roots separately. |
| `airtool verify` | [`air_verify.c3`](pfront/pear_ir/air_verify.c3), general validity checks | That every low type or semantic property was checked. |
| `airtool verify-low` | [`air_vlow.c3`](pfront/pear_ir/air_vlow.c3), low-profile walk | That all general attribute checks ran. |
| `airtool roundtrip` | [`airtool.c3`](tools/air/airtool.c3), read/write/read and structural digests | That source meaning was preserved, or that every mismatch necessarily comes from the printer. |
| `airtool opt` | [`air_pass.c3`](pfront/pear_ir/air_pass.c3), `pass_index` and `run_one` dispatch `nop` and `fold` | That users can register new Pride passes, or that Pfront has only two analyses. |

The writer identified AIR 3.1 and AIR 3.1 low. Treat CLI help and older format discussions as clues, not authority over what was actually emitted. The open question in that sentence is now settled by the owner: AIR 4.0 (`air4_emit.c3`, `FILE.air`) is the exclusive external interface; the 3.1 profiles are legacy.

D's bounds work illustrates a good pattern. [`bounds_proven_valid`](https://github.com/Consumed-by-Pride/Pridec/blob/fd54b7743f384b3e78cbd78b98c40671650fc4e7/pfront/pear_ir/air_util.c3) checks a narrow literal index claim on the individual array GEP. Both validators check it. The [bounds suite](https://github.com/Consumed-by-Pride/Pridec/blob/fd54b7743f384b3e78cbd78b98c40671650fc4e7/tests/air/bounds/run.sh) distinguishes checked, proven, nested, loop and explicitly unchecked cases. It passed in the D compatibility build. This is not a general dynamic range proof. Conversely, D's `attr posttest N` records a count per definition, not loop identity. Its zero-count negative fixture failed `verify` but passed `verify-low` in the same build. Report which checker was run.

## 5. Findings that should affect the next review

### A. A refusal can still publish AIR (D only; highest priority)

In D's [`compile_one`](https://github.com/Consumed-by-Pride/Pridec/blob/fd54b7743f384b3e78cbd78b98c40671650fc4e7/pfront/pfront_main.c3#L816), the driver computes `emit_ok` from the current error count, then calls the writers. The final `tg.promote()` is [later](https://github.com/Consumed-by-Pride/Pridec/blob/fd54b7743f384b3e78cbd78b98c40671650fc4e7/pfront/pfront_main.c3#L1005). Attaching a gate earlier is not the same as applying its verdict.

With no old output present, the D double-free probe **returned 2, diagnosed E4160 and left newly written AIR**. This happened with each emission flag separately and with both together. The low file passed both validators. M reported W4160 and returned 1, a warning outcome, not this contradiction. A verifier cannot decide whether the front end meant to refuse the source.

**Recommendation:** settle all relevant policy decisions before publishing contract artifacts. Cover clean directories and stale files, both flags alone and together, normal and quiet modes, and a warning-only control. Keep diagnostic inspection possible. Test exit code, diagnostic identity, counts and artifact presence together. Do not solve this by weakening a gate.

### B. A working dialect stops working across a module boundary (M and D)

The single-file `GpuD.gadd` rule changes low AIR. Put the exact declaration, rule and function in an imported module and call it from the entry module: low lowering reports `not lowered yet (method call): method` in `f`. The whole-program form retained a `GpuD` field call. Replacing just the use with `x + y` in the imported function succeeds. This isolates more than “imports are broken.” The entry-only elaboration path is a lead, not a proven complete root cause.

**Recommendation:** test module-local rules in imported code before promising reusable dialect libraries. Then decide separately how a module *exports* rules. Do not put all dialects into a process-global table: two libraries can legitimately reuse a spelling. Test isolation, import order, a shared dependency and absence of double elaboration.

### C. A round-trip mismatch is not necessarily a serialization bug (M and D)

For the single-file dialect and scoped rewrite probes, `airtool verify` reported zero violations on whole-program `.air`, yet `roundtrip` reported `STRUCTURE differs`. Their low outputs round-tripped. The round-trip path validates facts on `mod2` before hashing, without the same explicit call on `mod`. [`air_facts.c3`](pfront/pear_ir/air_facts.c3) can change qualifiers and fact state.

In a separate **diagnostic-only D build**, additionally calling `air_facts::validate_module(&mod)` before hashing made both whole-program comparisons equal. This implicates asymmetric validation for these examples. It does not prove there is no lost field, explain other fixtures or justify normalizing away a discrepancy. No checker was changed in the PR.

**Recommendation:** check raw read/write fidelity and fact revalidation as distinct properties. Report the first differing declaration/field and whether validation changed it. Include a deliberately altered claim that must still be detected. A green normalized digest alone is insufficient.

### D. Some resource policy is embedded as a proof (D; design review required)

[`theory_linearity.c3`](pfront/theory_linearity.c3) tracks allocation identities and aliases; that is not by itself a Rust-style borrow checker. Keep separate the analysis and the rule deciding how to act on it. D's [`theory_gate.c3`](https://github.com/Consumed-by-Pride/Pridec/blob/fd54b7743f384b3e78cbd78b98c40671650fc4e7/pfront/theory_gate.c3) makes ordinary leak promotion depend on `--deny-leaks` but promotes 4166 (overwrite) unconditionally when it is a warning. The producer describes the lost handle as a leak and its condition includes `R_MAYBE_FREED` as well as `R_LIVE`.

This is a **source-level policy question**, not a demonstrated false positive. What distinguishes an overwrite from an ordinary leak under Pride's semantics? What is certain on each path? Ask for the rule and a counterexample before calling it undefined behavior. Exercise a remaining alias, a last handle, a conditional free and an intentional leak. Do not silently change stable diagnostics or remove existing analyses in the name of freedom.

## 6. Reproduce the findings

> These probes date from the AIR 3.1 era and use flags retired at rung 14b
> (`--emit-air`, `--emit-air-low`, `airtool`). They are kept as the record of
> how each finding was obtained. Re-running them verbatim now exits 2 at the
> flag; the live equivalents are default emission plus `AIR/build/air4 check`.

**Evidence limits.** The supported C3 0.8.x binary was unavailable here. These observations used disposable copies, not a supported-toolchain release run. I used npm `@c3-lang/c3c-linux-x64` 0.6.2 and the repository's [`scripts/c3c-062-shim.py`](scripts/c3c-062-shim.py) on each copy. Additional compatibility edits in those copies: pointer `*::size` → `*.sizeof` and `(sz)` → `(usz)` in `pear_ir`, and removal of the three statements after the exhaustive switch at D's shimmed `pfront_obligation.c3:983–985`, which 0.6.2 rejected as unreachable. `pfrontc` was built from the shimmed front-end sources; the separate tool used those sources excluding `pfront_main.c3` plus `tools/air/airtool.c3`. No compatibility edits belong in the production tree. Recheck on the project's normal toolchain before accepting fixes.

| Observation | M | D |
|---|---:|---:|
| `bash tests/pfront/run.sh` | 187 pass, 0 fail | 191 pass, 0 fail |
| Same suite's stdlib self-clean | 261/261 | 261/261 |
| `28_stage_escape` / `29_splice_stage0` | E3202 / E3201 | E3202 / E3201 |
| `32_irdl_dialect` without a rule | E3412 | E3412 |
| `33_comptime_let` whole AIR | literal 12 | literal 12 |
| `comptime plus(35i64)` below | E3280 | low AIR literal 42 |
| `comptime msp.msp_stage_level()` with `use pride.msp` | E3280 | E3280 |

The last row alone does not identify why an imported call failed. The constant implementation is a separate source observation. The regression counts refer to different revisions of the suite. They measure neither runtime correctness nor the percentage of the owner's vision implemented.

### Focused probes for the orchestrator

Run from the relevant checkout with freshly built `./pfrontc` and `./tmp/airtool`. These Bash snippets share a scratch directory. Run them without `set -e` because some invocations intentionally expose failures. Inspect the diagnostics, not just file existence.

```bash
mkdir -p tmp
w=$(mktemp -d tmp/direction.XXXXXX)
cat > "$w/custom.pie" <<'PIE'
dialect GpuD
  opcode gadd : i64

irdl
  GpuD.gadd [a, b] ↦ a + b

fn f : (i64, i64) -> i64
  | (x, y) -> GpuD.gadd(x, y)

fn main : () -> i64
  | () -> f(20i64, 22i64)
PIE
sed 's/a + b/a - b/' "$w/custom.pie" > "$w/sub.pie"
cp tests/pfront/79_trs_scoped.pie "$w/scoped.pie"
for name in custom sub scoped; do
  ./pfrontc "$w/$name.pie" --emit-air --emit-air-low --plain
  ./tmp/airtool verify "$w/$name.air"
  ./tmp/airtool roundtrip "$w/$name.air"
  for cmd in verify verify-low roundtrip; do
    ./tmp/airtool "$cmd" "$w/$name.low.air"
  done
done
diff -u "$w/custom.low.air" "$w/sub.low.air"  # expect add vs sub, apart from path
grep -E 'let a =|def zero| = 0 : i64' "$w/scoped.low.air"
```

The addition also survived independent `--no-opt` and `--no-theory` runs. That distinction matters: a dialect's meaning should not depend on the optimizer being enabled.

```bash
mkdir "$w/cross"
{ echo 'mod helper'; sed '/^fn main/,$d' "$w/custom.pie"; } > "$w/cross/helper.pie"
cat > "$w/cross/main.pie" <<'PIE'
use helper
fn main : () -> i64
  | () -> helper.f(20i64, 22i64)
PIE
./pfrontc "$w/cross/main.pie" -I "$w/cross" --emit-air --emit-air-low --plain
echo "imported dialect status: $?"
grep -n 'field gadd' "$w/cross/main.air"
sed -i 's/GpuD.gadd(x, y)/x + y/' "$w/cross/helper.pie"
./pfrontc "$w/cross/main.pie" -I "$w/cross" --emit-air-low --plain
echo "direct addition control: $?"
```

```bash
cat > "$w/function.pie" <<'PIE'
fn plus : i64 -> i64
  | x -> x + 7i64
fn main : () -> i64
  | () -> comptime plus(35i64)
PIE
./pfrontc "$w/function.pie" --emit-air-low --plain
if test -f "$w/function.low.air"; then grep '42 : i64' "$w/function.low.air"; fi

cat > "$w/refusal.pie" <<'PIE'
fn main : () -> () ! [Alloc]
  | () ->
      let p : *u8 = alloc [u8; 8]
      free p
      free p
PIE
for flags in '--emit-air' '--emit-air-low' '--emit-air --emit-air-low'; do
  rm -f "$w/refusal.air" "$w/refusal.low.air"
  ./pfrontc "$w/refusal.pie" $flags --plain
  echo "$flags status: $?"
  find "$w" -maxdepth 1 -name 'refusal*.air' -print
done
```

**Acceptance for a refusal:** after the compiler returns an error for this source, the last `find` should print nothing for the requested outputs. On D it printed fresh artifacts. Confirm the behavior before fixing it; a later revision may already differ.

## 7. How to review a claim of progress

Ask the author to finish this sentence: **“Without changing C3, a programmer can now ___; changing ___ in their `.pie` file changes ___, while ___ stays unchanged.”** For an internal repair, identify the user-visible failure it fixes instead. Not every bug fix needs a new public API.

| Claim | Minimum useful evidence |
|---|---|
| “The language supports this construct” | A valid case, a near miss, and the resulting semantics in the relevant profile. Parser success alone earns a parser claim. |
| “A programmer controls this pass” | Two source-selected behaviors, an unaffected scope and evidence the replaced pass did not also run. |
| “This proof survives lowering” | The exact affected operation, a similar unproven neighbor and a forged claim that the appropriate validator rejects. |
| “This extension composes” | A second author imports it, an unrelated module stays unchanged, and conflicts have deterministic behavior. |
| “The optimizer made it better” | A real before/after difference, preserved effects and a measured cost or a smaller residual program. No runtime speed claim from instruction counts alone. |
| “Pride beats Rust here” | Equivalent problem, equivalent guarantees and inputs, reproducible tool versions and a named metric. A compile-time comparison must state where each compiler stopped. |

Until there is a backend, compare front-end behavior honestly. For example, can programmers express disjoint updates without restructuring their abstraction? Can a user supply a local rule that recognizes a fact the default analysis missed? Does the diagnostic identify the offending operation and the policy that rejected it? Measure clean and incremental work separately if both exist. Do not claim memory safety by accepting more programs, or runtime superiority from verified AIR.

## 8. Proposed queue for the orchestrator

These are recommendations for discussion, **not parallel assignments**. Reconcile with active work before dispatching. No line-count target, no new compulsory language syntax and no backend implementation are implied.

1. **Protect publication.** Reproduce §5A on the integration revision and normal toolchain. One owner for `compile_one` and the refusal matrix. Assert no successful-looking artifacts on error.
2. **Make the evidence reliable.** Independently isolate §5C. Keep raw fidelity distinct from fact screening. Do not regenerate fixtures to hide the discrepancy.
3. **Make one user-defined operation portable across modules.** Fix or explain §5B; require a direct-expression control and tests for unrelated modules. Coordinate with the driver owner before editing the same code.
4. **Demonstrate the first live compiler query from Pride.** Choose one fact that cannot be faked by a constant or caller-supplied object. A real stage query in two contexts is a candidate. Trace the producer, how a `.pie` program obtains it and exactly where the result changes the emitted program.
5. **Demonstrate one replaceable decision.** Pick a small default transformation or diagnostic policy. A user module substitutes its own behavior in one scope and leaves another untouched. A trace should identify the responsible pass, its inputs and what it invalidated. Agree on the interface with the owner first.
6. **Combine the mechanisms.** Use a reusable dialect, a generated rule and a scoped policy in the same small program. Change one author-controlled decision and predict the AIR delta. Include an invalid case that points back to the author's original source. Only then generalize the interface.

For each unit: pin the parent revision, list owned functions and shared contracts, show the failing control before the fix, report the same command after, and run the relevant regression gates. A change to a shared representation needs producer, reader, writer, verifier and negative-test review as applicable. Review intersecting function sets together, even if Git merges them cleanly. Keep baseline changes separate and centrally reviewed.

**Proposed phase-exit discussion:** can users inspect, generate, transform, extend, replace and take over through AIR in real multi-module programs? Do the supported constructs compose? Do both output paths have stated semantics and honest refusals? Is every retained claim valid for the final transformed program? Is the cost of ordinary compilation measured separately from optional metaprogramming? What remains unsupported, and has the owner accepted that boundary? No single test count or agent can declare the phase over.

## 9. Questions for the owner, not decisions for a worker

1. **First demonstration of takeover:** would you rather see a replacement checker, an alternative parser for one module, or direct AIR construction from Pride first? Each proves a different kind of authority.
2. **Scope and conflicts:** when two imported extensions disagree, who chooses precedence? Should importing a library ever change the importing module's compilation policy without an explicit selection?
3. **PGN:** which examples define the intended relationship between pattern generation, `pgen` clauses, PGL decision trees and explicit rewrite values? What should survive into AIR and what should disappear after elaboration?
4. **Staging:** what must a stage be able to observe and change about its enclosing compilation? How should generated names, intentional capture and source provenance behave across stages?
5. **Default policy:** which findings are errors under the default semantics, which are optional disciplines, and what should an unresolved proof mean for an ordinary program? In particular, resolve the overwrite/leak distinction before extending the gate.
6. **AIR handoff:** which invariants are common to both profiles? Does a custom front end owe one profile, both, or a defined conversion? What should a programmer be able to inspect when a custom pipeline fails validation?

The orchestrator can bring these questions to the owner one at a time with a concrete example and a proposed test. Do not fill gaps in the owner's plans with assumptions from other languages.

**The goal is a strong default language whose authors do not have a monopoly on language design.** A programmer who likes Pride's defaults should get a fast, coherent compiler. One who disagrees should have the tools to build something else and still hand the result to the same automatic machinery below AIR.
