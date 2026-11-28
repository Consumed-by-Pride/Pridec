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
