# The Pride theory layer — complete feature documentation

One page describing **every feature** implemented under `pfront/theory/` — the
analysis/rewrite/type-system layer of the Pride front end (`pfrontc`). Covers
HOSE, unrestricted MSP, the TRS stack, and everything else, with the module
that implements it, the papers it follows, its wiring in the pipeline, and its
diagnostic codes.

Sources of truth: the file headers in `pfront/theory/**` (each cites its
papers and its exact behaviour), `pfront/theory/theory_check.c3` (the
pipeline), `docs/design/HOSE_AND_EFFECTS.md` (the runtime half of HOSE), and
the spec sections referenced by the code (§14 UB, §16 rewrite values,
§18/§20 MSP).

---

## 1. What the theory layer is

- **Advisory.** Pride is gradually typed; no theory pass rejects a program.
  Passes report diagnostics (W = warning, N = note, E = hard error — hard
  errors come only from the sort-level checker and a few mandatory-semantics
  steps, never from an analysis). "Every fact an analysis computes is an
  OPTIMIZATION OPPORTUNITY, never a reason to refuse the program."
- **Untyped substrate.** Everything operates on the resolved PNode AST — no
  typed IR is required.
- **Fast by default.** O(N) walks, bounded budgets everywhere: fuel on
  rewriting, depth caps on walks, clause/atom budgets in subtyping, path caps
  in symbolic execution. A bound being hit is *reported*, never silently
  truncated into a wrong answer.
- **Wired as one pipeline.** `theory_check::TheoryPipeline` (in
  `theory_check.c3`) owns every submodule, runs them in dependency order, and
  `report()`s them as a unit. `pfront_main.c3:compile_one()` constructs one
  pipeline per file. `--no-theory` skips the analysis surface; dialect
  elaboration (§4 below) is mandatory semantics and still runs.

### 1.1 PART A — the gradual (sort-level) checker

`theory_check.c3` PART A. Instead of Hindley-Milner principal types, every
expression gets a coarse **sort**:

```
Unknown · Scalar · Aggregate · Pointer · Callable · Effectful · Never
```

Sorts form a lattice with `Unknown` as top, using the gradual-typing
**consistency relation `~`** — reflexive and symmetric, *deliberately not
transitive* (`Int ~ Unknown` and `Unknown ~ Bool` must not give `Int ~ Bool`).
Consequence: an under-annotated program produces no diagnostics, yet genuine
sort-level contradictions are still caught (calling a scalar, indexing a
function, branching on an aggregate, dereferencing a non-pointer) — which is
why this pass is on by default while `--strict-types` is not.

### 1.2 Pipeline execution order (TheoryPipeline.run)

The order is load-bearing (staging before rewriting; optimization after every
analysis; verification after every transformation):

| # | step | module |
|---|------|--------|
| 0 | feature scan + convention audit (pass skipping, report) | bridge |
| 1 | dialect elaboration (mandatory) + effect-op registration | irdl, modal |
| 2 | staging soundness walk | msp |
| 2a | μ-types, IRDL-SSA constraints, delimited continuations, record lattice, Maranget matcher, hereditary substitution, CMTT meta, UB lattice, stratification, closure analysis, CPS, NbE, linearity, symbolic execution, qualifiers (facts only), commutativity, session types, size-change, dataflow, SSA plan | (see §3–§7) |
| 2b | CMTT judgment (subsumes the operational check with contexts/kinds) | cmtt |
| 2c | handler coverage + effect rows | effcont, effects |
| 2d | generic instantiation census, then polymorphism *solving* | effects, poly |
| 2e | bidirectional modal typing (box types become inferrable) | bidi |
| 2f | principal-type effect inference over rows | rowinfer |
| — | snapshot (before) | verify |
| 3 | PGL decision trees built from patterns **as written**, then TRS rewriting **only at `|>` sites** | irdl/pglcert, rwsite |
| 3b | `comptime` forcing + partial-evaluation specialization | stage |
| 5 | continuation-tree build + normalisation (scoped effects) | modal |
| 6 | explicit-UB accounting | ub (effects) |
| 7 | gradual sort check | theory_check PART A |
| 7b/7c | IRDL traits; PGL certificates (exhaustiveness/redundancy) | irdlverify, pglcert |
| 7d | semantic-subtyping match refinement | subtype (+ engine) |
| 7e | abstract interpretation (intervals/signs/nullness) | absint |
| 7e-bis | liveness + semi-pruned classification | live |
| 7f | **the optimizer** (consumes every fact above) | opt |
| 8 | handler-arm linearity for scoped operations | modal |
| 9 | verify — snapshot diff catches a bad rewrite at the rewrite | verify |

The driver calls `finalize_quals` again after its post-theory SCCP/const-fold
so purity facts describe the *final* program.

---

## 2. HOSE — Higher-Order & Scoped Effects

HOSE is Pride's effect model, in two halves that compose:

### 2.1 The language half (theory side)

**Scoped effects** (`theory/meta/theory_modal.c3` PART A). An ordinary
algebraic effect operation takes values and returns a value. A *scoped*
operation takes a **computation**: `catch`, `bracket`, `local`, `nursery`,
`with_timeout` delimit a region rather than occurring at a point. Their
continuation therefore splits into an inner part (`k_in`, inside the scope)
and an outer part (`k_out`, after it) — that split is precisely why scoped
effects cannot be encoded as plain algebraic operations.

**Continuation-tree algebra** (`theory_modal.c3` PART B). Scoped computations
are an explicit normalising tree:

```
T ::= Leaf(e) | Node(op, k_in, k_out) | Seq(T1,T2)
    | Fmap(f, T) | Fuse(T_in, T_out) | Abort(e)
```

Functorial rewrite rules: identity elimination (`Node(op,k,Id) ↦ k`),
fusion (`Fmap` into `Node`), fuse/Fmap exchange, dead-scope pruning
(`Node(op,Abort(e),k_out) ↦ Abort(e)`), Seq associativity. **When a tree
normalises to one whose `k_out` is `Id`, the whole scope lowers to direct
calls — no prompt installation, no stack slicing at runtime.** The
`TheoryPipeline` builds and normalises the tree (step 5, 16 rounds).

**Plain algebraic effects** (`theory/effects/theory_effects.c3`): row-based
effect types `![IO, State]` (closed) and `![IO, ..r]` (open) with unordered-row
unification (`r := [State]` solving, occurs check), handler coverage
(residual row after handling; uncovered operations reported W4070–W4072), and
generic monomorphisation that is row-aware.

**perform/resume discipline** (`theory/effects/theory_effcont.c3`): a lexical
model of the delimited continuation stack per function — handler entry pushes a
prompt, *arm* entry pops it (a deep handler re-handles only the continuation,
never the arm body), lambda bodies are fresh frames. `resume` is counted along
every path: 0 = abort arm, exactly 1 in tail position = **tail-resumptive**
(NF_TAIL — the backend lowers it as a call), ≥2 or in a loop = **multi-shot**
(the continuation is copied). Diagnostics W4180–W4187: unhandled perform,
call-carries-effect hints, multi-shot notes, `resume` outside an arm,
`resume` escaping a closure, dead arm, arity mismatch.

**The runtime half** is documented in `docs/design/HOSE_AND_EFFECTS.md`:
`compiler_rt.c` §4 implements a hybrid **fiber + prompt engine** (26
`__pride_*` exports: handler frames via getcontext/setcontext, stack
snapshotting for delimited continuations, fiber spawn/resume/yield via
ucontext, prompt install/unwind, split/fuse continuation halves, dynamic-wind
thunks, `local_bind`/`local_get` reader environment, evidence stack for
effect-row polymorphism) — callable from Pride through
`stdlib/pride/effects.pie`, plus the `stdlib/effect_async/` structured-
concurrency library (nursery, timeout, bracket, fiber pool, epoll/uring
handlers). Known runtime limitations (handler-arm outer-local mutation,
nested inline `handle` syntax, untested fiber path) are listed there.

> Status note (from the 2026-10-01 audit, still true in code): the
> continuation tree built by `theory_modal` has **no consumer** in AIR/PEAR
> or the generated HOSE runtime yet — the tree is built, normalised, and
> reported; the native emitter does not implement handlers and falls back.

### 2.2 Related effect features

- **Deep vs shallow handlers** — deep handlers reinstall themselves in the
  continuation; shallow handlers do not; `forward` relays outward; `abort`
  discards the continuation (Kammar/Lindley/Oury model, tracked per arm).
- **CPS** (`theory/effects/theory_cps.c3`): Danvy–Filinski one-pass
  call-by-value CPS into an explicit continuation IR (Kennedy 2007) —
  *administrative redexes are never built*. Tail position branches straight to
  `k`; value position introduces `letk` joins only when there is something to
  join; loops become continuations (`continue` jumps to `loop`, `break`/`return`
  to `k`); lambdas/handler arms are `letf`; `perform`/`resume` are applications
  of the effect operation with the current continuation. Analyses + rewrites
  run on the resulting terms (W4200/N4201/N4203), including contification
  candidates.
- **Explicit UB** (`theory/effects/theory_ub.c3`, spec §14): the
  Lee/Kim/Park/Song poison lattice — DEFINED → POISON (UB *if used*) → UB
  (immediate, `ub!`). Sources: `poison` literal, shift by ≥ width or by a
  negative amount, any POISON operand. Uses that demand a defined value —
  branches, derefs, call args, returns, divisors, memory writes, assert
  operands — promote to UB and report origin (W4140/W4141/N4142).
- **Linearity / ownership** (`theory/effects/theory_linearity.c3`): the
  linear-logic disciplines (linear/affine/relevant/unrestricted) applied to
  the one resource that is linear by construction — the result of `alloc`.
  Flow-sensitive, statement-ordered, alias-aware (`let q = p` shares the
  resource), `defer`-aware, loop-sensitive (body analysed twice). Reports
  double free (W4160), use after free (W4161), leak (W4162), plus
  move/affine-sink notes (N4163–N4165, W4166). Functions named
  `free_*`/`close_*`/`drop_*`/`move_*`/`take_*` are treated as affine sinks.

---

## 3. Multi-stage programming (MSP) — and why it is "unrestricted"

**`theory/meta/theory_msp.c3`** implements Taha/Sheard-style staging on the
CMTT model. Features:

1. **Stage lattice** — stage levels with `quote`/`stage`/`splice` boundaries
   and well-stagedness checking. A splice at stage 0 (no surrounding
   quotation) is a hard error, not a warning.
2. **Cross-stage escape detection** — a variable bound at stage L referenced
   at a different stage without passing through a box is the unsoundness this
   catches (E3200–E3202). This is *the* soundness property of staged
   programming: without it a quotation could smuggle a stage-L variable into a
   stage-L+1 context where it does not exist yet.
3. **Quote hash-consing** — identical quotations share one canonical AST, so
   quote equality is a pointer compare.
4. **Open-code matching** — stage-L macros inspect and rewrite code destined
   for stage L+1, binding spliced subtrees (`~body`).
5. **Level shifting** — renumbering a fragment's stages when it is spliced at
   a different level.

**"Unrestricted" MSP (spec §20).** The stage discipline has one deliberate,
documented hole: the *reification sigils* `~Tree e`, `~Data e`, `~Bytes e`
share the `N_EXPR_QUOTE` node kind with `quote`/`stage` but are **not a
staging construct** — they reify an expression that is *already in scope* as
a tree / raw data / bytes; they do not defer evaluation. Treating them as a
stage bump made spec §18's own example (`let node = ~Tree (x + y * z)`) an
error — every outer local reported as a cross-stage escape (E3202) — which was
a false positive: `x` must be *nameable* here, not evaluated later. So sigils
walk their body **at the current stage** and bump nothing; only `quote` and
`stage`, which really do defer, bump. The result: reification can reference
anything in scope — the MSP stage is deliberately unrestricted. (Sigils are
still interned into the quote-sharing table, at the current stage.)

**CMTT, the typing side** (`theory/meta/theory_cmtt.c3` +
`theory_cmtt_meta.c3`; Nanevski/Pfenning/Pientka TOCL'08): the judgment

```
Γ ⊢^E e : □_{Γ'}^{L'} τ   at   L
```

a **contextual box** `□_{Γ'}τ` = open code of type τ well-typed in recorded
context Γ' (plain `□τ` "closed code" is too restrictive for staged
programming). A kind system keeps boxes from being applied like functions and
levels from appearing where types belong; the four structural rules (box
intro/elim, splice, run) carry their side conditions. `theory_cmtt_meta.c3`
adds the modal context Δ of meta-variables `u::A[Ψ]` and the **simultaneous
substitution** σ with domain Ψ — hereditary substitution is what makes CMTT
typechecking decidable (Thm 5.2).

**Staged partial evaluation** (`theory/meta/theory_stage.c3`): MSP is only
useful if stage-0 code actually *runs*. Binding-time analysis classifies every
expression STATIC (all inputs static, operation total) or DYNAMIC; static
subexpressions are evaluated, dynamic ones are **residualised** with their
static parts folded — `power(3, x)` specialises to `x * (x * (x * 1))`. The
interpreter is small and total: fuel on every reduction (divergent stage-0
code is a diagnostic, never a hung compiler), no heap/pointers/IO, proper
shadowing. `comptime` blocks are forced here, static loops unrolled.

**Companion meta-theory** (all in `theory/meta/`):

- `theory_hered.c3` — **hereditary substitution** (Watkins et al. 2002;
  Harper/Licata 2007) as a real decision procedure for **βη-equivalence of
  Pride's functional fragment**: Pride expressions translate to de Bruijn
  terms in a hash-consed store; substitution reduces every redex it creates
  *on the fly* (termination via the simple-type metric); δ-rules for literal
  arithmetic; modal β (splice(quote e) → e) and modal η; η-contraction at
  construction. Everything imperative becomes an **opaque leaf** keyed by its
  AST node — equal only to itself, keeping every judgment sound. Equivalence
  is index equality in the store (N4270 diagnostics).
- `theory_nbe.c3` — **normalization by evaluation** (Berger/Schwichtenberg
  1991): `reify(eval(e, ρ))` over the domain LIT | LAM⟨node,env⟩ | NEU. The
  λ-calculus core computes; everything else is neutral (kept, normalised
  underneath, evaluation order preserved).
- `theory_term.c3` — the shared **hash-consed term substrate**: structural
  hashing (position-insensitive), structural equality (hash is a filter, never
  a proof), interning (term equality = pointer compare, which non-linear
  pattern matching depends on), capture-avoiding substitution with depth
  guard. Every rewrite/match/dialect feature below sits on this.
- `theory_poly.c3` — **polymorphism solving** (beyond the census): unification
  of declared parameter types against call-site arguments produces a
  substitution, applied to build a *real* monomorphic signature per instance;
  capture-avoiding by binder identity (not name); escape detection for
  parameters inferable from no argument; bounded cloning against
  `f<T> → f<List<T>>` divergence.
- `theory_quals.c3` — **interprocedural qualifier inference** (Foster/
  Terauchi/Aiken lineage) by whole-program fixpoint over the call graph:
  effect facts with the *reasoning node* attached (writes/reads global,
  writes param, perform/syscall/asm/atomic, allocates fresh identity, unknown
  callee, impure callee, loop, recursion), parameter written/escaping facts.
  Results are written back as `NF_PURE_FN` — the commutativity analysis and
  the optimizer both consume them. Diagnostics W4220–W4223.

---

## 4. The TRS stack — term rewriting, confluence, saturation

Pride has a *full* rewriting stack, four layers deep:

### 4.1 The engine — `theory/rewrite/theory_trs.c3`

A confluence-aware, terminating term rewriter over AST fragments. Rules come
from `rewrite { lhs ↦ rhs }` blocks and `rule` declarations. Four structural
accelerations: a **worklist** of changed subterms only; a **discrimination
tree** keyed on the subject's top symbol (2–3 candidate rules tested instead
of all N); **hash-consing + memo table** (each term's normal form computed
once, shared); pre-analysed rule keys with a **left-linear fast path**
(non-linear patterns exploit interned pointer identity). **Termination is
guaranteed by fuel** — deciding TRS termination is undecidable, so the honest
options were "bound it" or "hang"; running out is a diagnostic. **Confluence
is checked, not assumed**: `critical_pairs()` finds rule pairs whose LHSs
overlap (the source of order-dependent behaviour) and reports them.

### 4.2 The theory — `theory/rewrite/theory_trs_proof.c3`

The engine is bounded; this file upgrades "bounded" to *proved*:

- **Termination via LPO** (lexicographic path order): a rule l → r is
  oriented when l >lpo r under a strict precedence on function symbols; LPO is
  a simplification order, so an all-oriented system terminates for *any*
  strategy, without fuel. The precedence is not guessed — the rules
  themselves induce constraints (root(l) > every non-root symbol of r),
  topologically sorted into ranks; a constraint cycle means no such LPO
  exists and those rules stay unproven.
- **Confluence via critical pairs + Newman's lemma**: overlap of
  (variables-renamed-apart) rules at a non-variable position yields the pair
  ⟨r1σ, l1σ[r2σ]⟩; terminating + all pairs joinable ⇒ confluent, so `|>` is
  order-independent. A non-joinable pair is printed as a witness. **Guarded
  (conditional) rules are reported "not decided", never claimed confluent.**

### 4.3 Rules as values — `theory/rewrite/theory_rwsite.c3` (spec §16)

Rewrite rules are **first-class values**: built by a `rewrite` block or `rule`
declaration, composed with `++`, applied **only** where written —
`expr |> r` (one pass) or `expr |> r*` (to fixpoint). Nothing else in the
program is touched. This pass is the evaluator for that little language:
it walks with a scope of rule-valued bindings and replaces each `|>` node by
the rewritten operand. Before first application a set is analysed (LPO,
critical pairs, confluence — §4.2) and the verdict is reported *at the
definition*. (Scoping is the semantics: the previous global-rewriter design
fired rules inside their own definitions and unrelated functions — on the
spec's own example `x + 0 ↦ x` degraded to `x ↦ x`.)

### 4.4 Equality saturation — `theory/rewrite/theory_egraph.c3` + `theory_eclass.c3`

An **e-graph** (Willsey et al. "egg") keeps every equivalent form
simultaneously: e-classes of e-nodes (children are class ids, not terms),
congruence maintained incrementally by worklist-bounded rebuilding after each
merge, union-find with path compression + union-by-rank, hashcons O(1) node→class
lookup. **Equality saturation** runs every rule everywhere, *adding*
equalities rather than replacing terms, until fixpoint or bound; extraction
then picks the cheapest representative per class (cost model is a parameter;
AST size default). Why it matters: `(a * 2) / 2` reaches `a` only if both
`x*2 ↦ x<<1` and `(a*b)/b ↦ a` stay alive — a destructive rewriter that
shifts early is stuck. E-class analyses (egg §4): the **constant analysis**
is wired at `make`/`join`/`modify` — literals make classes constant, all-constant
children fold (δ), merges join constants, and a `const c ⊔ const d` merge is
the e-graph proving `1 = 0`: reported W4034 at the `|>*` site (error under
`--strict-types`), never extracted. The contradiction literal is *added* to
its class so extraction picks it.

### 4.5 The fixpoint optimizer — `theory/rewrite/theory_opt.c3`

Runs last among analyses (step 7f) so it consumes every fact upstream.
Passes, in `OptPipeline.run` order: constant folding (arith/cmp/logic/bitwise/
cast over literals) → algebraic identities (x+0, x*1, x*0, x−x, x&x, x|0,
x^x, x/1, x<<0, boolean forms) → branch folding (`if true/false` collapses,
including branches decided by the abstract interpreter) → dead code
elimination in three notions (unreachable-after-terminator, useless pure
expressions, dead stores) → copy propagation → CSE within a block.
**Purity is the interlock**: `is_pure` answers only "definitely no side
effects" — calls, assignments, asm, volatile, performs are impure and never
removed.

### 4.6 Commutativity / CALM / CRDT — `theory/rewrite/theory_crdt.c3`

The CALM question (Hellerstein & Alvaro 2010): which parts of a program are
*order-insensitive*? Per statement: effect summaries over locations
`VAR(b) | HEAP(b) | WORLD` (pure-callee facts from `theory_quals`; barriers:
return/break/continue/perform), then RAW/WAR/WAW statement dependence →
dependence DAG → longest chain = minimal ordered prefix. Loop iterations that
pairwise commute make the accumulator a **CRDT** (Shapiro et al. 2011) —
classified into G-set, PN-counter, LWW-register, MV-register, OR-Set, RGA, or
non-commutative — and the loop may be split, reordered, vectorised or run
distributed without coordination. Non-monotonic ops need coordination
(N4230/N4231).

---

## 5. Type systems (`theory/types/`)

- **`theory_setops.c3`** — the **Boolean algebra of types** everything rests
  on: atoms vs union/intersection/negation nodes, normalisation to **DNF**
  (sorted, deduplicated, complement pairs → ⊥), difference A∖B, De Morgan,
  double-negation, distributivity. Separate representation from the AST arena
  so normal-form junk never pollutes it. (Frisch/Castagna/Benzaken 2008;
  Hosoya/Vouillon/Pierce 2000.)
- **`theory_subtype.c3`** — **semantic subtyping by reduction to emptiness**:
  `A <: B ⟺ ⟦A ∩ ¬B⟧ = ∅`. DNF insertion removes duplicate/subsumed clauses
  before they consume the clause budget; complete for atoms/products/negation,
  **conservative for arrows** (answers "not a subtype" when it cannot prove —
  a false negative rejects a valid program; a false positive miscompiles).
  Audits disable DNF proofs on failure — the driver fails conservatively
  rather than trusting a broken normalizer. Also the **match refiner**: match
  arms whose pattern type cannot overlap the scrutinee.
- **`theory_subtype_engine.c3`** — the **atom-level emptiness decision
  procedure** (the half the DNF layer lacks): primitives/nominals disjoint;
  products `(a×b) ∧ ¬(c×d)` via projections; arrays `[a∧b]`; options; closed
  records fieldwise; arrows `(d→c) ⊆ (d'→c') ⟺ d' ≤ d ∧ c ≤ c'` with the
  FCB splitting rule. Undecidable cases return **UNKNOWN** — a third value,
  counted and reported, never a guess (μ-vars and open records are UNKNOWN by
  construction).
- **`theory_subtype_full.c3`** — the FCB **extensional interpretation**:
  emptiness over products/records/arrays/options/arrows with contra/covariant
  projections; conservative under malformed stores, budget exhaustion,
  recursion cutoffs — uncertainty never becomes an emptiness proof.
  `verify_semantic_laws` runs a bounded regression matrix.
- **`theory_mu.c3`** — **iso-recursive μ-types**: contractivity (every
  recursive occurrence guarded by a constructor; `μα.α` is rejected), one-step
  unfolding with De Bruijn shift, coinductive subtyping with the **assumed-pairs
  memo** (Park's principle) plus a step budget. (FCB §5.3; Brandt/Henglein.)
- **`theory_records.c3`** — **record type lattice** (Castagna et al. ICFP'23):
  width + depth subtyping, field intersection.
- **`theory_rowinfer.c3`** — **row polymorphism** for effects/records
  (Wand/Rémy): principal-type effect inference over open rows.
- **`theory_bidi.c3`** — **bidirectional typing** (Pierce/Turner): check ↔
  infer modes; makes modal **box types inferrable**, not just checkable.
- **`theory_stratified.c3`** — **stratification of type definitions** (the
  Martin-Löf universe / Coq positivity analogue for a systems language): a
  definition graph over all nominal declarations with VALUE / GUARDED / ALIAS
  edges and polarity; Tarjan SCC → strata = layout-computation order;
  NF_RECURSIVE_TY flags forward-declare-needed families. Well-foundedness:
  alias-only cycles expand forever (E4240 — nothing else caught
  `type A = B; type B = A`), by-value cycles through enum variants (N4241),
  negative-position recursion = not strictly positive (N4242), guarded-ness
  lint (W4243).
- **`theory_session.c3`** — **binary session types** (Honda/Kubo/Vasconcelos
  1998; Gay & Hole 2005): the coinductive protocol grammar
  `!a.T | ?a.T | +{...} | &{...} | end | μx.T`, **duality**
  (`!a.T ↔ ?a.dual(T)`, `+ ↔ &`, `μx ↔ μx.dual`), and **coinductive
  subtyping** contravariant in receives / covariant in sends / width-sub on
  choices — dual channels compose deadlock-free (W4260–W4262).
- **`theory_sct.c3`** — **size-change termination** (Lee/Jones/Ben-Amram
  POPL'01): per-call-site SCGs (">"/"≥"), composition to a closure, program
  terminates iff every idempotent SCG has a strict self-edge (Thm 4). The
  "smaller" relation is the hard part and is done right: pattern-subterm
  binders are strict descent; `n − k` counts only under a *lower-bound guard*
  (`if n <= 0 return`, `while n > 0`); `n/k`, `n>>k` need `n ≥ 1`;
  identifiers resolve by binder, shadow-safe; assigned binders are never
  trusted. Verdicts: guaranteed-nonterminating cycle (W4150), proved
  terminating with reasons (N4151), not proved with the blocking cycle named
  (N4152).

---

## 6. Lowering & IR (`theory/lower/`)

- **`theory_irdl.c3`** — **IRDL dialects** (after MLIR, Fehr et al. 2022): a
  program may *declare* opcodes (`dialect GpuD … opcode gadd`) and lowering
  rules (`irdl  GpuD.gadd [a,b] ↦ a + b`); uses are validated against the
  registry (unknown dialect/opcode, arity — E3219) and lowered by template
  substitution **to a fixpoint** (a dialect may lower into a lower dialect).
  Elaboration is mandatory semantics — it runs even under `--no-theory`.
  PART B is **PGL** (Pattern Generation Language): many clauses compiled into
  one shared-test decision tree (Maranget's algorithm).
- **`theory_irdlssa.c3`** — **IRDL-SSA constraints**: constraint variables as
  type *sets*, `any_of / all_of / is / any / parametric`, equality collapsed by
  union-find; operand signatures verified against compiled specs. Advisory.
- **`theory_irdlverify.c3`** — **IRDL traits**: SSA_FORM, DOMINANCE
  (Cooper-Harvey-Kennedy iterative), SINGLE_BLOCK, TERMINATED, TYPE_MATCH,
  COMMUTATIVE, IDEMPOTENT, PURE, ISOLATED — declared, not hard-coded, so
  `opcode gadd : Commutative, Pure` buys verification *and* canonicalisation.
- **`theory_pglcert.c3`** — **PGL certificates**: exhaustiveness with a named
  counter-example witness and per-clause reachability. Recognises wildcard
  coverage of infinite scalar domains (no false W4090 there).
- **`theory_matching.c3`** — **Maranget (2008) decision-tree compilation**:
  pattern matrix, "need" column scoring (constructor-headed columns switched
  first), specialization + default matrices, exhaustiveness = non-empty
  default at a leaf. Its `NF_DENSE_SWITCH` fact reaches PEAR through AIR and
  selects LLVM `switch` for the validated dense scalar subset (W4090/W4091/
  N4210).
- **`theory_ssa.c3`** — **real SSA construction** (Cytron; Cooper/Harvey/
  Kennedy dominators): per-clause CFGs, dominator forest, sparse dominance
  frontiers, source-definition table keyed by binder × assignment site,
  iterated-frontier worklist φ placement (variable-specific), dominator-tree
  version renaming, phi operands resolved from ordered predecessor exits.
  Certificates: CFG reciprocity, liveness equations, small-graph dominators,
  full DF closure, IDF closure, version identity, operand dominance. Cap hits
  mark the analysis **partial** — never a silently truncated certified graph.
- **`theory_defun.c3`** — **closure analysis / defunctionalization prep**
  (Reynolds 1972; Danvy/Nielsen 2001): free variables **by binder identity**
  (shadowing is not capture), escape classification (returned / passed /
  stored / assigned / captured transitively; direct-call-only `let f` lambdas
  can be lifted or inlined), **mutable capture → NF_ADDR_TAKEN** (a `let mut`
  captured by an escaping closure must be boxed — the same fact `&x`
  establishes). Diagnostics W4190–W4194.
- **`theory_dataflow.c3`** — **generic monotone bitvector framework**
  (Kildall 1973; Kam/Ullman 1977): FORWARD/BACKWARD × OR/AND meets, explicit
  ⊥/⊤ identities, standard GEN/KILL transfer, bounded circular worklist,
  per-component boundary facts, instantiated on the real pfront_cfg with four
  solvers: reaching definitions, available expressions, very-busy
  expressions, live variables. New analyses are a transfer function, not a
  new engine.
- **`theory_live.c3`** — **liveness + the SP of SP-ERM-e-SSI**: builds a real
  CFG per function, solves backward-AND liveness to fixpoint, and classifies
  every variable into needs-a-φ (live across an edge) vs block-local — the
  semi-pruned placement strategy that the optimizer's dead-definition set
  consumes.

---

## 7. Whole-program analyses (`theory/analysis/`)

- **`theory_absint.c3`** — **abstract interpretation** (Cousot & Cousot) as
  the *framework* the other analyses are instances of: lattice + transfer
  function + CFG fixpoint + **widening** (mandatory on infinite-height
  lattices — intervals of `while true { x = x + 1 }` must converge) with
  **narrowing** to recover precision. Three domains: SIGN (finite, no
  widening needed), INTERVAL (feeds bounds elision and the `range(lo,hi)`
  metadata LLVM folds branches on), NULLNESS (three-valued null-deref
  detection).
- **`theory_symexe.c3`** — **bounded symbolic execution** (King 1976;
  KLEE-style): per-function execution with symbolic inputs keyed by binder
  node (shadowing exact); forking at `if`/`match` (literal arms add
  `scrut == c`)/guards/`while` (one iteration + havoc of assigned vars +
  `¬cond`)/short-circuit operators; a real **decision procedure** — per-variable
  interval + excluded-constants sets refined from path atoms to fixpoint
  (sound for pruning, incomplete by design, and *stays incomplete*: bounds
  end a path, never unsound it). Reports only on feasible, definite paths:
  **W4055** div/mod by exactly 0 under the path condition (with witness),
  **N4056** branch decided by the path (says which earlier facts make it so),
  **W4057** `assert` false on a feasible path. Unmodelled effects are HAVOC:
  unknown means unknown, never zero. Bounds: ≤64 paths, depth ≤64, ≤64 atoms.
- **`theory_verify.c3`** — **AST integrity verification** for the passes that
  rewrite the tree. Eight invariants checked always (cheap enough, precise
  enough — the only combination worth having): I1 acyclicity, I2 single
  parent, I3 parent links, I4 no null children, I5 span sanity (synthetic
  nodes inherit a usable location), I6 quote/splice stage balance, I7
  NF_RESOLVED nodes really resolve, I8 arity per node kind. Plus the
  **snapshot diff** (before/after fingerprints) that localises a corrupted
  tree to the pass that corrupted it.
- **`theory_bridge.c3`** — the parser ↔ theory integration surface: syntax
  classification (pass ownership), one-pass **feature bitmap** for pass
  skipping and the report, node-construction helpers for theory payloads, and
  centralised accessors for overloaded `p.aux` payload conventions (silent
  misinterpretation is the failure mode being prevented).

---

## 8. User-facing surface (stdlib + syntax)

- **Syntax that reaches the theory layer:** `quote`/`stage`/`splice` (staged),
  `~Tree`/`~Data`/`~Bytes` (reification, *not* staged — §3), `effect`/`handle`
  /`perform`/`resume`, effect rows `! [E1, E2, ..r]`, `rewrite { … }`/`rule`
  declarations and `expr |> r` / `expr |> r*`, `dialect`/`irdl` declarations,
  `comptime` blocks, `poison`/`ub!`, `defer`.
- **`stdlib/pride/`** modules mirror the theory layer as a library surface:
  `msp.pie` (quote registries, stage stacks, CMTT box modality, stage fusion),
  `rewrite.pie` (AST terms, Robinson unification, priority-ordered rewriting
  loops), `effects.pie` (extern bindings to the `__pride_*` HOSE runtime),
  `ub.pie`, `subtyping.pie`, `irdl.pie`. `stdlib/effect_async/` adds the
  structured-concurrency layer (nursery, timeout, bracket, fiber_pool,
  epoll_handler, uring_handler) — compiles, needs a running event loop to be
  meaningful.
- **Design docs:** `docs/design/HOSE_AND_EFFECTS.md` (the two effect layers +
  runtime table + known limitations), `docs/design/CMTT_AND_MODAL.md`
  (staging/CMTT walkthrough incl. HOSE yield_in opcodes).

## 9. Diagnostic-code index (theory layer)

| codes | pass |
|---|---|
| E3020 | resolver (by-value infinite type; stratified complements it) |
| E3200 | msp (stage errors: splice at stage 0, overflow) |
| E3201, E3202 | cmtt / msp / hered (cross-stage escape, box misuse) |
| E3219 | irdl (unknown dialect/opcode, arity mismatch) |
| E4240 | stratified (alias cycle — type expands forever) |
| W4034 | eclass (e-graph contradiction `1 = 0`) |
| W4055, N4056, W4057 | symexe (div-by-0 on feasible path; path-decided branch; false assert) |
| W4070–W4072 | effects/effcont (handler coverage, residual row) |
| W4090, W4091, N4210 | matching/pglcert (redundant/unreachable clauses; dense-switch facts) |
| W4140, W4141, N4142 | ub (poison uses, promotion origins) |
| W4150, N4151, N4152 | sct (nonterminating cycle / proved / not proved) |
| W4160–W4162, N4163–N4165, W4166 | linearity (double free / use after free / leak / move discipline) |
| W4180–W4187 | effcont (unhandled perform, multi-shot resume, escape, dead arm, arity) |
| W4190–W4194, N4191, N4192 | defun (capture hazards, escaping closures) |
| W4200, N4201, N4203 | cps (translation/contification findings) |
| W4220–W4223 | quals (impurity with reason, param mutation/escape) |
| N4230, N4231 | crdt (dependence chains, CRDT class, coordination needed) |
| N4241, N4242, W4243 | stratified (variant by-value cycle; negative recursion; guardedness) |
| W4250, N4251 | mu (contractivity, non-contractive μ) |
| W4260–W4262 | session (protocol mismatch, duality failures) |
| N4270 | hered (βη-equivalence findings) |

## 10. Cross-cutting rules (read before touching anything)

1. **Advisory posture**: analyses never reject; the only hard errors are
   sort-level contradictions (PART A), staging errors (E3200 family), IRDL
   misuse (E3219), alias cycles (E4240), and the mandatory dialect
   elaboration.
2. **Bounded by design**: fuel, depth caps, clause/atom/path budgets. A cap
   hit must be *reported* (or the result marked partial), never folded into a
   wrong answer.
3. **Conservatism direction**: subtyping and emptiness fail toward "not a
   subtype"/"not empty" — false negatives reject valid programs; false
   positives miscompile.
4. **Ordering is load-bearing**: staging before rewriting; PGL trees from
   patterns *as written* (the rewriter rewrites them in place); qualifiers
   before commutativity (`NF_PURE_FN` consumer); optimizer after all
   analyses; verification after every transformation.
5. **Hash-consing is semantics, not just speed**: non-linear pattern
   matching, quote equality, and normal-form equality all rely on interning
   (`theory_term.c3`).
6. **Known gaps** (documented, do not rediscover): the continuation tree has
   no consumer in AIR/PEAR yet (§2.1 status note); HOSE fibers and
   `effect_async` are untested end-to-end; nested inline `handle` and
   handler-arm outer-local mutation have the runtime limitations listed in
   `docs/design/HOSE_AND_EFFECTS.md`. Note also that `pfront/theory/types/README.md`
   and `pfront/theory/effects/README.md` are slightly stale: `subtype_engine`
   exists but is unlisted there, and `effects_full` is listed but does not
   exist (its content lives in `effcont`); `rewrite/README.md` omits
   `rwsite` and `trs_proof`. This file reflects the actual files.

---

## 11. ROADMAP — extreme metaprogramming & language-bending (AOT & systems edition)

The next wave of Pride features, from a curated field guide to unrestricted
metaprogramming: mechanisms that rewrite the language's own syntax, semantics,
and execution model from the inside out — each designed to lower cleanly to
Ahead-of-Time machine code with zero runtime overhead. Pride's architecture
(PNode AST → theory layer → AIR 2.2 (PEAR) → LAIR → `.ll`/`.bc` via `lairc`,
plus the `--emit-c` path) is unusually receptive to this list: several
concepts are already half-implemented by existing theory modules, and each
entry below says exactly which.

### The field guide at a glance

| Concept | Layer | Core Mechanism | Iconic Examples | Pride seed |
| :--- | :--- | :--- | :--- | :--- |
| **Self-Modifying Code (SMC)** | Hardware / Machine Code | Mutates live instructions in RWX RAM | JITs, shellcode, demoscene | asm + raw pointers + alloc (§11.1) |
| **Reader Macros** | Lexer / Parser | Hijacks character-level tokenization & grammar | Common Lisp, Racket `#lang` | `~Tree/~Data/~Bytes` sigils (§11.2) |
| **Unrestricted MSP** | Compile / Runtime codegen | Generates, splices, executes ASTs across stages | MetaOCaml, Lisp `eval`, Terra | **largely built** (§11.3) |
| **Metaobject Protocols (MOP)** | Object System / Dispatch | Classes/inheritance/dispatch as overrideable objects | CLOS | records lattice + poly (§11.4) |
| **Dynamic Scope & Fluid Variables** | Variable Binding | Resolves ids by walking the runtime call stack | Elisp, Perl `local`, CL `special` | HOSE `local_bind` (§11.5) |
| **Programmable Type Systems** | Static Analysis | Type checking as user-defined rules erased before codegen | Hackett, F\* tactics | quals/ub/linearity lattices (§11.6) |
| **Compiled Effect Handlers** | Control Flow / Effects | Resumable scoped effects via monomorphization + context passing | Koka, Effekt, OCaml 5 | **semantics built; lowering missing** (§11.7) |
| **User-Defined Compiler Passes** | Middle-End / IR | User code inspects/rewrites CFG and IR before codegen | LLVM PassManager, Rust MIR | `rewrite`/`irdl` at AST level (§11.8) |
| **Zero-Cost Structural Polymorphism** | Types / Memory Layout | Duck-typed field matching via compile-time byte offsets | Zig `anytype`, OCaml objects | records + rowinfer + poly (§11.9) |
| **Custom Calling Conventions / ABI Hijacking** | Hardware / ABI | Per-function register mapping & stack framing | LLVM `preserve_most`/`naked`, GHC ABI | lair → LLVM attr plumbing (§11.10) |

Recommended build order (dependency-driven): **9 → 10 → 7 → 5 → 2 → 6 → 8 →
1 → 3-runtime → 4**; rationale in §11.11.

---

### 11.1 Self-Modifying Code (SMC)

Standard metaprogramming alters code at compile time; self-modifying code
overwrites its own machine instructions in RAM while executing.

- **How it works:** allocate an executable page (`RWX`), write raw opcodes
  into those addresses at runtime, order the store properly (on x86-64 no
  explicit icache flush is required but the store→call sequence must not be
  reordered by the optimizer; on ARM an `__builtin___clear_cache`-equivalent
  intrinsic is mandatory), then jump RIP into the new bytes.
- **Why it's extreme:** it erases the code/data boundary at the silicon
  level — static disassembly is unreliable because the instructions on disk
  are not the instructions the CPU executes.

**In Pride today.** The escape-hatch ingredients all exist: raw pointers with
casts (`as *u8`, verified in the hunt battery), byte-wise stores through
pointers, dynamic-size heap allocation (`alloc [u8; n]`, with the known
field-access-in-size limitation B09), inline `asm`, atomics and fences (the
quals pass already treats asm/atomic/fence as opaque impurity, and the UB
lattice treats asm results as HAVOC). There is no `mmap` binding yet, but
syscall wrappers exist (stdlib/pride/effects.pie binds the `__pride_*`
runtime the same way).

**To add.**
1. An `exec` allocator: `exec_alloc(n) -> *code u8` over
   `mmap(PROT_READ|PROT_WRITE|PROT_EXEC)` with a `seal` intrinsic that flips
   the page to RX (W^X discipline: writable *or* executing, not both at once
   unless explicitly overridden).
2. Distinct pointer types `*code T` vs `*data T` so the optimizer never
   assumes code pages are immutable (a `*data` store through a `*code`
   address is a lint), and so the backend emits `mprotect`-aware alias
   facts.
3. Patchable trampolines: `hot fn` reserves a 14-byte x86-64 `jmp rel64`
   hole in the prologue; patching is a typed operation
   `patch(f, target: *code u8)` that atomically rewrites the hole.
4. UB-tracker integration: writing to an executing page is POISON unless the
   program proves page ≠ current page (the symexe already keeps per-variable
   intervals — page identity is just another atom).

**Lowering to AOT.** None needed — SMC *is* machine code. The compiler's
contribution is typing and ordering: the `patch` intrinsic lowers to an
atomic store plus the platform ordering sequence, and everything else is an
ordinary indirect call. Zero overhead over hand-written assembly.

### 11.2 Reader Macros & Programmable Parsers

Standard macros transform the AST *after* parsing. Reader macros hijack the
lexer and parser itself.

- **How it works:** register a hook with the reader — "when you encounter
  `[`, pause the host grammar and hand the raw character stream to my parser
  until you see `]`".
- **Why it's extreme:** two expressions on the same line may not share
  grammar, precedence, or punctuation; you can embed SQL, regex, JSON, or an
  entirely different language natively inside the host syntax.

**In Pride today.** The `~Tree e` / `~Data e` / `~Bytes e` reification sigils
are *already* character-level reader hooks: they share `N_EXPR_QUOTE` with
`quote`/`stage` but hijack tokenization for three built-in sigils (theory_msp
walks their body specially; spec §20 makes the MSP stage deliberately
unrestricted for them). The bridge module (theory_bridge) centralises
node-construction helpers and payload conventions precisely so new syntax
encodings live in one place. Pride code already lexes Pride (the plexer
grown-test is a self-hosted lexer), and the comptime interpreter
(theory_stage) is a small total evaluator with fuel — a natural host for
user parsers over token/char streams.

**To add.**
1. A sigil registry in the lexer: `reader sigil ⟨c…⟩ = <parser-fn>` — the
   lexer hands the raw stream to the user function and splices the returned
   tree at the read position. Built-ins `~Tree/~Data/~Bytes` migrate onto
   the same registry (one mechanism, five instances).
2. A token-stream API for user parsers (peek/next/position, with the stage
   interpreter's value domain extended by token and AST handles) — runs
   *inside the compiler*, fuel-bounded like every comptime reduction.
3. Hygiene and integrity: reader output enters the resolver with real spans
   (verifier invariant I5 — synthetic nodes inherit a plausible location),
   and passes through the same I1–I8 integrity checks as rewrite output.
4. Composition: a reader macro may emit `dialect`/`irdl` declarations —
   embedding a domain language that *also* brings its own lowering rules
   (see §11.8).

**Lowering to AOT.** Nothing at runtime — reader macros run at parse time and
produce ordinary AST. The only artifact is better machine code (e.g. a JSON
literal validated once at compile time and lowered as a constant blob).

### 11.3 Unrestricted Multi-Stage Programming (MSP)

MSP constructs, specializes, and executes code across multiple stages.
MetaOCaml enforces strict hygiene across stages; **unrestricted** MSP removes
the guardrails.

- **How it works:** code is first-class data (quasiquote / unquote / eval)
  that can be dynamically assembled, inspected, mutated, and compiled at
  arbitrary points, without static stage boundaries.
- **Why it's extreme:** a program can specialize algorithms on the fly —
  generating bespoke, zero-overhead kernels — while retaining full freedom
  to inspect or rewrite generated code before lowering or executing it.

**In Pride today.** This is the section where the roadmap says *already
built* — see §3 of this document for the full inventory: the stage lattice
with quote/splice boundaries (msp), cross-stage escape detection (E3200–
E3202), quote hash-consing, open-code matching, level shifting; the CMTT
typing side with contextual boxes `□_{Γ'}τ` and meta-variables with
simultaneous substitution (cmtt, cmtt_meta); hereditary substitution
deciding βη-equivalence (hered); NbE; and staged partial evaluation with
residualization (`power(3, x)` → `x*(x*(x*1))`, comptime forcing, fuel).
The *unrestricted* part is spec §20: reification sigils walk at the current
stage and may name anything in scope — no stage discipline applies to
reification.

**To add (the genuinely missing pieces).**
1. **Runtime-stage `eval`.** Today every stage > 0 must collapse at compile
   time. True unrestricted MSP wants `stage run` at arbitrary points — which
   lands on §11.1: materialise a quote as machine code into an exec page
   (LAIR already exists as the materialization layer for `.ll`; a
   `quote → LAIR → exec page` path is the AOT-native answer to Lisp `eval`).
   The honest alternative — emit + `cc` + `dlopen` — requires a toolchain at
   runtime and is not "systems".
2. **Untyped fragment flow across stages.** The gradual checker's consistency
   relation `~` (§1.1) is the natural untyped counterpart of CMTT contexts:
   boxes whose Γ' carries `Unknown` sorts, letting untyped code flow through
   quotes under the same soundness rule (escape still checked, sorts instead
   of types).
3. **Quote mutation.** Open-code matching already rewrites stage-L+1 code;
   generalise to full in-place quote editing (verify's I1 acyclicity and I6
   stage-balance invariants are exactly the guards this needs).

**Lowering to AOT.** Compile-time stages erase completely (the comptime
interpreter's output *is* the residual program). Runtime `eval` lowers to
exec-page emission — zero overhead per *use* of a specialized kernel; the
one-time materialization cost is explicit and bounded.

### 11.4 Metaobject Protocols (MOP)

Normal OO languages hardcode inheritance, dispatch, and field lookup in the
compiler. A MOP exposes the object system itself as objects.

- **How it works:** classes, methods, slots, and generic functions are
  instances of metaclasses; overriding metaclass methods changes the
  fundamental rules of how objects behave in memory.
- **Why it's extreme:** redefine inheritance for a single class, turn
  property access into transparent database queries or hardware-register
  mappings, or alter method resolution on the fly — without touching the
  compiler.

**In Pride today.** No classes or object model — but the semantic backbone a
MOP needs exists: the record type lattice with width/depth subtyping and
field intersection (theory_records, Castagna ICFP'23), generic instantiation
solving to real monomorphic signatures (poly), method-call *syntax*
(`recv.method(args)` — currently the B01 air-low gap; building the object
layer consumes this fix rather than duplicating it), and first-class rewrite
rules that can rewrite dispatch sites (`expr |> r`, rwsite + trs_proof).

**To add.**
1. Classes as structs + a metaclass object whose slots are the *policies*:
   `allocate`, `field_offset(name)`, `dispatch(receiver, name)`. Default
   policies are the hardcoded rules (struct layout, direct call).
2. Generic functions with user-controlled method combination
   (`before/after/around`), each combination declared once and applied
   statically per call site.
3. Override scoping: metaclass overrides apply lexically (a `mop block`) —
   this keeps the AOT story monomorphizable and avoids CLOS's runtime-wide
   redefinition semantics, which is fundamentally hostile to ahead-of-time
   layout computation.

**Lowering to AOT.** Monomorphize every metaclass-override chain per concrete
class: allocation becomes `alloc [u8; size]` with compile-time offsets,
field access a literal offset load, dispatch a direct call (the poly engine
already produces the substitution). A vtable materializes only when a value
genuinely escapes to runtime-dispatched code — and even then the vtable is a
constant blob, not a hash-table lookup.

### 11.5 Dynamic Scope & Fluid Variables

Lexical scope binds by source position. Dynamic scope resolves identifiers
by walking backward up the runtime call stack.

- **How it works:** if `A` binds `x = 10` and calls `B`, `B` sees `x = 10`
  even if `B` lives in another module; when `C` calls `B` instead, `B` sees
  `C`'s `x`.
- **Why it's extreme:** any function you call can silently reconfigure
  deeply nested library functions — effortless dependency injection
  (custom allocators, mock points, global config), terrifying to debug.

**In Pride today.** The runtime half already exists inside HOSE:
`__pride_local_bind` / `__pride_local_get` associate key→value **under a
prompt** (a reader-monad environment) and dynamic-wind thunks fire on
enter/exit of prompt scopes — i.e. prompt-scoped dynamic binding with
proper enter/exit discipline. What is missing is the *language* surface and
the zero-cost lowering.

**To add.**
1. `fluid x : T` declarations (module-level) + `fluid-let (x = e) { … }`
   scoping form.
2. Model fluid binding as an **effect** (an entry in the effect row) so
   handler arms can override fluid bindings — dynamic scope and HOSE unify
   instead of competing (`handle` becomes the lexical place where dynamic
   scope is delimited; `local_bind` is then just the runtime lowering of
   `fluid-let` inside a handled computation).
3. Two lowering modes, chosen per fluid by the quals call-graph fixpoint:
   - **parameter threading** (the default): the fixpoint already computes
     who reads what (R_READS_GLOBAL-style facts) — thread the fluid as an
     implicit parameter through every reader reachable from the `fluid-let`.
     After inlining this is literally zero cost.
   - **shadow-stack cell** (fallback when a reader is extern/indirect/
     first-class — where threading is impossible): one TLS load per read,
     push/pop at `fluid-let` boundaries with dynamic-wind semantics.

**Lowering to AOT.** Mode (a) is zero-overhead by construction — the fluid
disappears into the parameter list. Mode (b) costs one TLS access; the
HOSE `local_bind` path is the exact runtime primitive already tested.

### 11.6 Programmable Type Systems & Custom Substructural Rules

Standard languages hardcode one static type system. A programmable type
system exposes the checker as an extensible API.

- **How it works:** library authors register compile-time checking hooks —
  affine/linear ownership rules, taint tracking, units of measure — that run
  over the AST; once the checks pass, all custom metadata is erased before
  lowering.
- **Why it's extreme:** enforce borrow-checking on one DMA buffer, prove a
  mutex is unlocked before every return, or forbid heap allocation inside an
  interrupt handler — all as user-space library code, zero runtime cost.

**In Pride today.** The advisory architecture is the perfect host: a user
rule is *just another analysis* — and the framework thesis is written into
theory_absint's header ("a new analysis is a lattice plus a transfer
function, not another bespoke tree walk"). Existing per-dimension lattices
demonstrate every shape a user rule needs: quals (effect facts with reasons,
whole-program fixpoint), ub (defined/poison/ub), linearity (flow-sensitive
ownership states LIVE→FREED/ESCAPED with alias handling — a working
substructural analysis over the one linear resource, `alloc`),
irdlssa (constraint variables + union-find), session/sct (proofs of external
properties), symexe (counterexample witnesses with path conditions). Under
`--strict-types` diagnostics already escalate to errors.

**To add.**
1. `checker` declarations: a user rule pack is a (lattice, transfer
   function, diagnostics) triple registered into the pipeline's slot 2a, run
   through the standard lifecycle (init/run/report/destroy). Metadata never
   reaches AIR — erasure is structural.
2. **Custom substructural rules** = linearity generalized: user resource
   types declare use-counting lattices (`alloc`-like resources with
   `must_free`/`no_use_after_free`; mutex state machines
   locked/unlocked/destroyed; IRQ contexts with `no_alloc`). The linearity
   pass's alias + loop (body-analysed-twice) machinery is reusable per
   resource kind.
3. Escape hatch for *proofs*, not just checks: a checker whose verdict is
   "proved" can write optimizer facts (the `NF_PURE_FN` writeback is the
   precedent) — e.g. a no-alloc checker lets the allocator be devirtualized
   in that region.

**Lowering to AOT.** Zero — everything erases before AIR. The artifacts are
diagnostics, counterexample witnesses (symexe path conditions), and optional
optimizer facts.

### 11.7 Compiled Effect Handlers (Algebraic Effects)

Algebraic effects are a structured, resumable generalization of exceptions,
dependency injection, and async/await.

- **How it works:** a function declares an abstract effect (`Yield`,
  `Allocate`, `ReadRegister`); callers higher up the stack handle or resume
  it. Instead of expensive stack-copying (`call/cc`), tail-resumptive and
  lexically scoped effects are **monomorphized at compile time** — lowered
  into static calls or implicit context/vtable pointers the optimizer
  inlines.
- **Why it's extreme:** bare-metal driver logic agnostic to whether it runs
  synchronously, asynchronously via hardware interrupts, or in a
  deterministic simulator — the entire execution model swapped at the call
  site, without heap allocations.

**In Pride today.** The *semantics* layer is the most complete on this list
(see §2.1/§2.2): effect rows with open tails, handler coverage, the
perform/resume discipline with the exact three-way classification this
concept needs (abort / **tail-resumptive** (NF_TAIL — "no continuation
capture is needed: the arm is an ordinary function") / **multi-shot**),
scoped effects with the k_in/k_out continuation split, and the continuation-
tree algebra whose normaliser already decides the key question — *when a
tree normalises to `k_out = Id`, the whole scope lowers to direct calls: no
prompt installation, no stack slicing*. The CPS pass identifies contification
candidates. What is missing is precisely the "compiled" half: the audit
found the continuation tree has **no consumer** in AIR/PEAR, and the native
emitter has no handler implementation (it falls back to the snapshot runtime
that is not linked into ordinary output).

**To add.**
1. **`efflow`** — the lowering pass that consumes the normalised tree per
   `handle` site, replacing the missing consumer:
   - `k_out = Id` + tail-resumptive arms → direct calls + an implicit
     context struct (the Effekt "safe" monomorphized shape) — **zero
     allocation, zero prompts**;
   - non-tail resumption within one function → state-machine lowering
     (the arm body + remainder become explicit functions; the context struct
     is the captured continuation);
   - genuine multi-shot / cross-function capture → the compiler_rt
     snapshot/fiber path (already implemented; the *only* case that needs
     it).
2. Plumb the classified facts (NF_TAIL, tree shape) from theory through AIR
   to that pass — the plumbing is the same one §11.8 needs.
3. Keep the runtime half for what it is good at: fibers, structured
   concurrency, prompts as the escape hatch. The common handler becomes
   plain machine code.

**Lowering to AOT.** The three Koka/Effekt/OCaml-5 execution strategies map
1:1 onto the three classifications Pride already computes. Tail-resumptive +
lexical = static calls (inlinable, no heap); the runtime path is reserved
for the rare multi-shot case. That is the zero-allocation claim, made
structural.

### 11.8 User-Defined Compiler Passes (IR & CFG Rewriting)

Most compilers lock their optimization pipeline inside the compiler binary.
User-defined passes let library code inspect and transform the compiler's
own IR and CFG.

- **How it works:** functions marked with custom attributes flow through
  user-written middle-end passes right before codegen — analyzing
  instruction sequences, injecting instrumentation, rewriting branches.
- **Why it's extreme:** a cryptography library writes a pass that scans its
  own functions to *guarantee constant-time execution* (forbidding
  secret-dependent branches) and automatically zeroes stack registers before
  every `ret`.

**In Pride today.** Pride is *uniquely* positioned: user code already
rewrites user code inside the compiler at the AST level — `rewrite` rules as
first-class values applied only at `|>` sites (rwsite, with LPO termination
and Newman confluence *proofs* reported at the definition), and `dialect`/
`irdl` declarations that register opcodes with lowering rules, IRDL-SSA
constraint verification, and traits (SSA_FORM, DOMINANCE, PURE, …) — user
opcodes are verified and lowered before any analysis runs. What is missing
is the middle-end half: the same rights over AIR/PEAR/LAIR (instruction and
CFG level).

**To add.**
1. `pass` declarations compiling to the compiler's own pass interface
   (init/run/report), scheduled in the pipeline like built-ins — at AST
   level first (after theory, before AIR), then at AIR level once a
   restricted mutation API exists.
2. The AIR mutation API is deliberately small: inspect instruction
   sequences and branch structure per function; insert/replace/erase blocks;
   attach metadata. Everything else is composition of those five verbs.
3. Integrity after every user pass — the AST verifier's I1–I8 discipline
   applied to AIR: dominance preserved, no dangling definitions, no
   unreachable-but-referenced blocks; and the `finalize_quals` precedent
   applies (facts must be re-derived for the *post-pass* program, never
   reused).
4. Ship the killer apps as the validation battery: a **constant-time
   checker** (forbid secret-dependent branches: the ingredients exist —
   quals location summaries + crdt dependence analysis + symexe path
   conditions over branch atoms) and a **zeroizer** pass (insert register/
   stack scrubs before `ret` on marked functions).

**Lowering to AOT.** Passes run at compile time and emit plain machine code —
zero runtime artifact; the security property they enforce is enforced in the
binary itself.

### 11.9 Structural / Row Polymorphism with Zero-Cost Erasure

Nominal systems require shared names or inheritance. Structural polymorphism
accepts *any* type possessing the required fields — duck typing, verified
statically, compiled to raw memory offsets.

- **How it works:** compile-time monomorphization generates a specialized
  function per concrete struct shape, resolving exact byte offsets
  (`getelementptr`) at compile time.
- **Why it's extreme:** Python/TypeScript ergonomics when composing
  components; the backend emits raw pointer-offset loads with zero vtables
  and zero hash-table lookups.

**In Pride today.** Three engines that jointly implement this already exist:
the record lattice (width + depth subtyping, field intersection — the
*semantic* backbone), row inference (Wand/Rémy rows — currently typed to
effects; the row calculus is type-agnostic), and the monomorphiser that
solves declared→actual unifications into real substitutions with escape
detection (poly + mono). The subtype engine already decides closed-record
containment fieldwise, with UNKNOWN as the honest third answer. Struct
literals are strict-init (verified in round 6: every field required), which
makes structural matching sound.

**To add.**
1. `anytype`-style parameters: a type variable solved by structural matching
   at each call site — the poly unifier already produces the substitution;
   add field-projection typing (`x.field` valid iff the record lattice
   proves the field on the solved shape).
2. Extend rowinfer from effects to record rows (open records with row tails
   in the records engine's terms).
3. Structural types accepted anywhere nominal ones are, with ≤ decided by
   the existing engine (UNKNOWN falls back to a hard error under
   `--strict-types`, never to a guess — same conservatism rule as §10.3).

**Lowering to AOT.** Per-shape monomorphization emits literal offsets in
LAIR — this is the cheapest big win on the list; the 30-field corpus case
already exercises wide-struct offset math end to end.

### 11.10 Custom Calling Conventions & ABI Hijacking

Standard languages force every function through the platform's default C
ABI. ABI hijacking gives programmers direct control per function or module.

- **How it works:** syntax annotations map to backend calling conventions
  (`fastcc`, `preserve_most`, `naked`, `interrupt`) and explicit register
  pinning (`inreg`), bypassing standard stack-spilling rules.
- **Why it's extreme:** you own the register map and stack frame — stubs,
  interrupt vectors, hot trampolines, GHC-style stack-limited fibers —
  without leaving the language.

**In Pride today.** The backend is LAIR → LLVM, so the conventions are
LLVM's to give and LAIR's to map: this entry is mostly *plumbing*.
`asm`/atomic primitives exist (prim_cmd), the bridge has a ConventionAudit
scanning for convention violations, and the ABI-sensitive surface is
regression-covered (8-argument calls, array-return wrappers — the corpus
battery).

**To add.**
1. Function annotations `@cc("fastcc" | "preserve_most" | "naked" |
   "interrupt" | "ghc")`, `@inreg(i)`; per-module default CC. LAIR carries
   the attribute; the LLVM emitter maps it to the attr string verbatim.
2. Guard rails: `naked` bodies must be pure asm (fail IRDL-style
   verification otherwise — the trait machinery of §irdlverify is the
   pattern); `interrupt` implies `naked`-adjacent rules and a mandatory
   `iret`-emitting epilogue check.
3. First consumers inside the compiler itself: the HOSE runtime's
   `__pride_*` exports are the textbook `preserve_most` users (called often,
   touching few registers), and §11.1's trampolines are the `naked` users.
   GHC-style CC is the stretch goal paired with fiber stacks.

**Lowering to AOT.** It *is* the ABI — zero abstraction cost; the feature is
a mapping, not a runtime.

### 11.11 Sequencing, dependencies, and synergies

- **§11.9 (structural poly)** and **§11.10 (CC plumbing)** are the cheapest
  wins — both are wiring existing engines (records/rows/poly; lair→LLVM
  attrs) rather than new semantics. Do them first: §11.9's field-projection
  typing is a prerequisite for MOP-style slot access, and §11.10's
  `preserve_most` pays for itself inside the HOSE runtime immediately.
- **§11.7 (`efflow`)** unblocks two others: it is the missing consumer that
  makes handlers native (the audit's finding), and its context-passing
  machinery is exactly what fluid-variable parameter threading (§11.5)
  reuses. Build §11.7 before §11.5.
- **§11.2 (reader macros)** feeds **§11.8 (user passes)**: an embedded DSL
  gets the best end-to-end story when its reader macro emits `dialect`/
  `irdl` rules — custom *syntax* + custom *lowering* + custom *traits* is
  the complete domain-language stack, and all three mechanisms already
  exist independently.
- **§11.6 (checkers)** rides the advisory frame — no pipeline re-architecture;
  the constant-time checker (§11.8's validation app) is also a §11.6 checker
  pack; build them together and they validate each other.
- **§11.1 (SMC) + §11.3-runtime (`eval`)** are the systems endgame: exec
  pages are the shared substrate (quote materialization *is* an exec-page
  write). Build the `exec` allocator + `*code T` typing once, serve both.
  W^X policy and the UB/poison rules are the guard rails to design first,
  not last.
- **§11.4 (MOP)** is the largest green-field item and deliberately last: it
  needs §11.9's structural machinery, the B01 method-call fix, and a
  lexically-scoped override story to stay AOT-honest. A runtime-wide CLOS
  clone is explicitly *not* the goal — the AOT edition of MOP is
  monomorphized metaclasses, and that is a design decision to keep.

