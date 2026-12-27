# LAIR 4.0 · Lowered Abstractive Intermediate Representation

LAIR is AIR with its structured continuations flattened into a typed
control-flow graph: a function is a list of named basic blocks, each block
runs its bindings in order and ends in exactly one transfer. It is the form
the reference implementation optimizes after lowering
(`air4 optimize`), the form a backend is designed to consume, and a file an
independent author may write directly — no AIR module, compiler-private type
environment or particular backend is needed to read one. The header selects
the language: `lair 4.0;` here, `air 4.0;` for AIR
([shared text rules](../AIR/specs/text.md) define tokens for both).

This document is normative where the code is. The implementation it
describes: parser `AIR/src/syntax/lair.cpp`, `instructions.cpp`, `values.cpp`,
`module.cpp`; verifier `AIR/src/verify.cpp` over the CFG in `AIR/src/cfg.cpp`;
lowering from AIR in `AIR/src/lower.cpp`; printer `AIR/src/write.cpp`; the LAIR
optimizer in `AIR/src/optimize.cpp` with range facts in `AIR/src/facts.cpp`
(see [analysis.md](analysis.md)). The grammar fence below is machine-read:
it is embedded into the `air4 grammar` tool (`AIR/src/syntax/ebnf.cpp` via
`build/spec.inc`) and differentially tested against the parser's syntax
acceptance by `AIR/tests/grammar.py`. If the fence and the parser ever
disagree, a test fails — keep them in step.

## Grammar

```ebnf
file     = "lair", "4.0", ";", "module", global, "{", {decl}, "}" ;
decl     = function | extern | gdef | gextern ;
function = ["pub"], "fn", global, params, "->", type, "{", entry, {block}, "}" ;
extern   = "extern", "fn", global, params, "->", type, ";" ;
gdef     = ["pub"], "global", global, ":", type, "=", (natural | decimal), ";" ;
gextern  = "extern", "global", global, ":", type, ";" ;
entry    = "^entry", ":", {binding}, term ;
block    = dest, params, ":", {binding}, term ;
binding  = local, {",", local}, "=", instr, ":", type, ";" ;
instr    = op, arg, ",", arg
         | "select", arg, ",", arg, ",", arg
         | cvt, arg
         | "load", arg | "vload", arg | "stack", arg
         | mem, arg, ",", arg
         | "addr", arg, ",", arg, scale
         | "gptr", global | "fnptr", global
         | "asm", string, ",", string, ",", args
         | "call", global, args
         | "calli", args ;
op       = "add" | "sub" | "mul" | "eq" | "ult" | "slt" | "and" | "or" | "xor" | "shl" | "sar" | "shr"
         | "fdiv" | "feq" | "flt" | "fle" ;
cvt      = "trunc" | "zext" | "sext"
         | "fpext" | "fptrunc" | "sitofp" | "uitofp"
         | "fptosi" | "fptoui" | "bitcast" ;
mem      = "store" | "vstore" ;
scale    = [",", arg] ;
arg      = local | natural | decimal ;
args     = "(", [arg, {",", arg}], ")" ;
edge     = dest, args ;
term     = "ret", arg, ";" | "trap", ";" | "jump", edge, ";"
         | "br", arg, ",", edge, ",", edge, ";" ;
```

`type`, `param`, `params` and `paramtail` are the shared productions from
`AIR/specs/text.md`; `global`, `local`, `dest`, `natural`, `decimal` and
`string` are its lexical tokens. Consequences the parser enforces:

- One module per file, exactly one `4.0` header, nothing after the closing
  `}` but trivia. Declarations may appear in any order; a function body is
  `^entry` first, then any number of blocks.
- `^entry:` takes no parameter list. Every other block carries one, even
  when empty: `^done():`. A block label is a single `dest` token and its
  parameter list cannot be omitted.
- Every binding carries its `: type` annotation (in LAIR, unlike AIR).
  Binary and memory operations separate operands with a comma and take **no**
  parentheses; `call` and `calli` take parenthesized argument lists;
  `gptr`/`fnptr` take a bare `@global`; `asm` leads with its two strings and
  parenthesizes the operands.
- Several result names (`%q, %rem = asm ...`) are accepted by the parser for
  any instruction, but the verifier admits them only on `asm`.
- Parameter lists may end in `...` after at least one fixed parameter
  (variadic, shared `params` production). Argument lists may be empty but
  never have trailing commas, empty elements or omitted parentheses.
- AIR spellings are rejected with a wrong-language diagnostic pointing at
  the LAIR form: `let`, `if`, `join … in …`, cuts `⟨v | ^k⟩`, `def … as ^r`,
  parenthesized binary operands, annotated locals. Conversely AIR rejects
  `fn`, `br`, `ret` in its bodies.

## Types and the annotation

There is exactly one annotation per binding, and what it names depends on
the instruction (verifier, `AIR/src/verify.cpp`):

| Form | Annotation names | Operands | Result bound |
|---|---|---|---|
| `%v = add %x, 1 : i32;` (`sub`, `mul`) | the common width | both operands that width | same width, wrapping |
| `%v = and %x, %y : i32;` (`or`, `xor`, `shl`, `sar`, `shr`) | the common width | both operands that width | same width (shifts saturate at the width) |
| `%b = ult %x, 8 : i32;` (`eq`, `slt`) | the operand width | both operands that width | `i1` |
| `%v = fdiv %x, %y : f64;` (`add`/`sub`/`mul` on floats, too) | `f32` or `f64` | both operands that float width | same float width, IEEE-754 total |
| `%b = flt %x, %y : f64;` (`feq`, `fle`) | `f32` or `f64` | both operands that float width | `i1`, IEEE (NaN → false) |
| `%v = sext %x : i64;` (`trunc`, `zext`, float conversions, `bitcast`) | the **result** type | operand keeps its own width | the annotation |
| `%v = load %p : i64;` (`vload`) | the loaded type | `ptr` | the annotation |
| `%s = stack %n : ptr;` | `ptr` | one non-`ptr` width | `ptr` |
| `%u = store %p, %v : i64;` (`vstore`) | the stored value's width | `ptr`, then a value of that width | the stored value |
| `%q = addr %p, %n : ptr;` (`addr %p, %i, 8` scaled) | `ptr` | `ptr`, then a non-`ptr` width, then optionally a literal element size | `ptr` |
| `%p = gptr @g : ptr;` | `ptr` | a declared global | `ptr` |
| `%p = fnptr @f : ptr;` | `ptr` | a declared function | `ptr` |
| `%s = select %c, %a, %b : i64;` | the alternatives' width | `%c` is `i1`, both alternatives that width | the annotation |
| `%r = call @f(%x) : i8;` | the callee's result type | typed by `@f`'s signature | the annotation |
| `%r = calli(%fp, %env) : i8;` | the result type (no signature exists) | code `ptr`, then any well-typed values | the annotation |
| `%q, %r = asm "…", "…", (%x) : i64;` | every output's type | per the constraint string (below) | the annotation, per output |

Types are `i1`, `i8`, `i16`, `i32`, `i64`, `ptr`, `f32`, `f64`. There are no
unsigned-integer spellings: signedness lives in the choice of operation
(`zext`/`sext`, `sitofp`/`uitofp`, `fptosi`/`fptoui`), never in a type.
`eq` compares bit patterns at any one width — including `ptr` (the verifier
requires only equal widths, and rejects floats for `ult`/`slt`); `ult` is
unsigned integer order, `slt` signed integer order. `and`/`or`/`xor` are
bitwise on the same patterns; `shl` shifts left, `shr` right logically and
`sar` right arithmetically (floor division) \u2014 shift amounts saturate at the
width rather than wrapping, and the verifier rejects floats for all six.
Integer arithmetic wraps modulo `2^N` at the instruction
width; there is no overflow flag, poison or trap from arithmetic.

`select %c, %a, %b` is the value form of `if` (`C13`): it yields `%a` for
a true condition and `%b` for a false one, with the width of the alternatives
— the same width `if`'s arms would have to agree on. It is a *pure* operation:
both alternatives are already computed values, so a backend may emit a
conditional move or `select` instruction, and the optimizer may fold, commute
and common it. It is therefore not a way to avoid evaluating one side: keep
`if` when an arm traps or is expensive. Arithmetic `addr %p, %i, 8` is the
scaled form (`C4`): `%p` advanced by `%i * 8` bytes in one operation.

Direct calls may recurse, return once, trap or diverge. Bindings execute in
order; an instruction result becomes available only after it, and only in
blocks its definition dominates (next section). There are no nested
expressions: every operation result that feeds another instruction is bound
to a local first.

## Values, literals and names

An operand (`arg`) is a local (`%name`) or a bare literal — naturals and
decimals carry **no** width annotation in LAIR. The verifier takes a
literal's width from its operand context:

- the binding annotation, for binary operands, conversion results, `load`
  results and `store` values;
- the callee's parameter widths for `call` (the fixed prefix only, for
  variadic callees), the target block's parameter widths on edges, the
  enclosing function's result width for `ret`, `1` for a `br` condition,
  the declared width for a global initializer, and the binding width for
  `asm` read-write (`+`) operands;
- where the context names no width — a `stack` size, an `addr` offset, extra
  `calli` arguments, a variadic call tail, `asm` inputs, a bare conversion
  operand — the literal is range-checked as `i64` and stands in as `i64`.

A natural denotes its unsigned value and must fit the context width:
`255` is a valid `i8` operand, `256` is not. A decimal (`1.5`) is an
IEEE-754 value: it is rejected unless the context width is `f32`/`f64`, and
an integer literal in a float context denotes that exact float value. There
are no signed literals and no leading zeros (`01` and `-1` are lexer
errors); a negative bit pattern is written as its unsigned value. The
printer never emits exponent form, signs or annotations on locals.

Names are one sigil plus a name token (`@get`, `%acc`, `^loop`); `@a.b` is a
single global, `%if` is a legal local. Function parameters, block
parameters, binding results and `asm` extras share **one namespace per
function**: a name is defined at most once anywhere in the function — even
in disjoint `br` arms — and a second definition is a duplicate-definition
error, not a shadow. Dominance decides availability: a use is legal only
when every path from `^entry` to it passes through the definition (checked
against the dominator tree, `AIR/src/cfg.cpp`). Function parameters are
available throughout; block parameters at block entry; edge arguments are
checked at the **source** terminator, in the environment there — never in
the target's. Text order after `^entry` means nothing.

## Control flow

- Execution starts at the first block, `^entry`. No edge may target
  `^entry` — neither `jump` nor either `br` slot (the CFG builder rejects
  it); loops go through ordinary parameterized blocks.
- A block ends in exactly one terminator. There is no fallthrough to the
  next text block. Forward references to blocks and functions are legal;
  both `br` slots may target the same block with different arguments.
- Edge arguments bind **simultaneously**: `jump ^again(%b, %a);` passes the
  old `%a` and `%b` at once, even on a self-edge. This is how loops carry
  state — there is no mutable variable and no hidden call stack of jumps.
- `br %c, ^yes(), ^no();` takes the first edge when `%c` is `1`, the second
  when `0`. The condition must have width `i1`.
- `ret %v;` returns to the caller; its operand must have the function's
  declared result width. `trap;` ends the computation abnormally and has no
  successor — it is not a return, a hint, or UB to be optimized into
  arbitrary behavior. Divergence (an infinite transfer cycle) is a third,
  distinct outcome.
- Unreachable blocks are legal in a standalone file (a syntactically unused
  AIR join can lower to one). The verifier still checks them, treating each
  as a root: only function parameters, its own block parameters and its own
  preceding results are available inside — a value defined in a dominating
  reachable block may **not** be used there. `lower` deletes unreachable
  blocks before its output is verified; the optimizer deletes orphans its
  folds strand (below).

## Modules, storage and calls

Signatures are indexed before any body is checked, so calls and `fnptr` may
forward-reference. Global names and function names share one module
namespace: a collision is rejected, as are duplicate functions and duplicate
globals.

- `global @g : i64 = 5;` defines storage with a literal initializer whose
  width must equal the declared type (range-checked). `pub global` exports
  the definition. `extern global @g : ptr;` names storage another object
  file owns. Bodies take addresses with `gptr @g : ptr`; the verifier checks
  that the name is a declared global, nothing about provenance — there is a
  single opaque `ptr` width, no address spaces, no pointee type in the IR.
- `extern fn @f(params) -> T;` is an import: signature only, no body. It
  joins the call table like a definition and is skipped by lowering, the
  optimizer and body verification. `pub` on a function is export only.
- A `call` must supply exactly the declared arguments in order and
  widths, and its annotation must equal the callee's result width. A
  variadic callee (`(param, ...)`) requires at least the fixed prefix,
  checked exactly; trailing operands may be any well-typed value — the
  producer owns their interpretation. A variadic marker with no fixed
  parameter is a syntax error.
- `fnptr @f : ptr` yields a function's code address (any declared function,
  defined or extern). `calli` calls through it: the verifier checks only
  that the target operand is `ptr` and the remaining operands are
  well-typed values of any width. The argument convention (closure
  environment placement, receiver passing, …) is entirely the producer's
  business — LAIR has no closure type.

## Memory operations

`ptr` carries no pointee type; the loaded size is the `load` annotation.
Everything below is an ordinary ordered binding in the block's sequence:

| Operation | Meaning |
|---|---|
| `load %p : T` | the value stored at the address, read as `T` |
| `store %p, %v : T` | write `%v` at `%p`; the result is `%v` itself |
| `addr %p, %n : ptr` | `%p` advanced by `%n` **bytes** (no element scaling — the producer multiplies) |
| `stack %n : ptr` | a fresh data-stack slot of `%n` bytes, owned by the enclosing frame; each execution of the binding (per loop iteration) yields a distinct slot |
| `vload` / `vstore` | the volatile forms of `load`/`store`: observable events the optimizer may neither forward from earlier state, eliminate, nor move across; a `vstore` invalidates all forwarding facts |
| `gptr @g : ptr` | the address of module storage `@g` |

The verifier checks widths and operand kinds only — not aliasing, bounds,
alignment or provenance. A `load` from a `ptr` the producer fabricated is
well-typed LAIR; keeping such programs meaningful is the producer's
contract, enforced (if at all) by facts above this layer.

### Inline assembly

`%q, %r = asm "template", "constraints", (operands) : T;` is an opaque
barrier: the template and constraint strings are GCC-style, the constraint
string is `outputs : inputs [: clobbers]`, and the operand list follows
constraint order — the incoming value of each `+` (read-write) output first,
in output order, then the inputs. Every output constraint must start with
`=` or `+`; the verifier counts outputs and inputs against the operand list
(`+` operands must have the binding width; inputs may be any width) and
binds one result per output, all of type `T`. The optimizer never removes,
folds or duplicates an `asm` binding, and it clears all memory-forwarding
facts across one. (The `:` type annotation in LAIR sits on the binding, as
for every instruction; only the strings and operand parentheses are part of
the `asm` form itself.)

## Conversions

Each conversion names its result type in the annotation; the operand keeps
its own width. The verifier enforces the direction rules:

- `trunc`: result strictly narrower (unsigned source). `zext`: strictly
  wider, zero-filled. `sext`: strictly wider, sign bit replicated. A
  same-width integer conversion of these three is rejected.
- `fpext` is exactly `f32 → f64`; `fptrunc` exactly `f64 → f32`.
- `sitofp`/`uitofp`: integer operand of width ≠ 1, float result.
  `fptosi`/`fptoui`: float operand, integer result of width ≠ 1. The
  producer picks signedness; the IR type does not carry it. (Rounding and
  overflow behavior of float→int conversions follows the target's
  conversion semantics; LAIR pins the widths, not the rounding.)
- `bitcast`: equal bit sizes on both sides, reinterpreting the bits
  (`f32 ↔ i32`, `f64 ↔ i64`). `ptr` has no bit size here and cannot be
  bitcast. There are no `uN` types to cast through.

## Lowering from AIR

`air4 lower` translates a verified AIR module by copying every binding
unchanged and rewriting only the transfers (`AIR/src/lower.cpp`; full contract
in [lowering.md](../AIR/specs/lowering.md)):

| AIR end | LAIR transfer |
|---|---|
| `⟨v \| ^exit⟩` (the `as` consumer) | `ret v;` |
| `⟨v \| ^k⟩` | `jump ^K(v);` |
| `jump ^k(args);` | `jump ^K(args);` (labels remapped) |
| `if c { A } else { B }` | `br c, ^a(), ^b();` with A, B in the two fresh blocks |
| `join ^k(params) { K } in { C }` | new block `^K(params):` for K (allocated **before** either body, so back-edges resolve); C is translated in the current block |
| `trap;` | `trap;` |

Generated block names are `^entry`, then `^b1`, `^b2`, … in allocation
order; the function's `as` consumer does not become a block. Blocks no edge
reaches are deleted, then the result is verified. Extern functions and
globals pass through (a global's initializer annotation is dropped, as all
LAIR literals are bare). The checked-in examples in
[examples/](examples/) pair each AIR file with hand-authored LAIR of the
same meaning and observable behavior — they are **not** `lower` output
(their block names are the author's), which is the point: block names are
not semantics. Real `lower` output keeps the forwarding shells an `if`
creates (e.g. `^b2: jump ^b1(%x);`); removing those is the optimizer's job.

## Canonical printing

`air4 fmt` verifies, then prints (`AIR/src/write.cpp`). Canonical form:

- header, then all globals (in declaration order, `pub`/`extern` spelled,
  initializer bare), a blank line, then functions in order, separated by
  blank lines — declaration order between the two groups is normalized:
  globals always print before functions, whatever the input order was.
- `pub fn @f(%x: i8, ...) -> i8 {`, entry as bare `^entry:`, other blocks
  with their parameter list even when empty. Bindings print as
  `%name = op operands : type;` — annotation always present, literals bare,
  `call`/`calli` arguments parenthesized, `gptr`/`fnptr` bare, `asm`
  strings then parenthesized operands. Terminators end with `;`.
- Comments are dropped; a final newline is emitted.

The checked-in `.lair` files are canonical: `AIR/tests/check.sh` requires
`fmt` to reproduce them byte-for-byte, and `lower`/`optimize` output to
re-verify and re-print identically.

## What a verifier owes

`air4 check` (syntax, then `verify`) rejects, with a located diagnostic:

1. **Envelope.** Wrong/missing version, second header, trailing input,
   duplicate module-level names, a global initializer that is not a literal
   of the declared width, a global colliding with a function. Extern
   declarations contribute signatures/storage declarations only.
2. **Graph.** No `^entry` parameter list; a non-entry block without
   parameters; duplicate block labels; an edge to `^entry` or to an unknown
   block; an edge whose argument count/widths mismatch the target's
   parameters; a block with no terminator or a binding after it.
3. **Names.** Any name defined twice in a function; any use that is
   undefined or not dominating (including uses of reachable-block values
   inside unreachable blocks, and uses of a block's results in a sibling).
4. **Types.** Every annotation rule in the tables above: conversion
   directions and equal-size `bitcast`, float-operand rules, `ult` on
   floats, call arity/widths and annotation-vs-signature agreement,
   variadic prefix discipline, `ptr` operand requirements, `asm`
   constraint shape and operand count, literal range and decimal/float
   agreement, `br` condition `i1`, `ret` against the signature.

Verification establishes well-formedness of the graph as written. It does
**not** establish equivalence to any AIR source — a well-typed LAIR file
can still implement the wrong function (swap a loop's back-edge operands
and every check passes). Equivalence is an observable-behavior claim,
tested separately (`AIR/tests/behavior.cpp` evaluates the example pairs);
lowering carries the simulation obligation, not the verifier.

## Optimization stage

`air4 optimize` on AIR input runs, in order: the structured AIR pass
(`optimize_air`), lowering, then the LAIR pass (`optimize`); on LAIR input
it runs only the LAIR pass. Both passes are opt-in and budget-bounded: on
exhaustion the candidate is discarded whole and the verified input is kept
— exhaustion is reported, never silently committed as a partial rewrite.
Ordinary `check`/`fmt`/`lower` never optimize.

The LAIR pass (`AIR/src/optimize.cpp`) repeats rounds of jump threading →
range-facts refresh → per-block cleanup → per-block e-graph → orphan
deletion until a round makes no progress:

- **Jump threading** bypasses empty jump-only blocks and splices
  single-predecessor blocks into an unconditional predecessor, composing
  edge arguments (refuses when a parameter is named by another block, on a
  self-tail, or into a conversion operand). 
- **Same-block cleanup** folds constant and identity pure integer ops,
  reuses identical pure expressions, reassociates adjacent constants,
  removes dead pure results, forwards loads from an earlier load/store to
  the same resolved stack address (byte-range-aware; cleared by calls,
  unresolved stores, `vstore`, `asm` and unknown effects), and folds
  branches/comparisons whose value the range facts prove ([analysis.md](analysis.md)).
  Only `add/sub/mul/eq/ult` are treated as pure-and-removable here; floats,
  conversions, memory ops, calls and `asm` keep their bindings.
- **Per-block e-graph** saturates equalities over wrapping integer ops
  (identities, constant folds, reassociation chains) and substitutes each
  class's representative; capped per block (4096 nodes, 30 rounds) — a cap
  abandons that block's stage, never the run.
- **Orphans** left by a folded branch are deleted; a deleted `trap` block
  whose guard the facts retired is counted in the report.

Individual passes can be disabled (`OptimizeBudget` flags `no_thread`,
`no_mem`, `no_trap`, `no_egraph` — used by tests to prove a pass is what
moved). The structured AIR stage, its budgets, and the corpus gate that
measures total movement live in [optimization.md](../AIR/specs/optimization.md).

## Commands

From `AIR/` (`build/air4`):

| Command | LAIR behavior |
|---|---|
| `check FILE` | parse + verify; silent on success |
| `fmt FILE` | verify, then print canonical text |
| `lower FILE [-o OUT]` | AIR input only; writes LAIR (stdout, or `OUT`) |
| `optimize FILE [-o OUT]` | AIR: AIR pass + lower + LAIR pass. LAIR: LAIR pass only. Writes LAIR |
| `optimize-air FILE [-o OUT]` | AIR input only; writes AIR |
| `facts FILE` | lower if AIR, then print the range-facts JSON report |
| `ops FILE` | JSON counters (bindings, callis, traps, joins/cuts on AIR input, …) |
| `stats FILE` | per-function op histogram (the cost report) |
| `grammar lair` | report the predictive grammar derived from this file's fence |

`FILE` may be `-` for stdin. Exit codes: 0 success, 1 invalid input,
2 usage/IO/internal.

## Examples and tests

- [examples/sum.lair](examples/sum.lair) — a loop: entry jump into a
  parameterized header block, back-edge with simultaneous arguments. Its
  AIR pair is `../AIR/examples/sum.air`; `sum(3) = 6`.
- [examples/tick.lair](examples/tick.lair) — saturation at 255 by branch,
  not by overflow.
- [examples/guard.lair](examples/guard.lair) — an unsigned guard that
  traps at 16, then a call through a join; the branch fact `[0,15]` on the
  join parameter is the worked example in [analysis.md](analysis.md).
- [tests/fold.lair](tests/fold.lair), [tests/thread.lair](tests/thread.lair),
  [tests/dead.lair](tests/dead.lair) — optimizer fixtures: `optimize` must
  fold the first to `ret 5;`, thread `^mid` away in the second, and drop
  `%dead` in the third (`AIR/tests/check.sh` pins all three).
- `make -C AIR test` runs the full gate: canonical-form checks on every
  example and fixture, lowering re-verification, the EBNF differential
  against this fence, and the behavior/facts/optimizer suites
  (`AIR/tests/behavior.cpp`, `AIR/tests/facts.cpp`, `AIR/tests/optimize.cpp`).

## Not in LAIR

- AIR structure: `let`, `if`, `join`, cuts, `as` consumers, `def`. The
  parser names the LAIR replacement in its diagnostic.
- Instructions for atomics, syscalls, vectors or aggregate values. In
  lowered output these are ordinary `extern fn` imports called with `call`
  (the AIR emitter synthesizes them); LAIR itself has no such opcodes.
- Address spaces, provenance, alignment or bounds rules for `ptr`; a
  closure or function type (`fnptr`/`calli` are untyped beyond `ptr`);
  an implicit entry point such as `@main`; implicit fallthrough; shadowing.
- Dialect operations. An extension must be added to the grammar, parser,
  verifier, printer and optimizer together (see
  [extensions.md](../AIR/specs/extensions.md)) — there is no escape hatch syntax.
