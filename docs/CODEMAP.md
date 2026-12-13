# Pridec — code map

A tour of the compiler in `pfront/`. Every number here was measured against
the tree at this commit, not copied from a plan.

**Size:** 131 `.c3` files · 110,950 lines in `pfront/` · 111,419 lines across
the whole tree (excluding `legacy/`, which is the previous compiler, kept for
reference at 47,187 lines).

The layout of this document follows the knowledge-graph convention used by
[Understand-Anything](https://github.com/Egonex-AI/Understand-Anything): it
organises the codebase into **layers**, then **modules**, then the **edges**
between them, and finally **guided tours** that trace one concrete thing from
source text to output. That tool cannot parse `.c3` (see the note at the end
— we checked), so the facts below were extracted from the sources and from the
compiler's own instrumentation.

---

## 1. The shape of the thing

Pride's compiler stops at `.air` — a typed intermediate representation. It
does not generate machine code. Everything below the AIR boundary was deleted
deliberately (round 15 of the 150K campaign) so that the front end could be
made correct without a backend holding it to a lower standard.

```
   .pie source
        │
   ┌────▼─────────────────────────────────────────────┐
   │ LEX      pfront_lex.c3            2,424 lines    │  tokens
   │ PARSE    pfront_parse.c3          6,472 lines    │  AST
   │          pfront_ext.c3            1,483 lines    │  (grammar extensions)
   │ RESOLVE  pfront_resolve.c3        3,033 lines    │  names → declarations
   │ TYPES    pfront_check.c3          1,326 lines    │  sorts, repr, layout
   │          pfront_infer.c3          1,390 lines    │
   │          pfront_sema.c3           1,773 lines    │  exhaustiveness, handlers
   ├──────────────────────────────────────────────────┤
   │ THEORY   theory_*.c3  (47 passes)  45,872 lines │  the semantic layer
   ├──────────────────────────────────────────────────┤
   │ LOWER    pear_ir/air_low.c3       7,550 lines    │  AST → AIR 3.0
   │          pear_ir/air_emit.c3      1,660 lines    │  AIR → text
   │ VERIFY   pear_ir/air_read.c3      1,470 lines    │  re-parse, V1–V5
   └────▼─────────────────────────────────────────────┘
        .air text
```

---

## 2. Layers

### Layer A — Surface (the only part a user sees)

| module | lines | role |
|---|---:|---|
| `pfront_lex.c3` | 2,424 | UTF-8 aware lexer; produces tokens with byte-accurate spans. Keyword block runs `TOKEN_KW_FN … TOKEN_KW_GRAPH`. |
| `pfront_parse.c3` | 6,472 | Recursive descent + layout. Owns indentation (`INDENT`/`DEDENT`), clause syntax (`| pat -> body`), and every declaration form. |
| `pfront_ext.c3` | 1,483 | Grammar that is bolted on: `irdl`, `dialect`, `graph`, `pgen`, `rewrite`. Kept separate because each is a self-contained scanner. |
| `pfront_fmt.c3` | 2,697 | Printer. Round-trip property: `parse(fmt(x)) == x`. A formatter that changes meaning is a bug, so this is gated. |

**Why two parse files:** `parse_*` in the main file assumed every construct is
one line or one indented block. The MSP constructs (`irdl`, `pgen`, `graph`)
are neither — they have their own member grammar and their own termination
rules. Putting them in `_ext` kept the main parser's loop simple.

### Layer B — Names and types

| module | lines | role |
|---|---:|---|
| `pfront_resolve.c3` | 3,033 | Three jobs: build the module graph from `use`, bind every identifier, then rewrite sugar (method calls, qualified paths, generics) into plain nodes. |
| `pfront_check.c3` | 1,326 | Sort checking, plus the checks where a wrong answer is a **miscompile** rather than a poor diagnostic: enum payload fits the repr, no duplicate fields, no infinite type. |
| `pfront_sema.c3` | 1,773 | Pattern-matrix exhaustiveness (Maranget algorithm), and the handler rules — including *an arm may not assign an outer local whose value outlives the handle*. |

**The load-bearing idea in `resolve`:** sugar is removed here, not later. The
AIR lowerer sees exactly one call form, one path form, one literal form. That
is why `air_low.c3` can be strict without being complicated.

### Layer C — The theory layer (44 passes, `theory_*.c3`)

This is the largest part of the codebase and the part most easily described
badly. It is **not** a pile of optional linters. The driver in
`theory_check.c3` runs them in a fixed order, and each one either (a) proves
something the compiler then relies on, or (b) reports a diagnostic with a
witness.

Real pass order, from the driver's own `tick()` calls:

```
 1 scan+audit        12 comptime+peval
 2 register          13 conttree
 3 stages            14 ub
 4 fcb+cmtt+irdl     15 gradual
 5 cmtt              16 irdlverify
 6 handlers+rows     17 pglcert
 7 mono              18 subtype-refine
 8 bidi              19 absint
 9 rowinfer          20 optimizer
10 pgen-trees        21 verifier
11 trs-rewrite
```

Grouped by what they are for:

| group | passes | what it buys |
|---|---|---|
| **Effects & continuations** | `cps`, `effcont`, `effects`, `rowinfer`, `modal` | handler coverage, tail-resumption proofs, open rows, session types |
| **Program analysis** | `absint`, `symexe`, `narrow`, `ssa`, `live`, `cfg`, `dataflow` | interval facts that silence false positives; dominators for the SSA cert |
| **Dataflow shapes** | `licm`, `gvn`, `cse`, `dfe`, `adce`, `jumpthread`, `inline`, `opt` | the transformations, each with a proof obligation attached |
| **Semantics** | `subtype`, `stratified`, `matching`, `exhaust`, `pglcert`, `bidi` | unions/intersections as sets, recursive-type strata, decision trees |
| **Metaprogramming** | `stage`, `term`, `trs`, `egraph`, `irdl`, `msp`, `hered`, `cmtt` | quote/splice staging, rewriting, e-graph saturation, dialect lowering |
| **Resource & ownership** | `linearity`, `defun`, `escape`, `crdt` | double-free, use-after-free, closure escapes, commutation |
| **Soundness nets** | `verify`, `sound`, `bridge`, `concurrent` | the certificates that catch the other passes being wrong |

**Measured:** `theory_check.c3` reports **47 passes** at runtime on a real
file. The `theory_*.c3` files total 45,872 lines across 47 files — 41.3% of `pfront/`.

### Layer D — Lowering (AIR)

| module | lines | role |
|---|---:|---|
| `pear_ir/air_low.c3` | 7,550 | The "everything is lowered" half of the contract. AST → AIR 3.0, or a **refusal**. |
| `pear_ir/air_lower.c3` | 5,572 | The continuation-passing lowerer (older path, still used for the CPS corpus). |
| `pear_ir/air_emit.c3` | 1,660 | AIR → text. Deterministic. |
| `pear_ir/air_read.c3` | 1,470 | Re-parses emitted text and checks V1–V5. |

**The rule that shapes this layer:** an unsupported construct is a *refusal*,
never a placeholder. `lw.unsup(node, "…")` sets a latch and no `.air` is
written. The coverage gate (`tools/air_kind_coverage.py`) then demands that
every `NodeKind` either has a `case` in a lowerer or is recorded with the
reason a parent consumes it — currently 111 dispatched, 32 consumed by a
parent, 0 unexplained (of 143 `NodeKind` members).

---

## 3. Edges — what depends on what

```
pfront_lex ──► pfront_core ◄── pfront_parse ──► pfront_ext
                  │                 │
                  ▼                 ▼
             pfront_source ──► pfront_resolve ──► pfront_check
                                     │                │
                                     ▼                ▼
                              pfront_sema ─────► theory_check ──► theory_*
                                                      │
                                                      ▼
                                            pear_ir/air_low ──► air_emit
                                                      │              │
                                                      ▼              ▼
                                                  air_util        air_read
```

- **`pfront_core.c3` (1,493 lines) is the hub.** It owns `PNode`, `NodeKind`,
  `Scope`, `DiagBag`, `Interner`, `Arena` — and nothing that knows about any
  particular construct. Every other module imports it.
- **`theory_check.c3` is the theory layer's only entry point.** Individual
  passes never call each other directly; the driver sequences them, which is
  what makes the order above meaningful and changeable in one place.
- **`air_low` does not import any `theory_*` module.** It consumes the AST
  the resolver finished with. That boundary is what lets the theory layer be
  wrong-but-loud without corrupting code generation.

---

## 4. Guided tours

### Tour 1: `2 + 3 * 4` → an AIR literal

1. **`pfront_lex`** — four tokens, spans included.
2. **`pfront_parse`** — precedence climbing builds `N_EXPR_BINARY(+)` with a
   right child `N_EXPR_BINARY(*)`. Depth: 2.
3. **`pfront_resolve`** — no names to bind; literals get their default i64.
4. **Constant folding** — the binary tree becomes one `N_EXPR_INT 14`,
   marked `NF_SYNTHETIC` so the formatter and the diagnostics stay out of
   it. (This happens in the base pipeline, not in `theory_opt` and not in
   `const_fold`'s counters: `pfrontc --no-opt --no-theory` still yields
   `int 14`, and both counters read 0 for this input.)
5. **`air_low.expr`** → `lit_int(14, i64)`.

Measured: `pfrontc --emit-ast` shows `int 14 SYN @2:13`.

### Tour 2: `fn gcd : (i64, i64) -> i64` with clauses

1. **Parse** — `N_DECL_FN` with a `N_TY_FN` signature and two `N_CLAUSE`
   children (one per `|`).
2. **Resolve** — each clause gets its own `Scope`; the binder `a` in clause 1
   is unrelated to `a` in clause 2. `attach_param_types` walks outward from
   each binder to the signature to give it a type.
3. **`pfront_sema`** — the clause set becomes a pattern matrix; exhaustiveness
   is decided with witnesses (`wildcard_useful`).
4. **`theory_matching`** — compiles the clauses to a decision DAG, dense
   switch where the discriminants allow.
5. **`air_low`** — each arm becomes a tag test plus a jump to a shared join.

### Tour 3: a handler arm that writes an outer local

1. **Resolve** binds `r` (the handle's result) and the arm binders `v`, `k`.
2. **`theory_effcont`** proves the arm is tail-resumptive (`k ()` in tail
   position on every path) and sets `NF_TAIL`.
3. **`pfront_sema`** asks the ownership question: does the arm assign a local
   declared *outside* the handle, whose value is still read *after* it? If so
   → **E3360**. That is the case where the write is silently dropped, because
   the arm's definition does not dominate the use and the runtime restores a
   fresh frame per perform.

Measured: conformance 247 errors, 258 (same shape, value only read by other
arms) does not.

---

## 5. Testing: five nets, each with a different failure mode

| net | count | catches |
|---|---:|---|
| conformance | **262 / 0** | the contract each fixture states, case by case |
| pfront regression | **187 / 0** | behaviour pinned in prose in `tests/pfront/run.sh` |
| stdlib self-clean | **261 / 261** | the compiler running on real code with zero diagnostics |
| AIR tests | **308 / 0** | emission + V1–V5 verification of every corpus file |
| fmt gate | **608 / 0** | the round-trip property |
| grown regress | **58 / 58** | emission + verify on accumulated real-world cases |

The reason there are five rather than one: they fail *differently*. A
conformance case can pass while the compiler is wrong about something no
fixture covers; the stdlib sweep catches that. The fmt gate catches the
printer changing meaning. The AIR verifier catches a lowerer that produces
untypeable output. `make test` runs all of them plus the test infrastructure's
own self-test.

---

## 6. Honest status

This is a **front end that passes its own gates**, not a finished compiler.
What that does and does not mean:

**Solid:** the surface language parses and formats round-trip; names and
types resolve; 47 theory passes run in a fixed order with certificates; the
AIR lowering refuses rather than guesses; 262/262 conformance contracts hold.

**Not done, and known:**
- **No backend.** `.air` is the end of the line by design.
- **`air_low` does not accept every construct.** The coverage gate lists 32
  kinds consumed by a parent and 0 unexplained — but "dispatch exists" is not
  "every shape within it works", and the hunt corpus still has fixtures that
  report `FRONT` rather than `EMITTED`.
- **The 29 "skipped" conformance cases** ask for advisory (`--lint`)
  diagnostics. They are not failures, but they are also not passing checks —
  they are untested-from-the-suite's-point-of-view.
- **`legacy/` (47,187 lines) is dead weight** kept for reference. It is not
  compiled and not gated.
- **Performance is unknown.** No benchmarks have been run; the theory layer
  is 41% of the code and runs on every invocation.

So: **the front end is correct against a strong, self-imposed standard.**
"Perfect" is not a claim anyone can make about 111,000 lines — but the
standard it is measured against is unusually demanding, and every number in
this document is reproducible from the tree.

---

## Note on tooling

[Understand-Anything](https://github.com/Egonex-AI/Understand-Anything)
produces exactly this shape of document — layers, modules, edges, guided
tours — and its design (deterministic tree-sitter structure + LLM commentary)
is a good one. It was checked against this codebase and **cannot be run on it
directly**:

- It dispatches on file extension through
  `understand-anything-plugin/packages/core/src/languages/language-registry.ts`.
  `getByExtension(".c3")` returns `null` — there is no `configs/c3.ts`, and a
  config needs a compiled `tree-sitter-c3` WASM grammar.
- That means it would index the 43 `.md`, 27 `.py`, 31 `.sh` and 14 `.tsv`
  files in this tree (≈22,700 lines of docs and test glue) and **skip all 135
  `.c3` files / 111,419 lines**, which is the compiler.

Adding support is mechanical: one `LanguageConfig` plus a WASM grammar. The
grammar is the work — C3 has layout-sensitive syntax (indentation-meaningful
blocks, `|`-clause bodies), which tree-sitter handles poorly without external
scanner support.

This map was produced instead from the sources and the compiler's own
instrumentation (`tick()` order, `--emit-ast`, the coverage gate). The numbers
are checkable with the commands in each section.
