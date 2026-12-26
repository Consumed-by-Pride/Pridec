# Pfront capabilities to map during AIR 4.0 migration

This is an investigation list, not a request to add every source construct to AIR 4.0. A feature is a real AIR requirement only after an example establishes that the checked AIR 4 language cannot express its meaning. Existing source tests show Pfront can understand the construct; they do not prove that AIR must preserve the same surface form.

| Pfront feature family | Existing source regression | Migration question / next test |
|---|---|---|
| Integer widths and arithmetic | `tests/pfront/114_width128.pie`, `tests/pfront/130_float_literal_adapts.pie` | Map supported integer widths, signed/unsigned operations, overflow policy, and conversions. AIR 4's current kernel lists `add`, `sub`, `mul`, `eq`, and `ult`; test each exact source operation against the AIR 4 verifier and semantics before advertising support. |
| Branches, loops, and pattern dispatch | `tests/pfront/128_match_binds_typed.pie`, `tests/pfront/140_for_iterable.pie` | Establish a behavior-preserving mapping of branch/match/loop constructs (including any explicit source annotations) into AIR 4 `if`/`join`/`jump`; test backedges, pattern payload binding, and divergence. |
| Functions, values, closures, and modules | `tests/pfront/112_fn_value_hint.pie`, `tests/pfront/120_lambda_typed.pie`, `tests/pfront/116_generic_instantiation.pie` | Decide when functions can be direct AIR calls and what representation is needed for function values, captures, imports, and monomorphized instances. Preserve module and visibility boundaries. |
| Aggregates and memory | `tests/pfront/119_field_init_and_repeat.pie`, `tests/pfront/135_array_length.pie`, `tests/pfront/139_index_base.pie` | Define layout, address, aliasing, bounds, and lifetime information before mapping records, arrays, slices, pointers, or mutable globals. Do not serialize these as opaque integers. |
| Effects and machine operations | `tests/pfront/123_perform_handle_typed.pie`, `tests/pfront/126_machine_ops_typed.pie` | Specify which observable effects AIR 4 represents and how ordered operations, handlers, syscalls, atomics, volatile access, and inline assembly are preserved. |
| Types, diagnostics, and refusal policy | `tests/pfront/144_air_refusal_not_published.pie` | Keep inference/type errors separate from “valid source, not yet representable”; either outcome must leave no stale or partial AIR 4 artifact. |

## Initial implementation boundary

Pride is untyped by design; the current `./pieparser FILE.pie` command narrowly accepts functions with explicit `u32`/`i32` input/output annotations and recognized bodies using wrapping `+%`, `-%`, `*%`, `==`, `<`, one bounded `if` with a comparison condition and single-value branches, or one direct call to a function in the same source module. These lower to AIR 4 `add`, `sub`, `mul`, `eq`, `ult`, `if`, or `call`. It currently refuses other widths, nested calls, and unsupported body/branch forms; for valid source these are unresolved coverage gaps, not an acceptable final behavior. Signed `i32` less-than is lowered by biasing both operands by `2^31` and using AIR 4 unsigned comparison. Every emitted output is checked by `air4 check`; the corpus gate must reach 100% of clean inputs before this path is considered complete.

## Representation questions from the coverage census (2026-12-17, 270/494)

*Status line (2026-12-17): coverage **306/496, 190 gaps, 0 invalid** after
conversions (`de1fbb1`), pointer v1 (decision 2), and floats (decision 3,
this record) — the table below is the original census snapshot, not a live
count.*

At 270/494 the remaining 224 refused sources split into two groups. This
section records the first: families whose refusal is an **AIR 4 language
decision** (a type or operation the checked language cannot express), not an
emitter bug. Per the policy above, none of these are guessed around — each
needs a spec answer before lowering work starts. Counts are gap instances
(one per source file's first refusal); examples are the refusing sources.

### Needs an AIR 4 decision

| Family | Gaps | Evidence (first refusal) | The decision AIR must make |
|---|---|---|---|
| Pointers & memory | 73 | `ty-ptr`/`ptr` in signatures (`92_ptr_arith.pie`, `88_alloc_free.pie`, `37_deref_pointer_ok.pie`, `93_address_of.pie`); `deref`, `sizeof` expressions | A pointer type (provenance? one `ty-ptr` or per-pointee?), load/store ops, `addr`/`deref`/`sizeof` lowering, alloc/free story. Ties directly to the P1 data-stack runtime (arena pointers into data stacks) and to AIR 3.1, which already has pointers — diff against `docs/specs/AIR.md` before proposing 4.x. |
| First-class function values | 16 | `ty-fn` results/params (`90_cps.pie`, `89_closures.pie`, `65_fn_param_call_clean.pie`), `100_closure_zero_capture.pie` (`fn double : (i64 -> i64)`) | Closure representation (code ptr + env?), indirect-call operation, capture layout; how `lambda` (3 gaps) differs from named fn references. |
| Named aggregates (structs, unions, enums-as-values) | ~45 | `type:Vec2/Opt/Shape/...` in signatures (`94_struct_update.pie`, `63_union_exhaustive_clean.pie`, `91_matching.pie`), `struct-lit` (`25_qualified_struct_lit.pie`), `IntOrBool` union result (`102_semantic_types.pie`) | Layout + tag rules for records/union/enum payloads; whether aggregates are by-value AIR types or lowered to data-stack slots; `struct-lit` and field access. |
| Strings | 14 | `str` results (`60_str_primitive.pie`, `71_irdl_dialect_clean.pie`) | String type (ptr+len? data-stack object?), literals, and which runtime ops exist. |
| Floats | 14 | `f64`/`f32` (`38_shift_float.pie`, `89_transmute.pie`, `x07_meta_attrs.pie`) | Float types + IEEE ops in the kernel (or a soft-float helper library like the existing udiv ladder). |
| Effects | 11 | `perform`/`handle`/`resume` (`26_effects_perform.pie`, `88_handlers.pie`, `53_resume_juxtapose.pie`) | What an effect row means operationally in AIR: signature already parses `! [UB]`; perform/handle lowering needs an answer (delimited continuations? runtime handler stack?). |
| Tuples | ~13 | `(i64, i64)` results/params (`57_mut_tuple_pat.pie`, `x04_clauses_patterns.pie`) | Tuple as a value type (arity, layout) or forced product-of-slots lowering. |
| Arrays & slices | 9 | `ty-array` (`68_rank3_tensor.pie`), `expr:array`, index ops (`135_array_length.pie`) | Array type + length + indexing ops; slice = ptr+len over data stack? |
| Type conversions | 5 | `cast between different AIR 4 types is not yet lowered (the AIR 4 kernel has no conversion operations)` (`40_cast_ok.pie`) | Conversion ops (trunc/ext/bitcast) — currently the kernel is `add sub mul eq ult` only. |

### Not an AIR decision (emitter ladder / permanent)

- **Control-flow depth** (3): `control flow nests too deeply` — `c.braces`
  budget (236) vs deeply nested fuzz/torture sources; raise or restructure.
- **Generic signatures with `forall` inside `type_ann`** (2):
  `x10_graph_compiler.pie` — `fn graph_id : ∀ A . A -> A`; `decl_is_generic`
  only sees `N_DECL_TYPEPARAM` children, and `instantiate_generic` wants a
  full ty-fn. Monomorphization work, not a spec gap.
- **Metaprogramming** (2): `quote` expressions (`s02_metaprog.pie`).
- **Operators/misc** (5): `in-set` operator, `defer`, enum payload patterns,
  plain-`let` restriction, one `i32`/`i64` operand mismatch.
- **Permanent refusals** (3): mixed-width operands (`x01_precedence_matrix.pie`
  chained `a < b < c`, `08`, `137`) — strict first-operand-wins / exact-match
  call typing is frozen behavior, documented in the migration log.
- **Was a crash, now a located refusal** (2026-12-18): `fuzz/grammar/s02_0700.pie`
  (a 700-deep `|>` chain) recursed through `lower_val -> lower_binary ->
  lower_call_args` (a 4 KiB frame per level) and died by SIGSEGV. `lower_val` is
  now a depth-bounded wrapper (`MAX_NEST = 800` in `air4_emit.c3` since
  rung 13 — raised together with the 64 MiB soft stack limit; it was 160
  when this entry was written) around
  `lower_val_inner`, so the same source reports
  `s02_0700.pie:3:2707: AIR 4 lowering: expression nests too deeply for AIR 4`
  and writes no file. The two `s02_*` deep-pipeline fixtures are now in the
  control-flow-depth family below.
- **Nested generic call inference** (fixed 2026-12-17): `id(id(n))` over
  `fn id<T> : T -> T` failed with `value type does not match the AIR 4 operand
  type: have i32 want i64` — `infer_ty` only looked up the callee by its
  schema name, saw the monomorphized `id_i32` was not registered yet, and
  returned `unset`, so the outer instantiation bound `T` to the `i64` default.
  `infer_ty`'s `N_EXPR_CALL` arm now instantiates a generic callee on demand
  (the same `instantiate_generic` path `lower_call_args` uses), so nested
  applications monomorphize to the concrete result type
  (`conformance/cases/42_nested_generic_ok.pie` now lowers and checks).
- **Mixed-width shift counts** (fixed 2026-12-17): `v >> n` with `v : u64`,
  `n : i32` refused with `operands have different AIR 4 widths`; `air_low`
  coerces the count to the value's type, and the AIR 4 helper takes both
  operands at one width. `lower_binary` now emits the explicit conversion
  (`sext`/`zext`/`trunc`, via `emit_conv`) for a shift count, so
  `conformance/cases/137_bitwise_ops.pie` lowers and checks.
  The census after both fixes is **276/495** with 0 PFRONT INFRA rows (was
  270/494 with the crash, 274/495 after the nesting guard).

## Proposed decisions (design records, 2026-12-17)

Per `AIR/specs/extensions.md` these are design records, not file syntax.
Adoption order follows the performance goal (1.3–1.5× vs hand-tuned C++):

1. **Conversions — core ops, first.** `trunc`, `zext`, `sext`, `bitcast`
   are pure and total, so they pass `text.md`'s admission bar directly.
   Signed comparisons (`slt`/`sle`) follow as a dialect whose core fallback
   is the existing bias trick (`sub` + `ult`), per extensions.md.
   **Status: `trunc`/`zext`/`sext` implemented end to end (specs →
   reference core → emitter → fixture) in `de1fbb1`; `bitcast` waits for
   floats (decision 3).
2. **Pointers/memory.** Single opaque `ty-ptr`; `load`/`store`/`addr` as
   command-position ops on the ordered state chain from optimization.md.
   Address spaces: data-stack arena / global / extern (provenance for the
   P1 memory model). Layout types are verifier facts (sizing/alignment
   only), not values. SROA/mem2reg is the pass between the memory world
   and the pure calculus — this resolves the MEMORY_MODEL_V0 interlock
   (aggregates lower to data-stack slots; SROA promotes them to `let`s).
   **Status: v1 implemented end to end (specs → reference core → emitter →
   fixture): `ptr` is an opaque width (ir.hpp `kPtrWidth`), `load` names its
   result type, `store` returns its value operand, `addr` takes a byte
   offset — and, in LAIR only, an optional element scale (`addr base,
   index, scale` = `base + index*scale`, introduced by the optimizer's C4
   fold so an indexed access stops paying a scaling `mul`); the emitter
   scales `p + n` by the pointee (remembered on
   `TyInfo` for unannotated `let q = p`) and lowers `*p`, `p[i]` and
   `*p = v`. Deferred: address spaces, `alloc`/`free` (need runtime
   externs), `ref`, pointer→int casts, field/struct writes through
   pointers (layout facts).
3. **Floats — in-kernel.** `f32`/`f64` types + IEEE ops: pure and total
   under the same admission rule as `add`. `feq`/`flt`/`fle` are IEEE
   (NaN → false); `eq` stays bit-pattern. Soft-float dialect rejected as
   a performance disaster for the speed goal.
   *Landed (2026-12-17):* `type` gains `f32`/`f64`; `decimal` literals in
   value positions (AIR `1.5:f64`, LAIR bare `1.5`); ops `fdiv`, `feq`,
   `flt`, `fle`; conversions `fpext`, `fptrunc`, `sitofp`, `uitofp`,
   `fptosi`, `fptoui`, `bitcast` (same-bit-size reinterpretation; also
   `transmute`). Arithmetic reuses `add`/`sub`/`mul`; negation is
   `sub(0.0, x)`; comparisons swap operands instead of a signedness bias;
   the integer helpers refuse float operands. Checker: float width
   sentinels next to `kPtrWidth`, a float branch in literal verification,
   and integer conversions reject float/ptr operands — which turns
   `ptr ↔ int` casts (a deferred pointer item) into honest refusals
   (`113_cast_chain`, `113_pointer_arith` are gaps again, not invalid).
   Flipped: `129_const_expr`, `130_newtype_wrapper`, `130_float_literal_adapts`,
   `136_cast_chain`, `185_numeric_conversions`, `194_compression`,
   `89_transmute` (7 → net +5 after the two ptr-cast degradations).
   Remaining float-flavored gaps are not this rung: `38_shift_float`
   (ill-typed by design — `<<` on `f64`), `82_xmod_arg_check` (frontend
   arg-type warning), `61`/`122`/`102`/`209` (tuples/unions/structs).
4. **Aggregates — no first-class value types.** Named layout types for
   load/store/addr only; values live in data-stack slots. Tuples flatten
   in signatures (jump/call already take argument lists "without
   allocating a tuple object"); unions = tag+payload layout; match stays
   tag `eq` + if-chain.
5. **Function values.** `ty-fn` as a real value type; closure =
   code-pointer + env-pointer (env = data-stack pointer when
   non-escaping); one ordered `calli` op distinct from direct `call`
   (air.md pins direct calls to module signatures). Capture-free lambdas
   become top-level fns at lowering.
6. **Effects.** Effect rows become the verified effect system (empty row +
   pure = calls become foldable — today calls are never folded because
   they may trap or diverge; the row is the missing evidence).
   `perform`/`handle` lower to runtime handler-stack calls (core-expressible
   → passes the extensions.md portability test). Resumable continuations
   in the kernel are deferred: lowering.md's join-scope argument does not
   cover them without a separate argument.
7. **Strings — not an IR type.** `(ptr, len)` + byte data; `str` is a
   Pfront type that lowers.
8. **Arrays/slices.** Layout types + addr arithmetic; bounds checks =
   compare + `trap` (removable by facts; `unchecked` is the escape hatch).
   Slice = `(ptr, len)`. SIMD deliberately out of scope (future dialect).
   **Status: implemented in the emitter (this branch, rung 9) — array
   layouts + addr scaling, `ult` + trap bounds gate, `(ptr, len)` slices,
   element `for`. SIMD and `unchecked` remain future work.

Open calls (not settled): floats in-kernel vs extended-artifact dialect;
`calli` shape (value pair vs closure-object pointer); address-space count
in v1 (start with arena/global/extern).

## Status after the Rung 4–6c merge and the merge-recovery round (2026-12-18)

Merge of upstream `arena/1540943a-pridec` (Rungs 4–6c: aggregate data-stack
slots, field reads/writes, payload enums, alloc/free, `str` = (ptr, len),
string interpolation, kernel floats) into this branch, then the coverage
round that followed:

*Status line (2026-12-18): coverage **410/497 valid sources lowered and
verified, 87 gaps, 0 invalid** (`make test-pfront-air4-coverage`, rc=2 —
the gate is deliberately red until the corpus is complete). `make test` rc=0;
pfront 261 pass; stdlib self-clean 261/261.*

What the merge recovery fixed:

- **AIR 4 emitter independence restored.** Rung 6 reached into
  `air_lower::lit_decode` for string literals. `tests/air/boundary.sh`
  (this branch's gate) requires AIR4_EMIT to import no AIR 3.1 side, so the
  decoder is now `a4_lit_decode` in `air4_emit.c3` (same escapes).
- **`ptr` representable again** — upstream had dropped the bare `ptr`
  builtin from `ty_from_node` when `str` landed, refusing 7 more sources.
  It lowers as a byte pointer (`*u8`), so `p[i]` scales by one and `*p`
  loads a byte.
- **Set-theoretic type annotations** `A ∪ B`, `A ∩ B`, `¬A` resolve to their
  widest/narrowest representable member (`IntOrBool`, `(bool ∪ f64)`).
- **Address-of `&expr`** (`lower_ref`): an aggregate binding is already its
  slot pointer; a scalar is copied into a fresh data-stack slot; a non-local
  operand is a located refusal. No new op.
- **Unqualified payload-enum constructors** `A(5)` resolve through the
  variant's parent (`E.A(x)` was already handled).
- **Tuple inference**: `infer_ty` builds a tuple layout from its components
  and tries every branch of an unannotated `if`, so
  `let (a, b) = if c then (x, y) else (z, w)` binds from a join.
- **Extern declarations skipped, calls still refused**:
  `extern fn f : ...` / bodyless `fn f : ... #[extern]` no longer fail with
  "function has no clauses"; only a call to one refuses.
- **`ty-path` (`mod.Type`) reachable again** (it sat after the `N_TY_NAME`
  guard) and resolves through the program's type declarations.
- **`p[i]` / `p[i] = v` on a pointer-typed lowered base** (`r.buf[r.tail]`)
  and on a `ptr`-annotated parameter (`fn f : ptr -> i64`).
- **`&` / pointer-integer casts** are still deliberately unfused:
  `pointer <-> integer casts are not yet lowered` stays a refusal
  (decision 2 defers ptr↔int), and `184_memory_layout.pie` hits it.
- **Negative decimal literals**: AIR's decimal literal syntax is unsigned;
  a folded negative (`~1.5` with no source text, or `-1.5`) lowers to
  `sub(0.0:T, |x|.0:T)` and an integer literal retagged to a float gets its
  decimal text (or `sub(0.0, ...)` when negative).
- **Loop table reuse bug** (pre-existing, exposed by the merge order):
  `Ctx.loops` is a flat table reused across functions; a `for`/`loop` after
  a `do-while` inherited its `posttest` phase bit and emitted back-edges
  with an extra `0:i1` argument. Both reset it.
- **`lower_val` depth guard restored** (wrapper + `lower_val_inner`;
  `MAX_NEST` was 160 here, later 120, now 800 with the rung-13 stack raise): `x12_deep_rewrite.pie`'s 380-deep `wrap(...)` chain
  was a SIGSEGV; now a located refusal. `x08_deep_nesting`/`x09_torture_scale`
  now report the same refusal (they were `0 function(s)` silently before).
- **`defer <call>`** traps in the unreachable continuation instead of
  refusing the function; a pure defer is dropped (AIR 4 has no scope-exit
  edge).
- **`base.field = v` on a literal aggregate** (`0 as *Chunk`) stores through
  it; only a truly missing field is skipped.
- **An integer body type never overrides a declared float result** (the
  body-wins rule misread a folded `~1.5` as `i64`).

Remaining gap families (87 gaps): effects `perform`/`handle`/`quote` (19),
first-class function types `ty-fn` (16), slices/arrays (9), extern calls (12),
`syscall` (5), `lambda` (3), `Rewrite` handles (3), pointer↔int casts (3),
`ty-generic`/`ty-path`/`ty-forall` signatures, `fn` expressions (`rewrite`),
one `i128`, one `⊥`, one missing-field literal — plus the deep-nesting
refusals. None of these are emitter bugs except the resolver/type gaps
named above that were already fixed.

### Follow-up round: 410 → 416/497 (2026-12-18, `ab4fcd1`)

*Status line (2026-12-18): coverage **416/497 valid sources lowered and
verified, 81 gaps, 0 invalid**.* All gates green (`make test` rc=0,
`make test-pfront-air4` PASS, `make air-boundary` PASS).

Merged from the remote branch's history (already ported onto the newer
upstream tree):

- `offset_of(T, field)` reads the aggregate layout (struct, union, tuple).
- `expr_type_ann` reads a field declaration's annotation, so `p.field + n`
  and `p.field[i]` type like an annotated ident.
- A concrete `union` is an untagged C-union per `docs/reference/v.md` ("one
  shared cell, fields reinterpret it"): members overlay at offset 0, size is
  the widest member. The previous tagged layout made `u.b` read the wrong
  bytes.
- `coverage.py` reports a crashing/non-zero emitter exit or an
  artifact/diagnostic mismatch as `EMITTER INFRA`, never as a lowering gap.
- The deep-expression fix (`@noinline`, split large cases, heap argument
  buffer) was already covered by this branch's `MAX_NEST` guard; the
  `lower_call_args` heap buffer is not needed while the bound holds.

New in this round:

- **`&x` as a tail expression** — `N_EXPR_REF` was missing from `emit_end`'s
  expression dispatch, so address-of worked only in `let` position.
- **Or-pattern bindings** — `Circle(r) | Square(r) -> r` binds every
  alternative's payload against the enum slot (variants share the payload
  offset); the test is already an `i1` or over the alternatives.
- **`unreachable` as a value** — opens the trap-join and yields a zero of
  the context type (the statement form was already handled).
- **Untyped runtime type errors are traps, not refusals** (Pride is untyped;
  the frontend already warns): a decimal literal in an integer context
  (`wants(2.5)`), a mismatched literal width, indexing or assigning through
  a non-pointer, and a shift/bitwise/remainder on a float. Each opens the
  trap-join (`join ^k { unreachable stmt } in { trap; }`) and the rest of
  the block lowers in the unreachable continuation.

Remaining 81 gaps by first refusal: effects `perform`/`handle`/`quote` (19),
`ty-fn` first-class function values (13), `extern` calls (12), `ty-slice` (6),
deep-expression `MAX_NEST` refusal (5), `syscall` (5), `ty-array` (3),
pointer↔int casts (3, still deferred by decision 2 — `184_memory_layout`
also hits `&` on floats), `lambda` (3), `fn` expressions in `rewrite` (3),
globals (1), `ty-generic`/`ty-forall` (3), `i128` (1), array literals (2),
`ref` on a non-local, `let _ : T = call(...)`, and `&` on a lifted type.

### Rung 9: arrays and slices — 435 → 444/497 (2026-12-18, this branch)

*Status line (2026-12-18): coverage **444/497 valid sources lowered and
verified, 53 gaps, 0 invalid**.* All gates green (`test-pfront` 261/0,
`test-pfront-air4` PASS, `run.sh` PASS, `test-runtime` PASS incl. HOSE,
roundtrip 753/36/147 ≥ 709 floor, `make -C AIR test` rc=0).

Decision 8 is implemented end to end in the AIR 4 emitter:

- **Types.** `ty-array [T, N]` builds an inline aggregate layout
  (`AggInfo.arr`, `cnt`, element type in `f[0]`, size = elems × count);
  `ty-slice [T]` reuses the `(ptr, len)` pair layout of `str` (decision 7)
  with len in elements and the element type on the value's pointer
  metadata. Both ride the aggregate rule (decision 4): an array value is
  its slot pointer, a slice value is its pair-slot pointer.
- **Literals.** `lower_array_lit` writes each element into a stack slot;
  an array expectation fixes the element type, and a length mismatch is a
  runtime type error (trap-join, per the trap policy). Repeat form
  (`p.aux == ARRAY_REPEAT`) stores one lowered value N times.
- **Decay.** `coerce` wraps an array value into a `{ptr, len}` slot when
  the expectation is a slice — `sum(arr)` and `let s : [T] = arr`.
- **Access.** `lower_index` / `emit_store_index` dispatch array, slice and
  string bases to `agg_access`: element-scaled `addr`, a bounds gate
  (`ult` + `join` whose other path `trap`s), `load`/`store` at the element
  type; a range index builds a subslice. Non-pointer indexes trap (the
  `12_index_nonindex` precedent), never refuse.
- **`.len` / `.ptr`.** Field access on an array value reads the count from
  the type / yields the slot pointer; slice and `str` keep the `(ptr, len)`
  field layout.
- **`for x in iterable`.** `emit_for` accepts arrays (0..count), slices
  and strings (0..len loaded before the loop); the binder names the
  element while the loop index stays in the join parameter, so the
  back-edge and the loop test carry no element values.

Cleared: `135_array_length`, `119_field_init_and_repeat`,
`68_rank3_tensor`, `136_array_to_slice`, `137_slice_type`,
`139_index_base`, `140_for_iterable`, `129_for_binder_typed` (+1 more
file whose only blocker was an array/slice path). `254_slice_basics` now
refuses only at `syscall` — that half belongs to the externs rung.

### Rung 10: generic instantiation — 444 → 445/497 (2026-12-18, this branch)

*Status line (2026-12-18): coverage **445/497 valid sources lowered and
verified, 52 gaps, 0 invalid**.* All gates green (test-pfront 261/0,
test-pfront-air4 PASS, run.sh PASS, test-runtime PASS, roundtrip
753/36/147 ≥ 709, `make -C AIR test` rc=0).

- **Applied generic types monomorphize.** `ty_from_node` gains the
  `N_TY_GENERIC` arm: `Duo<i64, Box<i64>>` binds the declaration's
  typarams into the existing `c.tp_*` table (arguments typed in the
  outer scope first), lays out the record under those bindings, and
  restores the table. `agg_build_decl` skips its decl-keyed memo while a
  binding is active so two instantiations never share a layout;
  `agg_size` sizes bound typarams and applied generics. Clears
  `246_nested_generic_app`.
- **Structural parameter binding.** `instantiate_generic` no longer
  refuses parameter shapes that mention typarams: `bind_typaram_shape`
  matches tuple / fn / applied-generic / constraint structure against
  the argument's type annotation (falling back to the callee
  declaration's signature for bare fn-value idents) and binds the plain
  typaram leaves. The bindings are activated in `c.tp_*` while the
  parameter and result types are typed. `249_effect_row_polymorphism`
  now instantiates `twice<A>` correctly and refuses only at its next
  blocker — effectful function values (rung 11).
- **∀-signatures are schemas.** `decl_is_generic` also detects a
  quantifier inside the signature, so `fn graph_id : ∀ A . A -> A` is
  skipped like any other schema (x10_graph_compiler now refuses at its
  `quote` expressions instead — rung 11).
- `s03_effects_data` passes its generic parameter (`Maybe<i64>`) and now
  refuses at the known handler-arm capture limitation (rung 8 v1).

Rung 9 follow-up (`2895910`, on the same branch): the array/slice work
had grown the per-level frames of the deep-call chain (coerce's decay
block, the field early-check, lower_array_lit) so that
`x12_deep_rewrite` exhausted the default 8 MiB stack before the
MAX_NEST guard fired (SIGSEGV instead of a located refusal; with a
64 MiB stack it refused cleanly). The three blocks moved into
`@noinline` helpers and MAX_NEST went 160 → 120 to restore headroom.
Rung 13 later raised the guard and the soft stack limit together
(MAX_NEST 120 → 800 with RLIMIT 64 MiB — never one alone); the
deep-nesting refusals are unchanged in kind.

### Rung 11a: extern imports — 445 → 456/497 (2026-12-19, this branch)

*Status line (2026-12-19): coverage **456/497 valid sources lowered and
verified, 41 gaps, 0 invalid, 0 infra**.* All gates green (`test-pfront`
261/0, `test-pfront-air4` PASS, `run.sh` PASS, `test-runtime` PASS incl.
HOSE, `make -C AIR test` rc=0, roundtrip structure: 0 differs attributable
to this change — the full-corpus `airtool roundtrip` STRUCTURE-differs
files were re-verified identical-at-baseline).

- **AIR surface.** `extern def @name(params) -> type;` is a declaration,
  not a definition: signature only, no `as` consumer and no body. It is
  added to the EBNF in `AIR/specs/air.md` (the `decl = function | extern`
  production; `grammar.py` picks the fence up automatically) and mirrored
  by hand in `AIR/src/syntax/grammar.cpp` (`Grammar::air`) with a new
  `Role::Extern` terminal that matches the keyword by word — `extern` is
  not a lexer keyword, so it stays an ordinary identifier everywhere else.
- **Checker.** `Function.is_extern` in `ir.hpp`; `module.cpp` parses the
  form before the `def`/`as` body; `verify()` contributes the signature
  (so `call @x` resolves) but skips the body; `write.cpp` prints the
  canonical form (via `width_name`, which also fixes `-> ptr` printing
  for ordinary defs).
- **Emitter.** `FnEnt.ext` marks an import; a call to an unregistered
  top-level name (or to `N_DECL_EXTERN_FN`) now registers the callee
  instead of refusing — `register_extern` queues exactly one
  `extern def @name(%p0: T, ...) -> R;` line per import, flushed after
  the module's defs (the checker resolves signatures module-wide, so
  order does not matter), and `emit_fn` skips the body. The AIR global
  is the import's **C symbol** (`#extern("sym")` via
  `pfront_core::ext_sym_of`, defaulting to the source name) — AIR has no
  strings, mirroring legacy `air_low` where the symbol replaces the name;
  a second declaration of the same symbol reuses the entry. Effectful
  imports carry the handler-stack pointer (`%ehp: ptr`) as their first
  parameter, like effectful defs.
- **Two latent emitter bugs surfaced by the new path.** `poison` with no
  context or annotation now falls back to the default width (an untagged
  `0` is not an AIR value); zero-parameter externs
  (`extern fn read() -> i64`) count as parameter lists in `register_fn`.
- **Result.** 11 of the 14 extern-first files clear (153, 154, 170, 77,
  50, 120_lambda, 83, 85, 86, 92, 93); 88, 96 and 259 now refuse on
  other families (handler-arm capture, pointer↔integer casts) and belong
  to those rung slices. `171_extern_stdio` refuses earlier, on its
  `let` binding form.

Rung 11 continues with syscall, quote, escaping closures, effectful
function values and the remaining singles.

### Rung 11b: machine ops — syscall, fence, atomics (2026-12-19, this branch)

*Status line (2026-12-19): coverage **461/497 valid sources lowered and
verified, 36 gaps, 0 invalid, 0 infra**.* All gates green (`test-pfront`
261/0, `test-pfront-air4` PASS, `run.sh` PASS, `test-runtime` PASS incl.
HOSE, `make -C AIR test` rc=0, `test-conform` 262/0, `test-fmt` 0 fail).

AIR 4 has no syscall/fence/atomic instructions (the kernel is
primitives, conversions, memory, control and calls), so the machine
operations lower to **synthetic extern imports** built by
`import_ent` — the same machinery as `extern def`, with no source
declaration behind them:

- **`syscall(nr, a…)`** (1–7 operands, checked i64, result i64): one
  import per operand count, `extern def @syscall_<n>(i64 x n) -> i64;`.
- **`fence [order]`**: `extern def @fence(%p0: i64) -> i8;` carrying the
  order (the parse defaults it to seq_cst; the legacy 1..4 rule is
  kept), result unit.
- **`atomic_OP [order](ptr, …)`**: imports named
  `atomic_<op>_<elem>` — load is `(ptr, ord) -> el`, store is
  `(ptr, val, ord) -> unit`, the RMWs are `(ptr, val, ord) -> el`,
  cmpxchg is `(ptr, cmp, new, ord) -> el`. The legacy operand-count,
  pointee (integer ≤ 64 bits) and order-combination rules apply
  verbatim (`Low.atomic_`).

`register_extern` prints the canonical declaration from the FnEnt's
signature, so all three families flow through one path; the runtime
symbol mapping is a later rung (check-only here).

Also fixed en route: the rung-9 bounds-gated index **store** cut a
hard-coded `%0:i64` (a stray sigil before a literal) — reachable for
the first time now that `254_slice_basics` gets past its syscall.

Result: **5 files clear** — 126 (all three families), 250, 251, 253,
254. `97_modal_fmt` now refuses on pointer↔integer casts (decision 2,
its next family).

Rung 11 continues with quote, escaping closures, effectful function
values and the remaining singles.

### Rung 11c: quote/splice/staging + escaping closure heaps (2026-12-19, this branch)

*Status line (2026-12-19): coverage **472/497 valid sources lowered and
verified, 25 gaps, 0 invalid, 0 infra**.* All gates green (`test-pfront`
261/0, `test-pfront-air4` PASS, `run.sh` PASS, `test-runtime` PASS incl.
HOSE, `make -C AIR test` rc=0, `test-conform` 262/0, `test-fmt` 0 fail).

- **Quote is a lambda.** `quote e`, `~Tree/Data/Bytes e`, `box[Γ] e`,
  `stage N e` — all `N_EXPR_QUOTE` — lower through `lower_lambda`:
  the children line up (an optional box-environment row first, the
  quoted body last, which is the child lower_lambda picks), matching
  legacy `Low` ("`quote e` is the delayed computation
  `fn () -> T { e }`"). Routed through both `lower_val` and `emit_end`
  (tail position).
- **Splice/eval invoke the code.** `splice e` / `eval e` lower the code
  value and call `{fn, env}` with `calli` (env-first, zero extra
  arguments) — the function-value-call shape. The result type comes
  from the context, the code's arrow annotation, or `quote_ret_ty`
  (the body's inferred type through quote/splice chains — legacy
  `lam_sig` walks the same way). A splice of a **ground value** is a
  cross-stage embedding (`stage 1 { splice x }` — modal beta), so it is
  the value itself, not an error.
- **`reify e`** lowers to the value itself (its representation for
  ground values; the legacy backend never supported the staging
  primitives either — they are free variables there). **`comptime e`**
  is a compile-time marker with no runtime meaning — the value itself.
- **Escaping closures get heap environments.** The refusal
  "heap allocation needs externs" is now satisfiable: an escaping
  lambda (not directly called, not `NF_NOESCAPE`) allocates its
  capture block with `call @malloc(size)` — an extern import through
  `import_ent`, deduplicated with any source-declared `malloc` — and
  the reader is unchanged (the reader never cares whether the env
  pointer came from `stack` or `malloc`). Mirrors legacy `heap_box`;
  like legacy, the box is owned by the closure.

Result: **11 files clear** — quote family 112, 124_quote, 58, 97_hered,
s02, x07, x10_graph (7 of 8; x10_ctx now refuses on pointer↔integer
casts) and the whole escaping-closure family 89, 90, 107, 124_higher.

Rung 11 continues with the fn-expression trio (79, 80, 84), effectful
function values (249), handler-arm capture (88, s03, x11) and the
remaining singles (114, 171, 184, 248, 255, 258).

### Rung 11d: fn values, handler captures, globals, and the last singles (2026-12-19, this branch)

*Status line (2026-12-19): coverage **484/497 valid sources lowered and
verified, 13 gaps, 0 invalid, 0 infra**.* All gates green (`test-pfront`
261/0, `test-pfront-air4` PASS, `tests/pfront/run.sh` 261/0,
`tests/air/run.sh` 349/0 and 614/0 with `AIR_RT_FULL=1`, `run.sh`
conformance 262/0, `test-runtime` PASS incl. HOSE, `make -C AIR test`
rc=0, fmt 649/152/0). The 13 remaining gaps are all accepted
deferrals: pointer↔integer casts by decision 2 (96, 97_modal, 113×2,
184 — now behind its `&` fix — 259, s01, x10_ctx) and MAX_NEST (s08×2,
x08, x09, x12).

- **`rewrite` declarations are dead code.** `rewrite f : ... | p -> e`
  parses as a synthetic `N_DECL_FN` (`NF_SYNTHETIC`, no `type_ann`) and
  the TRS pass applies its rules before lowering, so at emit time the
  decl and its binding never exist: `lower_val` lowers a synthetic
  typeless `N_DECL_FN` to a dead zero (the `let` still needs an RHS),
  and `emit_end`'s value group accepts the kind. 79, 80, 84 clear.
- **Effectful function values carry their handler context.** The
  `fe.eff` refusal in `to_closure` is gone: the `{fn, env}` slot's env
  field stores the **creation-site handler stack** (`hp_var`), and an
  effectful target's adapter loads it back as the `%ehp` first
  parameter (`let %ehp = load(%env) : ptr`). A value created under a
  `handle` therefore resumes into that handler — the natural closure
  model. AIR 4 has no copy instruction, so the store is direct (a
  `let %a = %b` rename is P032). 249 clears.
- **Handler arms capture outer bindings.** The `arm_uses_outer`
  refusal is replaced by the lambda capture machinery shared through
  `cap_walk` + a new `cap_layout` (8-byte-aligned fields, one layout
  function used by both sides): the handle site fills a per-arm env
  block (`stack(total)`, stores of the captured values), and
  `emit_arm_def` takes the collected `Cap*` and loads each field from
  its `%env` parameter at def entry. The handle frame/entry names were
  hardcoded (`%h0`, `%e0`, …) and collided across multiple handles in
  one function — now `fresh`-generated throughout. 88, s03, x11 clear.
- **`| return(x) -> e` maps the finished computation.** Return arms
  are filtered out of the operation-frame loop (`is_ret_arm` /
  `ret_arm_parts`, ported from legacy `Low`): after the body lowers
  (with `$hp` restored to the parent), the arm's pattern binds the
  body's value and the arm body becomes the handle's result — outside
  the handler, as legacy does. 258 clears.
- **Module globals lower to check-only accessor externs.** AIR 4 has
  no static storage (only `def` / `extern def`), so each top-level
  `let` registers `extern def @air4g_<name>_rd() -> T;` and
  `extern def @air4g_<name>_wr(%v: T) -> unit;` through `import_ent`
  (dedup by name) — the runtime ABI owns the cell, the same
  check-only contract `syscall` uses. Reads, assignments and compound
  assignments all go through the pair; the global's type comes from
  the pattern annotation (`let mut x : T`). 255 clears.
- **The last singles.** `let _ : T = e` lowers the initializer for its
  effects and discards the value (171). Compound assignment to a
  field (`fb.i += 1`) reads the field, applies and stores it back
  through the same layout resolution `emit_store_field` uses (248).
  i128/u128 lower as their low 64 bits — the AIR 4 checker's integer
  widths are 1..64, legacy writes them as `?` — both the type-name
  rows and the `i%d` literal paths clamp through `ty_int_width` (114).
  `&`/`|`/`^` already route through the bitwise helpers; what blocked
  `184_memory_layout` was the aggregate-ptr confusion: an aggregate
  value also carries `air = "ptr"` (decision 4), so the
  pointer-arithmetic shortcut now requires `agg == null` — 184 then
  reaches a decision-2 pointer↔integer cast and defers with that
  family.

Result: **12 files clear** — fn-expr 79, 80, 84; effectful values 249;
handler capture 88, s03, x11; return clause 258; globals 255; singles
114, 171, 248. Coverage 472 → **484/497**.

### Rung 12: pointer ↔ integer casts lower (decision 2 model) (2026-12-19, this branch)

*Status line (2026-12-19): coverage **492/497 valid sources lowered and
verified, 5 gaps, 0 invalid, 0 infra** — the five remaining gaps are
exactly the accepted MAX_NEST files (s08×2, x08, x09, x12).* All gates
green (`test-pfront` 261/0, `test-pfront-air4` PASS, `test-conform`
262/0, `tests/pfront/run.sh` 261/0, `tests/air/run.sh` 349/0 and 614/0
with `AIR_RT_FULL=1`, `test-runtime` PASS incl. HOSE, `make -C AIR
test` rc=0, fmt 649/152/0).

- **One refusal, eight files.** `N_EXPR_CAST` refused any cast crossing
  the pointer/integer families ("pointer <-> integer casts are not yet
  lowered"). Decision 2 already fixed the *model* — `fit_to` cuts the
  path with a runtime trap instead of refusing — the cast site just
  never adopted it. It now does: pointer → pointer (including
  aggregate values, which are also `ptr` under decision 4) is a plain
  retag; pointer ↔ integer emits the untyped model's trap-join and
  yields the zero of the target type in the unreachable continuation,
  exactly like `fit_to`. The AIR 4 kernel still has no ptr↔int
  conversion instruction; a real conversion belongs to the runtime-ABI
  rung, and until then an executed cast traps rather than silently
  reinterpreting bits.
- **Lexer alias (same branch, separate commit).** `|->` is now an
  ASCII alias for `↦` (U+21A6): the `'|'` branch of `lex_punct` peeks
  for `-` then `>` before falling back to a single `|`, advancing two
  more bytes (the switch already consumed one) for a 3-byte
  `TOKEN_MAPSTO` — the same token the Unicode sequence produces, and
  the spelling `token_type_name` already used. QWERTY users can write
  rewrite rules without the Unicode arrow; `|`, `|>` and `| … ->` arms
  are untouched.

Result: **8 files clear** — 96, 97_modal, 113_cast_chain,
113_pointer_arith, 184, 259, s01_typealgebra, x10_ctx. Coverage 484 →
**492/497**; every remaining gap is an accepted deferral.

### MAX_NEST lift: stack budget measured, guard 120 → 800, soft stack raised to 64 MiB

The five remaining gaps were all the emitter's `MAX_NEST` guard
(refusal "expression nests too deeply for AIR 4"): the guard existed
because a 700-deep `|>` chain once SIGSEGV'd, and the frames are big —
but raising the bound alone just moves the SIGSEGV. Measured with
temporary stack-address probes in the four per-level functions
(`x12_deep_rewrite`, which crashed between depth 120 and 140 at the old
bound): **~41 KiB per AST level** — `lower_val_inner` ≈ 28.7 KiB (its
152 locals: `Val`s, `TyInfo`s, `char[160]`s — C3 does not reuse slots
across switch arms), `lower_call_args` ≈ 11.1 KiB, plus the rest. The
old 64-level budget (≈ 2.6 MiB) sat inside the default 8 MiB soft
stack; 800 levels would need ≈ 33 MiB.

So guard and stack moved **together**:

- `pfront_main.c3` raises the soft `RLIMIT_STACK` to 64 MiB at
  startup (clamped by the hard limit, unlimited on typical systems)
  before any lowering runs — a 2× margin over the 33 MiB worst case.
  If the hard limit caps lower, the clamp keeps the process legal and
  the margin shrinks with it; the guard still refuses past 800.
- `MAX_NEST` 120 → **800** with the frame arithmetic written into the
  comment: the guard and the stack limit must never move alone. The
  refusal message and the located-refusal-not-SIGSEGV contract are
  unchanged; the parser's `MAX_DEPTH = 400`
  (`tests/pfront/test_depth_limit.py`, moved there with the AIR 3.1 retirement)
is a separate bound and untouched.

All five files now lower and pass `air4 check`:
`s08_0257`, `s08_0700`, `x08_deep_nesting`, `x09_torture_scale`,
`x12_deep_rewrite` (their exit codes are 0/1 — warnings only, which
`pfront_check_case_result` accepts; none of the five is in
`tests/pfront/run.sh`'s expected-rc table).

Result: **497/497 — the corpus completion bar is met**: every valid
Pfront + conformance source lowers and verifies (`coverage.py`: 497/497,
0 INVALID, 0 INFRA). This is the bar `AIR4_NEEDS.md` set for "this
path" — the lowering path — not a claim that AIR 4 replaces AIR 3.1:
there is still no execution gate for `.air4` output, no runtime-ABI
contract for the new backend, and the recorded semantic deltas (traps
on ptr↔int casts, i128/u128 truncation, accessor-stub globals) stand.
Gates at this state: pfront 261/0, conformance 262/0, fmt 649/152/0,
air 349/0 (614/0 full), test-pfront-air4 PASS, runtime PASS incl.
HOSE, `make -C AIR test` PASS.


### Rung 14: AIR 4 is the AIR (2026-12-15, this branch)

The migration's promotion step (AIR4_MIGRATION.md step 5) is done, on the
owner's direction: *move the AIR 3.1 path to `legacy/`, make AIR 4 the base,
and call the files `.air` only — Runtime ABI, the recorded semantic deltas,
and optimizations are the only problems left.*

**14a (`e1e6000`)** retired the 3.1 gates and moved the path wholesale:
tests/tools/specs/scripts → `legacy/`, `make test` carries only AIR 4-era
gates, and `tests/pfront/test_depth_limit.py` (parser `MAX_DEPTH` pin) was
kept as the frontend test it always was.

**14b (`d8ba11b`)** flipped the code: `pfrontc FILE.pie` writes `FILE.air`
in AIR 4 format by default, `--emit-air4` is an accepted no-op alias, and
`--emit-air`/`--emit-air-low`/`--emit-air-pretty`/`--air-audit`/
`--air-roundtrip` exit 2 with a removal message. The low/pretty/roundtrip
paths are not linked; the 16 3.1 producer sources moved to
`legacy/pear_ir/`; `.air4` filenames are gone (every artifact is `.air`).

**Gates after the flip** (all green at the 14b commit): `make test`
(pfront 260/0, conformance 262/0, fmt 558/243/0, subtype 47/47, type-store
10/10, bounty 31/15, grown, tokei, runtime + fiber + HOSE), depth 4/4,
`test-pfront-air4` PASS, `test-pfront-air4-coverage` 497/497 (0 INVALID,
0 INFRA), `make -C AIR test` PASS. The pfront baseline moved 261 → 260 with
the `audit_instrument` case, which retired with `--air-audit`.

**The honest gap ledgers** (the flip's new honesty surface — every hit is
named, nothing is silently skipped):

* `tests/grown/AIR4_KNOWN.tsv` — 13 rows read by both grown scripts:
  11 NOLOWER (clause patterns ≠ param list, aggregate field access,
  globals/imports, atomics, address-of global fn refs, enum casts) and
  2 VERIFY disagreements that are real producer/checker bugs for a future
  rung: `18_slice_views` (P054, slice-view region text) and
  `B07c_global_enum` (P015, enum-typed global accessor externs emitted with
  empty types: `extern def @air4g_base_rd() -> ;`).
* `examples/STATUS.tsv` gained an `air4` column. Exactly one example
  refuses: `integration.pie` (operator `@`, tensor matmul — air3's
  `air_lower` never had it either). `test_examples` accepts rc=3 only for
  rows that record the gap and demands the marker clear once it compiles.
* `tests/pfront/run.sh` x13: the width properties assert against the AIR 4
  text (call 20, nested re-entrant, record 20, 80 arms). **Known gap
  found by the flip:** `tuple |> fn | t -> ...` and `[...] |> fn | a -> ...`
  — a pipe whose RHS is a LAMBDA — lower to a join/trap stub returning
  `0:ptr` with the wrong def return type. Minimal repro:
  `fn f : () -> i64 | () -> (1i64, 2i64) |> fn | t -> 0i64` emits
  `def @f() -> ptr` and passes `air4 check` while diverging from the
  source. Named-function pipes (`5i64 |> h`) are correct.
* `tests/tokei/run.sh` keeps its front-end contract and accepts a named
  AIR 4 refusal (globals not yet lowered — the accessor-stub decision
  stands, implementation is rung material).

**The fmt gate became a semantic-fidelity gate** (formatted output must
still lower) and found four real formatter bugs, fixed in 14b: effect-op
signatures printed `name : _`; `let x : T` lost its binder annotation;
`alloc T` printed `alloc _`; `resume(())` erased its unit child.

**What remains** — the owner's three problem groups, unchanged:
1. **Runtime ABI**: an AIR 4 consumer of `FILE.air` (the checker verifies
   text; nothing executes it) — adapt `runtime/`'s fiber/memops C code.
   *(15a landed the contract, the missing C providers, and the
   extern-resolution gate — see the Rung 15a section below; execution is
   still deferred.)*
2. **Recorded semantic deltas**: ptr↔int casts trap (decision 2),
   i128/u128 truncate to low 64 bits, globals are accessor stubs (needs
   the lowering the ledgers name), handler arms tail-resume only.
3. **Optimizations**: the AIR 3.1 middle end (optimizer, low profile,
   fibers, airtool-LLVM) retired with `legacy/`; the AIR 4 middle end is
   `docs/ROADMAP_AIR.md`'s goal, re-aimed at AIR 4.

### Rung 15a: Runtime ABI — contract, providers, gate (2026-12-19, this branch)

Problem 1, scoped by the owner (ask_user): **contract + code + gate**;
execution of `.air` stays deferred (`defer_exec`), and effect execution is
a separate 15b project (`wire_effects`: rewire `air4_emit`'s
perform/handle lowering onto the HOSE `__pride_*` protocol, deleting
`hp_var`/`perform_core`).

* **`docs/specs/RUNTIME_ABI.md` restored**, rewritten for AIR 4 off
  `air4_emit.c3` — the old file described the retired `air_low.c3`
  dialect and was swept to `legacy/specs/` by 14a, leaving dangling
  references (e.g. `runtime/pride_fiber.h`). The new contract pins: the
  three-class extern model (provided / libc / owed), `syscall_N` with
  operand 0 as the nr and raw −errno returns, the C11 memory-order table
  plus air4's emit-time refusals, the 14-op × 10-element atomic family
  with exact signatures, the fixed-max call form for the variadic HOSE
  §4a entry points (18- and 10-arg, zero-padded — prototype-mismatch
  noted, array wrappers the fallback), and six recorded deltas
  (unhandled op **aborts** rather than trapping; resume is **one-shot**;
  `free` declared `-> i8` vs C `void`; raw syscalls; x86-64 only; `free`
  emission is a no-op).
* **`runtime/pride_abi.c` / `pride_abi.h`** — the providers that did not
  exist: `syscall_1..7` (inline `syscall`; rdi, rsi, rdx, r10, r8, r9),
  `fence` (C11 orders, clamps anything else to seq_cst, returns the i8 0
  of the signature), and `atomic_<op>_<elem>` for the 14 emitted ops ×
  10 element names = 140 symbols — `__atomic_*` builtins for
  load/store/add/sub/and/or/xor/xchg, lock-cmpxchg loops for
  nand/max/min/umax/umin (unsigned reinterpretation), cmpxchg returning
  the previous value. `#error` off x86-64 Linux. `make test-runtime`
  gained `tests/runtime/test_abi.c`: syscalls checked against libc
  (getpid/open/write/lseek/read/close, mmap/munmap), raw −ENOSYS for a
  bad nr, fence orders, atomic semantics against C references (including
  umax/umin on −1), and a link-and-run smoke over all 140 symbols.
* **Extern-resolution gate** — `tests/abi/gate.py`
  (`make test-abi-gate`, wired into `make test`): emits the active
  corpus in parallel (613 files, 195 refusals), extracts every
  `extern def @name` (81 distinct), and proves each resolves: 226
  runtime/ symbols via `nm`, the libc allowlist
  (`tests/abi/libc_allowlist.txt`, 21 names), or the owed ledger
  (`tests/abi/owed.tsv` — `prefix:air4g_` globals accessors plus the
  four lowering-only test stubs `emit`/`keep`/`sink`/`take`). Fails on
  an unclassified name or a stale ledger entry. Result: **PASS**.
* **What this closes**: the check-only `syscall`/`fence`/`atomic_*`
  externs (named above at :424-425) now have a contract *and* an
  implementation; `malloc`/`free`/`memcpy`/`pthread_*`/… are formally
  allowlisted; the `air4g_*` accessor gap is ledgered to the globals
  rung instead of being invisible. **Still owed**: `.air` execution
  (backend campaign), 15b `wire_effects`, globals accessors, emission of
  AIR's own fiber ops.
* **Frame-bomb fix found by the coverage gate** (C-backend bootstrap
  builds only): `theory_absint`'s recursive `transfer` measured
  **998,912 bytes per frame** — c3c's C backend materialises a ~192 KB
  temporary for every by-value `AbstractState` assignment, so
  `x08_deep_nesting` needed a 256 MB stack and died at the default 8 MB
  (`rc=139`, misreported by the c3 runtime as "Out of bounds memory
  access"). The ten struct copies in `transfer`/`join` now go through
  `pfront_core::memcpy` (the file's existing idiom); the frame measured
  **256 bytes** afterwards and x08 passes on the default stack. The
  LLVM-built release binary never showed this — the bug is in the C
  backend's struct-assignment lowering, not in the algorithm.

### Rung 17: the middle end — optimizer gate + baseline (2026-12-20, this branch)

Problem 3, scoped by the owner (ask_user): **fix the two `air4` blockers,
then a corpus gate + checked-in stats baseline** — no new passes. The
optimizer already existed inside the checker (`AIR/specs/optimization.md`,
`optimize_air` → lower → LAIR `optimize`, `facts`) but crashed or corrupted
on real corpus files, and nothing measured it.

**Blocker fixes (checker, `AIR/src/`):**

* `optimize_air`, `lower`, the LAIR pass and `facts` now skip `extern`
  declarations — signature-only functions have no body, and `Builder::run` /
  `Facts`/`Flow` segfaulted on them (`air4 optimize` failed on every real
  module: "verified AIR function has no body").
* LAIR text gained externs: `extern fn @name(params) -> type;` — parser,
  writer, `Grammar::lair()` production and the `LAIR/README.md` EBNF
  (grammar.py's differential covers it). Previously lower's output could not
  be re-read at all.
* `verify`'s literal rule: an unannotated LAIR literal with no operand
  context stands in as i64 (text.md's "width from the operand context") —
  this was the `literal out of range for i0` class (stack sizes, addr
  offsets, raw calli args: ~half the corpus). Ptr slots (`load`/`store`
  target, `addr` base, `calli` target) fill as `ptr` instead, so a null-base
  `addr(0:ptr, …)` survives the round trip.
* Both passes refuse to fold IEEE arithmetic (`bits()`/`mask()` are
  integer-only — `lex.pie` crashed the AIR pass) and refuse to substitute
  into conversion inputs: a bare LAIR literal cannot carry its
  pre-conversion width (the binding annotation is the RESULT type), so the
  def binding is kept (`conv_use_reachable` / `conversion_operand_use`).
* The LAIR branch-fold no longer strands the untaken arm: a folded `br`
  could orphan a block whose body references the former dominator's
  values, which verify's unreachable-block rule rejects — the orphan is
  deleted (dead code either way).
* `fnptr`/`calli` parse in LAIR (the writer emits them through lower;
  `fnptr @f : ptr` bare, `calli(...)` parenthesized like `call`).

**Emitter fixes (`air4_emit.c3`), found by the gate's raw-check pass:**

* A tuple literal with no annotation takes its component types from `exp`
  — the context type — and the tail-expression path passes `c.res` for
  `N_EXPR_TUPLE` (it already did for string/interp/lambda/array). Without
  this, literal components printed bare (`store(%p, 0)`) and three corpus
  files (examples/04, wd02_wide_signatures, c12_tuple) produced .air the
  checker could not parse.

**The gate** — `make test-opt-gate` (wired into `make test`),
`tests/opt/gate.py`: emits the active corpus (same four dirs as the
abi-gate), runs `air4 lower` + `air4 optimize` + `air4 check` on every
emitted .air, and compares per-file `metrics.bindings` against
`tests/opt/BASELINE.tsv` (628 rows, regenerated by `make air-baseline`,
which fails on a stale checked-in file). Fails when a pipeline stage
fails, a file's optimizer count exceeds plain-lower or the baseline row,
a baseline row is stale/missing — or when **total movement is ≤ 0**: a
disabled pass moves nothing and fails here (the roadmap's "test that
fails when the pass is disabled"). Result: **PASS — 629 emitted
(179 refused, 1 ledgered), 628 optimized+verified, movement 2539
bindings.**

**Ledger** — `tests/opt/known.tsv`: one row, `hybrid_scoped_effects` —
an effect-call `let` inside a `while` garbles the back-edge (the join
shell lands inside the jump's argument list). This is the RUNTIME_ABI
"Still owed: emission of AIR's own fiber ops" gap, not an optimizer
defect; the gate probes the row each run and fails if it goes stale.

**Gates after the rung**: `make test` rc=0 (abi-gate PASS, opt-gate
PASS), run.sh rc=0 (pfront ≥260, stdlib 261/261), coverage 497/497,
fmt 571/0, `make test-pfront-air4` PASS, depth 4/4, `make test-runtime`
PASS, tokei PASS, `make -C AIR test` PASS (grammar differential, 382-
program optimizer oracle, facts).

## Rung 18 — the middle end: two conservative passes (branch `arena/1540943a-pridec`)

**Scope**: two high-signal, semantics-preserving passes on the LAIR side
of `optimize`, each with a failing-when-disabled test, a regenerated
baseline with strict downward movement beyond Rung 17's 2539, and zero
per-file regressions.

**Pass A — jump threading / block merging (`thread_jumps`).** Lowering
leaves two shapes behind: an empty block whose only act is a jump (a
forwarding shell), and a block reached from one predecessor by an
unconditional jump. The first is bypassed — every predecessor edge
retargets the successor with the removed parameters replaced by the
incoming edge arguments; the second is spliced — the predecessor absorbs
the bindings and terminator, with the same substitution. An operand some
*other* block mentions by name stops the transform, because LAIR names
are visible to dominated blocks and the definition would disappear. A
branch target is never spliced (the bindings would run on both arms) and
a self-tail is never spliced (the loop would follow itself).

**Pass B — same-block memory forwarding (`forward_memory`).** A load
that repeats an earlier load from the same address reuses its result; a
load right after a store to that address takes the stored value.
Addresses compare only when they resolve to the same stack slot and the
same constant offset (chained `addr` instructions with literal offsets
sum); a store to another or unresolved address, a call, or any operation
of unknown effect clears the state, so a match always means nothing could
have changed memory in between. Equal widths are required, a literal fed
to a conversion operand is not substituted (the Rung 17 width guard), and
a load whose result is used outside its block keeps its binding — only
the uses after it in this block are rewritten. A store also proves the
address valid, so skipping the reload cannot skip a trap.

**Round structure.** `optimize_function` now runs rounds of
{thread → Facts → clean_block → orphan deletion} until a round reports
no progress; every stage is monotone (it only deletes or folds toward
fewer blocks and bindings), so the loop terminates, and the meter still
bounds the work. Branch-folds inside `clean_block` create new empty
single-pred blocks, which the next round's threading consumes; merging
moves bindings across a boundary so a follow-up `clean_block` folds the
exposed constants. Exhaustion at any point still discards the whole
candidate (the input is only replaced on success).

**Failing-when-disabled tests** (in `AIR/tests/optimize.cpp`): each pass
has a dedicated fixture whose graph shrinks only with its pass enabled —
18a counts `^` labels (3 blocks → 1, `report.threaded > 0`), 18b counts
load bindings (`report.forwarded > 0`, no `load` left in the output) —
and asserts the text is *byte-identical to the lower output* with that
pass's budget flag set (`no_thread` / `no_mem`, new defaulted fields on
`OptimizeBudget`). Both fixtures also run through `invariant()` (oracle
at all 256 inputs) with the passes on. Three pre-existing tests that
encode cross-block non-interference (dominated-block value survives,
dominated child folding, cross-block CSE) now run with `no_thread`, since
threading legally merges the blocks those tests need to keep apart; one
textual assertion (`jump ^yes();`) became "the trap arm ^no was deleted",
which proves the branch collapsed under either budget.

**Latent bug found by the gate**: `simplify` computed `mask(width)`
unconditionally before dispatching on the op, but `ult(%i, 200:ptr)`
lowers with the pointer sentinel width (1000), which `mask` rejects —
harmless while both operands were never literal, which pass B's
store-to-load forwarding can now make literal. Fixed by computing the
mask only for the wrapping `add`/`sub`/`mul`; `eq`/`ult` produce a bit
and never needed it.

**Baseline**: `make air-baseline` regenerated `tests/opt/BASELINE.tsv`
— 628 rows, **movement 2662** (was 2539; +123), **zero per-file
regressions** (0 rows rose against the old baseline). The largest wins
are string-interpolation and hybrid-effect files (`96_interp`,
`122_interp_typed`, `si01/si02`, `mlcee_contextual_effects_showcase`,
`259_hybrid_hose_untyped`), which are load- and join-heavy.

**Gates after the rung**: `make -C AIR test` PASS (grammar differential,
385-program optimizer oracle — 382 + the three new cases, 95488 oracle
observations), `make test-opt-gate` PASS (movement 2662), `make test`
rc=0, run.sh, coverage, fmt, depth, runtime, tokei.

### Rung 19: fiber ops, extern arity, and the freeze audit (2026-12-20, this branch)

*Status: coverage **497/497**, opt-gate **630/630 zero ledgered**,
grown 53/5/0, abi-gate PASS, `make -C AIR test` PASS (385 programs,
95488 observations), fmt 614/0, tokei PASS, runtime PASS. The
`hybrid_scoped_effects` showcase row is gone from `tests/opt/known.tsv`
(the file has zero rows).*

- **Root cause of the fiber-op owed**: `register_fn`'s `N_TY_TUPLE`
  branch treated every bodyless `#extern` (`fp == null`) as one parameter
  over the whole tuple — arity 1. Every ≥2-argument extern call
  (`fiber_spawn`, `fiber_resume`, `syscallN`, …) then failed
  `nargs != fe.arity` at `lower_call_args` and was replaced by a
  trap-join, silently: the call never printed, the block continued in the
  unreachable continuation, and `air4 check` still passed. Fixed by
  expanding the signature tuple for bodyless externs
  (`fp == null && decl_is_extern(ch)` → `arity = input.child_count`,
  per-child `ptys`). This is generic — no fiber special case.
- **Same-symbol, different-arity externs**: `syscall0..syscall6` all
  `#extern("syscall")`. The symbol dedup reused the first entry whatever
  its shape, so the second distinct arity could not register
  ("extern function could not be registered"). The dedup is now
  arity-aware: identical shape reuses the entry (exposed through
  `Ctx.fn_reuse` for the call sites' decl-loop miss), different shape
  renames to `sym_<arity>` — `runtime/pride_abi.c` provides
  `syscall_1..7` under exactly those names.
- **Module-alias value chains**: `try_resolve_module_chain` gained the
  alias path its call-side twin (`try_resolve_qualified_call`) already
  had — `use os.linux.syscalls` + `syscalls.NR_CLOSE` left the chain
  unbound, and with args now actually evaluated the emitter refused the
  module head as a value ("identifier is not a local binding").
  `N_EXPR_FIELD` also handles a resolver-bound const/let/static target
  through its accessor before attempting an aggregate read.
- **`fiber_resume` is `-> i64`**: the C symbol returns `void*`, one
  pointer-width word; the i64 signature keeps resume sites clear of the
  decision-2 ptr↔int trap. The showcase passes handles (not cells) to
  `fiber_resume`/`cont_fuse` and spawns through a real `fiber_entry`
  (yield 1, 2, return null — the `tests/exec/44` shape).
- **Audit**: `docs/specs/LOWERING_FREEZE_AUDIT.md` lists every remaining
  ledger row (5 NOLOWER, 4 owed, 1 STATUS refusal, §8 deltas, plus the
  items found here) as must-fix / decide / accept for the semantics
  freeze.

### Rung 20

Clearing the freeze audit's must-fix ledger
(`docs/specs/LOWERING_FREEZE_AUDIT.md`, §5 records each fix):

- **Catch-all clause patterns**: `| _ ->` over a spread parameter list
  (arity ≥ 2) and over a parameterless signature now emit with no test —
  the clause emitter only accepted `pat-tuple` patterns, which is what
  refused `15_match_tuple` and `37_clauses_multi`.
- **`for` element binders**: the loop index took the source binder's
  spelling whenever it was free (`fresh(c, binder)`), shadowing the
  element's `reg_var` — `p.x` over an array-of-structs element refused
  (row `21`), and passing tests silently pushed the index where the
  element belonged (`jump ^loop(%x, %x)`; `s = x` accumulated the
  index). The index now falls back to `binder_1`; four
  `tests/opt/BASELINE.tsv` rows rose by 1–2 bindings (element load +
  `zext`) and were regenerated (631 rows, movement 2750).
- **Trap-joins before `jump ^head(`**: `emit_loop_args` and the `for`
  entry edge coerce every argument to a string *before* emitting the
  jump — a decision-2 mismatched carry used to open its trap-join
  inside the argument list (`join … {` mid-line, unparseable AIR). The
  rule `emit_edge` already states for join jumps now holds for loop
  jumps.
- **Unit-parameter arity**: `() -> T` stores its unit input as one
  `TY_FN` parameter, so zero-argument calls advisory-ed N3102 "too few
  arguments" (the showcase's silent `arity errors : 2`).
  `infer_call` counts a lone unit parameter as zero parameters —
  `arity errors : 0`, `--lint` clean.
- **Tensor `@`**: `lower_binary` routes `TOKEN_AT` to
  `lower_tensor_at` — an unrolled contraction over the operands'
  compile-time shapes read from the `AggInfo` chain (`Tensor<T; d…>`
  desugars to nested fixed arrays): dot, matrix·vector, matrix·matrix
  with scalar elements; honest refusals elsewhere.
  `examples/integration.pie` now lowers (STATUS `air4` marker cleared).
- **Exit contract identified**: `pfront_main.c3` returns `2` errors /
  `3` AIR refusal / `1` warnings / `0` clean — the rung-19
  "exit1 with `errors: 0`" repros were the warnings exit.
- **Toolchain**: the re-clone lost `google_drive/c3-binaries.tar.gz`
  and the release-asset host is outside the sandbox allowlist; c3c
  v0.8.7 was rebuilt from source (`github.com/c3lang/c3c`, tag v0.8.7,
  `-DC3_WITH_LLVM=OFF`, `-Werror` stripped for GCC) into
  `~/.cache/c3tool/c3c087` with the stdlib at `~/c3lib087/std`.

### Rung 21

- **Volatile ops exist now**: `vload(%p) : T` (annotated unary, like
  `load`) and `vstore(%p, %v)` (binary memory, like `store`) are in the
  spec (`air.md` grammar + an ordered-bindings bullet), the C++ parser
  (keyword/Tag/`memory()`/annotated-unary branch/grammar rules), verify
  (typing mirrors load/store), write-back (`vload` carries its
  annotation), and the optimizer (not `pure`; `vstore` clears the
  forwarded fact maps wholesale; `vload` never sources forwarding).
  The emitter lowers `volatile *p = v` to `vstore` and `volatile *p`
  to `vload`; a `volatile` over a non-deref refuses. Grammar.py's
  markdown differential and the C++ grammar must stay in lockstep —
  both were updated together.
- **`dyn` lowering (emitter-only, no spec change)**: `dyn I` values
  are the `{vtable, data}` pair slot (memoized `dyn_agg_of`, interface
  decl on `AggInfo.decl`); `e as dyn I` builds a per-cast stack
  vtable of `{fnptr, env}` pairs (impl picked by the operand's static
  type, env `0 : ptr`) and stores `{vtable, data}`; `d.m(args)` is
  `calli(%fn, %data, args) : T` with the receiver riding the env
  operand — the env-first convention where the callee's first
  parameter is `Self`. Static interface calls (`sq.area()`,
  `Type.method(x)`, bare `area(x)`) bind the impl under a qualified
  `Iface_Base_method` name; a dyn first argument dispatches instead.
  `Self` in an impl signature resolves to the implementing type; a
  `fnptr` target must be a registered function, so impl methods are
  registered on demand (register_fn + rename). Bare interface-method
  calls whose first argument's type needs a call-result probe use
  `static_ret_ty` (declared return type, resolved through the inner
  call's impl).
- **Syscall shapes renamed**: `stdlib/os/linux.pie` declares
  `#extern("syscall_1")` … `#extern("syscall_7")` (one per arity,
  matching `runtime/pride_abi.c`); the glibc `syscall` allowlist row
  is dropped. A variadic `@syscall` AIR 4 ABI attribute is deferred to
  the backend rung.
- **Frozen rulings (audit §2.5/§2.6)**: execution story is
  lowering-only *for now (we will come to it soon)*; the
  `pfrontc` 0/1/2/3 exit contract stands; the RUNTIME_ABI §7 phantom
  accessor line is deleted.
- **Known observation (not a rung-21 bug)**: in a long `if` chain the
  join-content pairing can duplicate an earlier check's call/constants
  into a later flag's block when two checks share shapes — visible in
  m03's c3/c4 pair pre-dating this rung (both checks are trivially
  true on the test's inputs, so the emitted flags agree anyway). The
  join/flag alignment deserves its own look when execution returns.

### Rung 22

- **Devirtualization landed in `optimize_air`** (no spec change): a
  `calli` whose code pointer provably comes from a `fnptr` binding of a
  registered function, with matching arity and result width and no
  escaping base, folds to that function's direct `call`. Facts are
  keyed by `(local stack slot, constant offset)` exactly like
  forwarding; the join continuation's scope drops its parameters and
  everything killed by either body. Signatures are keyed by the
  function name *with* `@`. A dynamic element offset (`mul(%i,16)`)
  stays ambiguous and correctly refuses to fold — dy02's four `calli`
  are the witness that0 folds is right, not a bug. Corpus: `calli`
  43→32 at rung 23's baseline; m03's single `calli` folds to
  `call @Area_Sq_area(%sq)`.

### Rung 23

- **Cut elimination landed in `optimize_air`** (spec paragraph added
  to `optimization.md`): single-entry joins β-reduce into their one
  jump site, joins nothing enters from outside their continuation are
  deleted, and joins that stay fold parameters their body never reads
  or whose sites all pass the same visible value. The guard is
  verify's lexical scoping alone — every transfer to `^j` sits inside
  the join construct — not a dominator tree (`Flow` cannot run on AIR:
  blocks carry no labels before lowering). A cut that loses its only
  parameter becomes `jump ^j()` (P050 forbids cut argument lists).
  `no_cut` appends to `OptimizeBudget`; `beta`/`joinparams`/`deadjoins`
  joined the report and the changed≡OR invariant.
- **AIR-stage op counters**: `air4 optimize-air` (AIR pass only) and
  `air4 ops` (IR counter JSON) exist; `opt-gate` takes joins and
  transfers (jump+cut) before/after per file, forbids per-file and
  baseline rises, and requires both corpus totals to fall strictly —
  the failing-when-disabled gate for the pass. Rung 23 moved joins
  1880→1103 and transfers 2790→2255 over 634 files, zero regressions;
  LAIR counts also moved (down on 76 files), so `BASELINE.tsv` carries
  six AIR-stage columns and was re-recorded as the review.
- **Two latent bugs surfaced by writing AIR back out**: the CSE alias
  stored the result width on a local reference (P021 when printed) and
  the AIR printer annotated locals — both fixed; `air4 optimize` had
  hidden this by lowering before any write. The `build/optimize` test
  binary's `-MMD` output also clobbered `build/optimize.o`'s dependency
  file (same for `facts`), which silently linked a stale object after
  a header change — the test rules now write `*.bin.d`.

### Rung 24

- **Exact-range store evidence (24a, `forward_memory`)**: addresses
  were already compared as (slot, constant-offset) pairs, but any
  resolved store erased every fact on its slot, so the second store to
  a stack slot destroyed evidence at offsets it never wrote. A plain
  store now kills exactly the facts on its base whose byte range
  overlaps its own: spans come from the width code (integer widths are
  bit counts, f32/f64 fixed, ptr one word, unknown = never disjoint),
  overlap is saturating, and unresolved stores, `vstore`, calls and
  unknown effects keep clearing everything (rung 21 stands). The load
  path already required equal widths, so a surviving fact can only
  forward a value of its own size. Three witnesses: disjoint i64
  stores on one slot forward the first value (fails without the
  change), an overlapping store still kills, a same-key store still
  overwrites; oracle 256× each, all behind `no_mem` for the disabled
  side. Per-source after-counts fell on 20 files, none rose, so
  `BASELINE.tsv` was re-recorded tighter.
- **Pure-node late scheduling (24b, `late_schedule` in
  `air_optimize`)**: a pure primitive sinks to the latest legal
  position in its block — never past a use of its result, never past
  another primitive (their relative order is the tie-break that keeps
  the result stable), never across an ordered binding (`air.md:51`:
  load, store, addr, stack, call); what it may pass is a conversion.
  Bottom-up scan repeated while anything sinks; `no_sched` is the
  budget flag, `scheduled` joined the report and the changed≡OR
  invariant (the first cut of this pass silently discarded its own
  candidate because `changed` did not count it). `air4 ops` now
  reports `misplaced` — pure bindings that could still sink — and
  opt-gate requires it positive on input and exactly zero on
  optimize-air output: `misplaced 5->0` over 634 files. Witness24b
  (sink past a conversion; a store barrier stops it; `no_sched` holds
  it; oracle 256×) fails without the pass in the chain.
- **No spec amendment**: forwarding substitutes rather than reorders,
  and pure-node moves reorder no state op, so `air.md:50-51` and the
  line-39 scheduling contract in `optimization.md` both stand as
  written; the line-39 experiment is now the implemented rule.
### Rung 25

- **Trap pruning by proof (`facts` transfers + negation refine, both
  stages)**: a trap arm the range facts retire now loses its last
  entry. Two gaps closed. A conversion (`trunc`, `zext`, `sext`,
  same-width `bitcast`) keeps its source range when the move is
  representable — widening without reinterpretation, a truncation
  whose range fits, a sign extension of a range wholly on one side
  of the sign bit; floats, bit reinterpretations and wrapping
  ranges stay full. A branch condition that is a boolean negation
  (`sub(1, %t)` or `sub(%t, 1)` over a test) refines through the
  flip, so the pfront `assume b != 0` shape — `ne = sub(1, eq)`
  — narrows its subject. On the AIR side an `if` whose condition
  has folded to a literal splices its taken arm into the block —
  the splice cut-elimination already performs for dead joins — and
  the discarded subtree leaves with `compact`; the fixpoint
  surfaces nested literals. One budget flag, `no_trap`, sleeps all
  three; the pre-existing provable-guard path keeps pruning with
  the flag set, so the flag gates the new rules, not the old ones.
- **`traps` report and gate**: `OptimizeReport.traps` counts trap
  blocks deleted because their guard was proven — the LAIR orphan
  cleanup's Trap-ended drops and the AIR reduction's discarded
  subtree; cut-elimination's pre-existing join deletions are not
  counted. `air4 ops` reports `traps` per program, and opt-gate
  requires no per-file rise through either stage plus a strict
  corpus fall at the LAIR stage: `traps 663->585` over 634 files
  (the AIR stage is rise-only — the corpus may hold no literal
  if). Three failing-when-disabled witnesses (conversion,
  negation, AIR literal if) and a guard witness for the path the
  facts already knew; oracle 256x each; the suite reads 397
  programs, 99072 observations.
- **Spec and baseline**: `optimization.md` — `optimize-air`'s
  preservation sentence gains the constant-if exception ("a guard
  the facts retired cannot keep its trap"), the LAIR pass paragraph
  gains the pruning promise (representable conversions, the
  negation flip, the orphaned trap), and `air4 ops`'s counter list
  gains traps. `BASELINE.tsv` re-recorded on 13 rows, all AIR
  transfers-after, none risen; no LAIR binding count moved.
### Rung 26

- **Identical-arm collapse (`merge_arms`)**: an `if` whose two arms
  are equal up to renaming selects nothing. Equality is exact
  alpha-equivalence — bindings, ends and join destinations matched
  under a bijection, fresh local names on either side, names defined
  above the arms shared and required to spell alike — so effectful
  arms that differ in one operand or one store are not equal and
  stay. The first arm's bindings and end take the block's place and
  the second arm's subtree leaves with compact, the splice
  cut-elimination already performs for dead joins; the condition's
  now-unused pure definition leaves with the dead-code sweep that
  follows. On the emitted corpus `mergeable` — the `air4 ops`
  opportunity counter, mirroring `misplaced` — reads 21 on input
  and exactly zero on optimize-air output: `mergeable 21->0` over
  634 files. Witness 26a (equal cuts), 26b (equal only up to
  renaming) fail without the pass; the arms are mostly
  elseif-chain tails from the lexer generators.
- **Shared-test factoring (`factor_tests`, witness-only)**: when
  both arms do nothing but test the same condition, the test moves
  above the `if` — a pure primitive running unconditionally is free
  — the arms keep the original branch, and the duplicate definition
  leaves; uses of it in the second arm's subtree name the survivor.
  Only the one-binding form ships: with more arm bindings the
  duplicated work would outweigh the dropped definition. The corpus
  holds no opportunity (pfront never emits a dominating test name
  shared across arms), so the rule is witness 26c alone — two
  `eq(%x, %y)` definitions become one — behind the same flag.
- **One flag, one fixpoint**: `no_tree` sleeps both rewrites; the
  pre-existing passes are untouched behind it. Merge, factor and
  dead-code removal alternate inside `tree_rewrite` because each
  exposes the others' shapes — a splice orphans a condition whose
  erasure aligns two arms, and late scheduling's reordering aligns
  binding lists — and each application strictly drops a block or a
  binding, so the loop terminates on its own. Chain order:
  scheduling, then the tree pass last. Guard witness 26d (arms
  differing in value or in their store) proves the pass declines
  both with and without the flag; oracle 256x each; the suite
  reads 402 programs, 100352 observations.
- **Spec and baseline**: `optimization.md` — the preservation
  sentence gains the equal-arms exception alongside the
  constant-if one, and a paragraph describes both rewrites and
  their fixpoint. `BASELINE.tsv` re-recorded on 10 rows, all
  decreases (LAIR bindings on 8 files, AIR transfers-after on 4,
  two files both), none risen; corpus movement grew
  3075 -> 3124 bindings.

### Rung 27

- **LAIR `.lair` format**: `AIR/specs/text.md` names both `.air` and
  `.lair` (the file header stays the dispatch authority); `air4 lower`
  and `air4 optimize` gain `-o <path>`, writing `<name>.lair` at the
  LAIR stage and `<name>.air` at the IR stage (default output is
  unchanged). Three checked-in fixtures — `AIR/LAIR/tests/{fold,thread,
  dead}.lair` — ride the existing `AIR/LAIR/tests/*.lair` glob in
  `AIR/tests/check.sh`: LAIR passes feed them (fold folds `4+1` to
  `ret 5`, thread drops the `^mid` splice, dead drops `%dead`), fmt
  must print them back byte-identical, and optimize must recheck the
  result. Three `-o` tests pin the written extension and stage.
- **HOSE handler specialization, phase 2 (emit-time)**: a `handle`
  whose body statically performs none of its ops skips
  `__pride_push_handler` (and its producer skips `__pride_complete`) —
  `decl_may_perform`, a memoized AST walk, marks effectful calls whose
  callee can perform, so elision never fires across a call that reaches
  an op (in-progress callees count as performing). A zero-arity
  `perform` lexically inside its innermost catching handle — no
  intervening handle, no adapter/lambda body between (`gen_depth == 0`),
  not itself inside direct dispatch — inlines the arm in place and skips
  the `__pride_perform` chain walk; deeper frames and cross-function
  performs keep the runtime walk. The `pfront_effectinfer`/`purity`
  bitmasks are unusable (the parser sets no effect bit on
  `N_EXPR_PERFORM) and `decl_eff` misses inferred callees — both were
  tried; `decl_may_perform` is the authority.
- **Gate**: witness `260_handler_dead_frame.pie` pins the corpus file
  at one push, one perform and one complete (pre-specialization:
  3/2/3 — one dead frame elided, one direct perform dispatched);
  `direct_perform` lowers to a bare `mul(42:i64, 2:i64)` with no frame
  traffic while `via_callee` keeps the full push/eq/dispatch/complete
  machinery. Corpus counts on the gate's rglob emission (809 pies,
  635 emitted): pushes 62 -> 50, performs 134 -> 123 — both bounded
  away from zero (live frames remain) and below the pre-specialization
  numbers. Elision alone found zero sites on the existing corpus — the
  witness carries the gate number, by design.
- **Baseline**: `BASELINE.tsv` re-recorded — 635 rows, 174 refused.
  Large drops where the machinery collapsed (`e03_resume_kw` 20 -> 2,
  `123_perform_handle_typed` 36 -> 8), the new witness row, and one
  honest rise (`02_algebraic_effects_state_logger` 247 -> 248): the
  direct dispatch inlines an arm that costs one more static binding
  than the `perform` call it replaces while removing the runtime walk.
  Conformance 262/0/29. Spec: `RUNTIME_ABI.md` §4a gains the
  specialization paragraph (frames the walk can see are marked with
  `__pride_get_arm_arg(0)` against their tag list).

## Rung 28 — completeness: every valid `.pie` emits, lowers, optimizes, checks (2026-12-22)

Four commits on this branch: `540b307` (tensor shape, generic binding),
`87ca31b` (float bitcast fallback, arm rewindow, defer trap model, open
ranges), `b79ead4` (cross-module type paths, payload enums through
paths), `874c950` (gate stages the corpus tree).

**Landed fixes**

* `lower_tensor_at`: rank-2 `b` used the outer count for both levels;
  `rinner`/`cols` now come from the right ranks (`tn01_tensor_shapes`).
* `instantiate_generic`: the binding tables were declared
  `char[MAX_TPS][16]` but written flat with stride 16 — C3 lays the
  first bracket innermost, so lookups read stride 8 and saw phantom
  empty bindings (gn01's conflict/too-many). Declared `char[16][MAX_TPS]`.
  `MAX_TPS` 8 → 64: instantiation appends the enclosing tp entries
  before the inner rebinding (6+6 for `Six`), which tripped the cap
  inside `ty_from_node`'s applied-generic path. Untyped literal
  arguments now adopt the shape-bound slot type before the i64 default.
* No-text floats: format into `char[512]` first (C3's snprintf bounds-
  trips on the would-be length — DBL_MAX needs 309 digits past
  `Val.name`'s 96, crashing pfrontc on `stdlib/io.pie` and
  `stdlib/math/exp.pie`); oversized values emit
  `bitcast(<bits>:i64) : f64` — AIR has no exponent literal.
* Handler arms: `arm_rewindow` keeps the last `np+1` binders so fx01's
  `St.get u k` (dummy binder the front end accepts) dispatches with `k`
  last; all three arity sites.
* `defer`: any non-pure deferred body (c17's `defer { x = 7; }`) takes
  the same trap-in-unreachable-continuation model as deferred calls.
* Range indices: `agg_access` accepts `child_count >= 1` — open `lo..`
  takes the container length for the missing bound, `NF_INCLUSIVE` adds
  1 to `hi` (sl03).
* `resolve_path_type`: flatten an `N_MODULE_PATH` head
  (`str.string.String` parses as `[module-path, String]`), walk the
  bucket when the head collides with a builtin (`str` type vs `str`
  module), descend intermediate segments with a flat-export probe, and
  when the head never entered the scope walk the longest module prefix
  through the loader (locate first, load on demand) with a
  loaded-`prefix.*` submodule sweep (`vec.Vec` lives in `vec/vec.pie`).
  A scope-module miss no longer errors E3004 immediately — the loader
  walk and in-scope fallback still run (erroring here refused
  75_local_shadows_module and 96_session).
* `ty_from_node` N_TY_PATH: payload enums through a path lay out via
  `agg_build_decl` like the plain `N_TY_NAME` branch (tag-only stays
  i32) — `opt.option.Option` refused here while the identical name
  worked. All 15 stdlib ty-path refusals now lower (sys, crypto, diag,
  encoding, str, fs, llvm, net, option, os, pride, target, time, tui,
  unicode).
* Gate (`tests/opt/gate.py`): stages the corpus tree instead of one
  file per run — sibling modules resolve next to their importers, so
  multi-module programs stopped false-refusing (tokei/scanner,
  legacy/tests/modules/*/main.pie).

**Gate movement** (opt-gate, `tests/opt/BASELINE.tsv` regenerated only
when rows moved): emitted 635 → 644, refused 174 → 165.
Coverage 498/498; conformance 262/0/29; full `make test` green.

**Refusal ledger** (`tests/opt/known.tsv`, 152 rows): every
front-end-negative fixture in the gate corpus (errors ≥ 1 — fuzz,
grammar stress, deliberate diagnostics cases) is pinned — if one starts
emitting, the stale-known check fails the gate. The corpus used to carry
165 refusals = 152 ledgered negatives + **13 air4 gaps**; phases 1–3
closed every gap site and `opt-gate` now reports `emitted 657 (152
refused, 0 ledgered)` — the ledger is the whole refusal set. The gap
table as it stood:

| Gap | Sites |
|---|---|
| F2 extern/aggregate globals | `eg01_extern_global` (`global without an initializer`), `stdlib/io.pie:528` (`aggregate global write`) |
| F6 fnptr through globals | `fp01_raw_fnptr` :11246 (`identifier is not a local binding`) |
| F7 pride clause shape | `examples/pride/make_any_computer_nerd_go_crazy{,_tiny}` :12152 |
| F8 varargs | `examples/tokei/{main,report,selftest,walker}` :12789 (`ty-infer` parameter type) |
| F9 asm | `kernel`, `fs02_naked_start`, `mini_os`, `asm01_inline`, `asm02_multi_out` (`expression ... : asm`) — needs air.md + parser + verifier + writer |
| F12 stdlib lower failures | L005 ×4, L012 ×3, `hash`/`auto_hash` (`expected i64, got i8`) — not in gate `EMIT_DIRS`, tracked here |
| Type-API standalone stubs | 23 stdlib files (ty-path/ty-infer/aggregate-field classes, `EMIT_DIRS`-external) — inspect before stub-vs-ledger decision |

F9/F2/F8 extended the checked language (air.md forbids asm, extern data,
varargs today) and needed spec answers before emitter work; F6/F7/F12
were emitter gaps. All of them closed on this branch — phase 1
(`9f1d296`), phase 2 (`feb9424`, `c38c07c`), phase 3 below.

**Phase 3 — F12 stdlib lower failures + the type-API sweep.** L005
(exponent `e`/`E` text in a no-source literal: `Lexer::number()` stops
after the fraction — diverted to the `%.15f`+bitcast fallback); L012
(−0.0 through the same path took `neg = av < 0.0` false and folded to
`0.0` — now a signbit `bitcast` before `neg`); P006 (`val_str` printed
the untyped value tuple lowering hands it with no type suffix — bare
`18446744073709550542` in `fmt/float.air` — defaulted to `:i64`);
`auto_hash`'s `expected i64, got i8` (a global write took the RHS at
face value — now `coerce()`d to the global's type, as a local write
already was); the duplicate `def @NR_KILL` that failed `air4 check` on
`os/linux.air` (the gdef memo's 96-slot table overflowed on a 915-def
module — now a heap list); and the six module files that refused with
`field access is not yet lowered to AIR 4 (aggregates need
elaboration)` — the base was the trap-join literal an int→ptr cast
leaves in its continuation, and a literal base now carries its pointee
layout the way a name's does (the trap still runs first; the field read
sits in the unreachable continuation, as the name case did).

**Compile-time tail — the LAIR round loop.** `air4 optimize` spent
11–16 s on `tests/exec/53_do_while_foreach_str.air` (291 lines, 91
bindings) and 7.6 s on the pride example — and produced nothing:
`forward_memory` re-counted a store-forwarded load on every round even
when its in-block uses were already rewritten (the load is kept for its
outside uses, so `replace_uses` found nothing to do), `progress` never
fell false, and the round loop spun until the 64M work meter died —
exhaustion discards the candidate, so the whole run was a no-op.
`replace_uses` now reports how many uses it actually rewrote and both
forwarding paths claim `forwarded` only for real work. do_while:
11–16 s → 7 ms; pride: 7.6 s → 2.1 s; corpus optimize 47.3 s → 29.9 s
(−37%); every optimized file still verifies; one baseline row moved
(pride opt 1770 → 1736).

**AIR-pass tail — conv-use snapshot.** `optimize-air` spent ≈8 s each on
`legacy/tests/air3/prog_fs/fs03_own_runtime.pie` and `prog_os/mini_os.pie`
(~45% of the stage): `transform`'s per-binding `conv_use_reachable` walk
re-scanned the block's Join/If subtree for every def — fs03 ran 134M
`conversion()` checks, ≈60% of the wall in `string::compare`. Since the
binding loop decides against later conversions' **original** arguments
and children are transformed only after the block finishes, one
`collect_conv_operands` snapshot at block entry is exactly equivalent
(and `depth>64`/failed charge still keep every def). Measured: fs03
7.84 s → 0.55 s, mini_os 7.96 s → 0.58 s, corpus optimize-air stage
26.5 s → 7.0 s, outputs **byte-identical**, suite 403/100,352 PASS.
Remaining tail: `used_in_subtree` (16.5K subtree scans in
`remove_dead`/join-param rebuild), `reassociate`'s linear `previous`
scan, and pride's ≈11M range-map `string` `find`s (key interning).

**EMIT batch mode — `--batch <list> [--jobs N]`.** The per-file EMIT
floor (≈42 ms: the implicit ~173 KB stdlib chain re-parsed every run,
plus theory init/sema) × 1,367 corpus files ≈ the 84 s EMIT stage.
`--batch` parses that chain **once** in the parent (`cs_prewarm` +
copy-on-write `fork` per file) and takes a TAB `src\tdst` list, so the
corpus is never written in place. Verified byte-identical to per-file
mode on **all 1,367** files (`.air` bytes + refusal/no-`.air` agreement)
plus a 17-file single-file spot check; `make test` green. Wall:
84.3 s serial-per-file → 59.0 s batch-serial (1.43×) → **29.7 s at
`--jobs 8` (2.84×, dual-core bound: 59/2 ≈ 29.5)**. Two traps the
implementation routed around: (1) `--emit-air4` silently ignored `-o`
before this work — output always landed beside the source — so the
emitter now honours `out_path` (single-file `-o` and batch dsts); (2) a
`fork`ed child inherits the parent's list `FILE`, and glibc's exit-time
stdio cleanup seeks the **shared** kernel offset, rewinding the parent's
`fgets` (children re-read lines → runaway spawning); children now
`fclose` the list on entry. Batch exit code = max per-file code
(`finish_run`: 2 errors, 3 air-stage failure, 1 warning).

**E-graph direction — measured split decision.** (1) *PNode-level
widening* of the theory `Saturator` over ordinary expressions: **not
taken**, on measurement. Raw `.air` does carry algebraic residue —
2,636 `add(x,0)`, 155 `mul(x,1)`, 19 `x-x` across 635 of 1,187 files;
`42_opt_algebraic` itself emits `add(0:i64,0:i64)` (SCCP substitutes
literals after the fold passes have run) — but `air4 optimize` closes
**all of it**: 635/635 files → **0** residual identities after the C++
rewriter (`simplify()`: zero/one/same-operand folds + commutative
canonicalization + const fold). AST-level saturation would add compile
time for byte-identical end output. (2) *LAIR-level e-graph* in
`air4 optimize`: **taken**. `optimize_function`'s round loop
(`thread_jumps` → `Facts` → `clean_block`) is the destructive-rewriter
class this project already lost 11–16 s to — `forward_memory` exhaustion
discards the entire candidate. Design: **per-block** e-graph — hashcons
over `(op, width, canonical arg classes)`, union-find + congruence
rebuild (CSE for free), saturation under a builtin rule set, extraction
by instruction cost, **strict per-function node budget charged to the
existing `Meter`**; on a budget miss the block falls back to today's
`clean_block` path (never discards the run). Soundness is *better* here
than at the AST: LAIR arithmetic wraps via `mask(width)` and traps are
explicit blocks, so assoc/comm/distributivity are modular-arithmetic
sound — the untyped AST stage could not admit them. Floats gated by
`is_float_width`. Wiring: new stage in the round loop behind
`OptimizeBudget::no_egraph`, `OptimizeReport::egraph` counter.
**Landed.** `egraph_block` runs per block after `clean_block` each round:
hashcons over `(op, width, canonical arg classes)` + union-find with
congruence rebuild, saturation (identities, wrapping const-fold, `x-x`,
`eq/ult` same-class, right-association of nested add/sub/mul chains),
extraction by representative substitution (literal > param > earliest
binding; conversion/width-annotated uses keep their binding, as in
`clean_block`). Cap: 4,096 nodes / 30 rounds per block — a cap
abandons that block with `clean_block`'s result intact, never a partial
rewrite. Results: AIR suite **403 programs / 100,352 oracle
observations PASS**; corpus `air4 optimize` over all 1,187 files —
**7 improved, 0 worse, wall 26.8 s → 26.9 s (+0.4%)**, every changed
output re-`check`s; opt-gate movement **4661 → 4667**, baseline still
ok. The flagship catch in real code (`sct_termination`):
`%m = add %n,1; %t = sub %m,1; call @shadow(%t)` → `call @shadow(%n)`
— the reassociate→fold→identity chain clean_block's source-order visit
cannot make.

**Type-API standalone stubs — inspected, no decision owed.** The 23
files the G2 table pointed at (ty-path/ty-infer/aggregate-field classes)
are gone with the fixes above plus `b79ead4` (all 15 stdlib ty-path
refusals lower). Full-stdlib verification, standalone: 261/261 `.pie`
emit with `errors: 0`, every `.air` passes `air4 check` **and**
`air4 optimize`, and no file lowers zero functions — nothing to stub,
nothing to ledger.
