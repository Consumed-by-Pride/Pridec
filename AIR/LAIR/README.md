# LAIR 4.0 · Lowered Abstractive Intermediate Representation

**Core draft 0.1.** LAIR is a typed control-flow graph serialized as text. An independent author may write it directly. No AIR module, compiler-private type environment or particular backend is needed to read one. The [shared text rules](../specs/text.md) define its tokens, parameter lists, widths and arithmetic.

A function is a list of named basic blocks. Execution starts in the first block. Each block computes zero or more results and ends with exactly one transfer. A block parameter is a value supplied by the edge that entered the block. For example, `jump ^again(%b, %a);` passes both **old** values at once, even on a self-edge.

**Optimizing form (design 0.2):** [extended SSI + regional dependencies](regions.md). Branch-local facts live on edges, merges use block parameters, and regions describe which computations depend on which values and effects. These views are derived on demand, not extra instructions in a file.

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
binding  = local, {",", local}, "=", instr, ";" ;
instr    = op, arg, ",", arg, ":", type | cvt, arg, ":", type
         | "load", arg, ":", type | mem, arg, ",", arg, ":", type
         | "gptr", global, ":", type
         | "asm", string, ",", string, ",", args, ":", type
         | "call", global, args, ":", type ;
op       = "add" | "sub" | "mul" | "eq" | "ult"
         | "fdiv" | "feq" | "flt" | "fle" ;
cvt      = "trunc" | "zext" | "sext"
         | "fpext" | "fptrunc" | "sitofp" | "uitofp"
         | "fptosi" | "fptoui" | "bitcast" ;
mem      = "store" | "addr" ;
arg      = local | natural | decimal ;
args     = "(", [arg, {",", arg}], ")" ;
edge     = dest, args ;
term     = "ret", arg, ";" | "trap", ";" | "jump", edge, ";"
         | "br", arg, ",", edge, ",", edge, ";" ;
```

`^entry:` has no block parameters. Other blocks use parentheses even if empty. No implicit fallthrough; block order after entry has no execution meaning. `^entry` cannot be a branch target. The directions of the annotations matter:

| Form | How to read it |
|---|---|
| `%v = sub %x, 1 : i32;` | Both operands and result are `i32`. |
| `%b = ult %x, 8 : i32;` | Both operands are `i32`; the result is `i1`. |
| `%v = sext %x : i64;` | `%x` is `i32`; the result is `i64`. For a conversion the annotation is the result, not the operand width. |
| `%v = load %p : i64;` | `%p` is `ptr`; the result is `i64`. |
| `%u = store %p, %v : i64;` | `%p` is `ptr`, `%v` is `i64`; the result is `i64` — the stored value. |
| `%q = addr %p, %n : ptr;` | `%p` is `ptr`, `%n` is an integer offset in bytes; the result is `ptr`. |
| `%v = fdiv %x, %y : f64;` | Both operands are `f64` (IEEE division, total); the result is `f64`. |
| `%b = flt %x, %y : f64;` | Both operands are `f64`; the result is `i1`. Any NaN comparison is false. |
| `%r = sitofp %n : f64;` | `%n` is an integer; the result is `f64`. For a conversion the annotation is the result. |
| `%u = bitcast %f : u32;` | `%f` is `f32`; the result is `u32` carrying the same bits. |
| `%v = call @f(%x) : i8;` | Result is `i8`, which must match `@f`. Arguments are typed by its signature. |
| `br %b, ^yes(), ^no();` | The condition is `i1`. Transfer to the first edge for 1, second for 0. |
| `jump ^next(2, %v);` | Destination parameters determine operand types, including literals. |
| `ret 0;` | The enclosing function's result type determines the width. |
| `trap;` | Abnormal termination of the computation, not a return or optimization hint. |

Direct calls may recurse, return once, trap or diverge. Execute instructions in order. There are no nested expressions, implicit extensions, untyped holes, poison literals or assumed overflow flags. For every integer literal, check range before converting it to the indicated width. A block has no transfer to its textual neighbor unless explicitly stated.

## Independent verifier

1. **Index.** Build the signature table, then each function's block and value tables. Forward references to functions and blocks are allowed. Reject duplicate global functions, block names or SSA definitions. Function parameters, block parameters and instruction results share the function's value namespace.
2. **Build the graph.** Require one entry, one terminator per block, defined targets in the same function, and no edge to entry. Each edge must match the destination's parameter list. Both arms of a branch can target the same block with different arguments.
3. **Check availability.** A definition dominates a use when every path from entry to that use goes through the definition first. Function parameters are available throughout. Block parameters are defined at block entry. Within a block an instruction result becomes available only after that instruction. Check edge arguments at the **source terminator**, not inside the target. Never use text order across blocks as a substitute for dominance.
4. **Unreachable blocks.** Permit them so a syntactically unused AIR join can be lowered. Still check their signatures, edges, names and types. Within such a block allow function parameters, its own block parameters and preceding local results only; use explicit edges with arguments to carry other values. This avoids vacuous dominance in disconnected cycles.
5. **Type-check.** Enforce all operand, result and literal rules above. Check exported interfaces just like private ones. Verification never implies equivalence to another file.

## Later design, not legal syntax yet

Before this can be an LLVM-level alternative, specify target layout, pointer provenance and address spaces, aggregates, memory ordering, atomics, synchronization, floating-point modes, vectors, exceptional edges, indirect calls, calling conventions, linking and debug metadata. For each addition define observable behavior, a verification rule, a lowering example and a counterexample. Prefer explicit trapping or wrapping instructions over silently inheriting another IR's undefined behavior. Do not assume a particular host pointer width or native integer ABI.

Start with [a loop](examples/sum.lair) and [its source meaning](../examples/sum.air). The [workbook](../examples/README.md) shows why a well-typed graph can still be the wrong translation.
