# AIR 4.0 · semantic kernel

**Core draft 0.1.** Read the [shared tokens and arithmetic](text.md) first. The only evaluation strategy in this fragment is strict call by value. The unit of execution is a command, not a list of expressions whose last value is implicitly returned.

## Surface grammar

```ebnf
file     = "air", "4.0", ";", "module", global, "{", {decl}, "}" ;
decl     = function | extern | gdef | gextern ;
function = ["pub"], "def", global, params, "->", type, "as", dest, body ;
extern   = "extern", "def", global, params, "->", type, ";" ;
gdef     = ["pub"], "global", global, ":", type, "=", (natural | decimal | string), ":", type, ";" ;
gextern  = "extern", "global", global, ":", type, ";" ;
body     = "{", command, "}" ;
command  = {binding}, end ;
binding  = "let", local, {",", local}, "=", operation, ";" ;
operation = op, "(", value, ",", value, ")" | cvt, "(", value, ")", ":", type
         | "load", "(", value, ")", ":", type
         | "vload", "(", value, ")", ":", type
         | "stack", "(", value, ")", ":", type
         | "fnptr", "(", global, ")", ":", type
         | "gptr", "(", global, ")", ":", type
         | "calli", args, ":", type
         | "asm", string, ",", string, ",", args, ":", type
         | "select", "(", value, ",", value, ",", value, ")"
         | mem, "(", value, ",", value, ")" | "call", global, args ;
op       = "add" | "sub" | "mul" | "eq" | "ult" | "slt" | "and" | "or" | "xor" | "shl" | "sar" | "shr"
         | "fdiv" | "feq" | "flt" | "fle" ;
cvt      = "trunc" | "zext" | "sext"
         | "fpext" | "fptrunc" | "sitofp" | "uitofp"
         | "fptosi" | "fptoui" | "bitcast" ;
mem      = "store" | "addr" | "vstore" ;
value    = local | (natural | decimal), ":", type ;
args     = "(", [value, {",", value}], ")" ;
end      = "⟨", value, "|", dest, "⟩"
         | "if", value, body, "else", body
         | "join", dest, params, body, "in", body
         | "jump", dest, args, ";"
         | "trap", ";" ;
```

A body has exactly one final command. No fallthrough after a cut, implicit return, anonymous discard or side effect inside a value. `let` binds an operation result, not an arbitrary expression. To pass a call's result to another call, bind the first result explicitly. This makes order visible even if future calls perform effects.

## Binding and control

- Collect all module function signatures before checking bodies. Functions may be recursive. Every call must resolve here and supply exactly the declared argument types in order. The result is the declared return type. All functions return a single value on normal completion. A callee whose parameter list ends in `...` is variadic: the call must supply at least the fixed prefix with exactly the declared types, and each trailing operand is any well-typed value — the producer owns their interpretation.
- Module storage is declared at the top level: `global @g : i64 = 5:i64;` defines bytes with a literal initializer whose type matches the declaration, a byte blob `global @s : i8 = "hi\0" : i8;` defines the bytes of a string, one `i8` cell each, including the NUL written as `\0` (its type is `i8` and the string is the whole initializer; `gptr` and `addr` reach each byte), `extern global @g : ptr;` names bytes another object file defines, and `pub global` exports a definition. Global names share the module namespace with functions — a collision is rejected. Bodies take an address with `let %p = gptr(@g) : ptr;`: the operand must name a declared global, the result is always `ptr`, and `gptr` is an ordered binding like `call` — its address is a constant, but AIR keeps the state chain honest and the optimizer may not reorder across it.
- Function parameters are in scope throughout the body. `as ^done` binds a distinguished return consumer expecting one value of the declared return type. It does not bind a value named `%done`.
- `let %v = op; C` evaluates `op` once and binds its result only in `C`. Local names do not escape their lexical scopes. Branches inherit the same environment and cannot see each other's new bindings. No shadowing, even in disjoint branches, in this interchange format; rename source binders during elaboration.
- `select(%c, %a, %b)` is the value form of the same choice (kernel addition, C13): `%c` must be `i1`, `%a` and `%b` must share one type and the result is that type. It yields `%a` for 1 and `%b` for 0. Both alternatives are operands, so both are already evaluated — unlike `if`, `select` never suppresses an arm's trap or cost, which is exactly why it is a *pure* operation the optimizer may fold, commute and common. Use `if` when the unselected side must not run.
- `if v { A } else { B }` requires `v : i1`. Execute only `A` for 1 or `B` for 0. A trap or nonterminating call in the unselected arm must not execute.
- `join ^k(params) { K } in { C }` defines a local continuation and starts with **C**, not K. `^k` is in scope in both bodies, so K may loop. Its parameters are in scope only in K. K sees the surrounding lexical environment, not new names bound inside C. No continuation escapes its function.
- `jump ^k(args);` transfers control to a local join, binding all arguments simultaneously, with exact arity and types. There is no return to the jump site. `⟨v | ^k⟩` transfers one value to a unary join or to the function's return consumer. `jump` is not a second spelling for function return.
- `trap;` ends the entire computation abnormally. It has no successor, no fabricated return value and cannot be optimized into arbitrary behavior. An infinite sequence of transfers diverges; it is not a trap.
- A conversion binding `let %r = sext(%x) : i64;` is the only binding whose result type is written: the operand carries its own width and the annotation names the result. `trunc` requires a narrower result, `zext` and `sext` a wider one; a same-width conversion is rejected. The conversion operators and their exact meanings are defined in the [shared value model](text.md).
- Float arithmetic reuses the operator spelling with float operands: `add`/`sub`/`mul` are IEEE-754 on `f32`/`f64`, and `fdiv` is IEEE division — total, yielding infinities and NaN instead of trapping. `feq`/`flt`/`fle` are the IEEE comparisons producing `i1` (NaN compares false); `eq` remains the bit-pattern comparison, `ult` the unsigned integer ordering and `slt` the signed one; `and`/`or`/`xor` are bitwise and `shl`/`sar`/`shr` are the left, arithmetic-right and logical-right shifts (saturating amounts). The float conversions ride the same annotated-unary binding as `trunc`/`zext`/`sext`, and `bitcast` reinterprets equal bit sizes. Exact meanings are defined in the [shared value model](text.md).
- `let %a = bitcast(%p) : i64;` reads a pointer as its 64-bit address and `let %p = bitcast(%a) : ptr;` names an address from an `i64`. These are the only pointer/integer conversions; other widths go through `zext`, `sext` or `trunc` on the `i64`.
- `fnptr` and `calli` carry function values (decision 5). `let %p = fnptr(@f) : ptr;` names a module function's code address; `let %r = calli(%fp, %env, %a) : i64;` calls through a code pointer with an explicit argument list and result type, because the callee's signature is not recoverable from the operand. Both are ordered bindings like `call`: their effects ride the state chain in binding order. The argument convention is the producer's business — AIR checks that the target is a `ptr` and that each argument is a well-typed value, not that they match any signature.
- `load`, `store`, `addr` and `stack` are ordered bindings: like `call`, their effects ride the state chain in binding order and the optimizer may not reorder across them. `let %v = load(%p) : i64;` names the loaded type; `let %u = store(%p, %v);` returns `%v`; `let %q = addr(%p, %n);` adds a byte offset; `let %s = stack(%n) : ptr;` reserves `%n` bytes of data stack. Their exact meanings are defined in the [shared value model](text.md).
- `vload` and `vstore` are the volatile forms of `load` and `store`: same operands, same result types (`vload` annotates its loaded type, `vstore` returns the stored value), but both are observable events — the optimizer may neither forward a `vload` from earlier state nor eliminate either operation, and a `vstore` invalidates all forwarded load/store facts. Producers emit them where the source marks a memory access volatile; AIR does not add ordering beyond the binding chain above.
- `let %r = asm "template", "constraints", (operands) : T;` carries inline assembly as an opaque barrier. The template and the constraint list are strings (the [shared lexer](text.md) defines them). The constraint list is `outputs : inputs [: clobbers]` in GCC operand order: outputs are comma-separated constraint strings, inputs follow after the second colon, clobbers after the third — empty fields are written as empty. Every output names a result local — `let %q, %rem = asm ...;` binds them in order, all of type `T` — and an output constraint starting with `+` also takes its incoming value as an operand, so the operand list is the `+` values in output order followed by the input values. The template's operand numbering follows the constraint order. An asm binding is ordered like `call`: its effects ride the state chain, it may read or write any memory its template reaches (so it kills all forwarded load/store facts and escapes every slot operand), and it is never removed even when its results are unused. Several result names are an asm-only shape; every other operation binds exactly one.

## How the calculus fits

Separate the value context `Γ` from the destination context `Δ`. A producer supplies a value of some type; a unary consumer accepts that type. A cut is well formed if both sides agree:

```text
Γ ⊢ v : T       Δ(^k) = (T)
──────────────────────────────
Γ ; Δ ⊢ ⟨v | ^k⟩ command
```

For a join extend Δ with its parameter types while checking **both** bodies, and extend Γ with its parameter names only while checking the continuation body. A jump generalizes a cut to a tuple of arguments without allocating a tuple object.

In classical notation `μ α.c` binds a **continuation** and produces a term; `μ̃ x.c` binds a **value** and forms a consumer. They are not interchangeable. The following is explanatory metalanguage, **not extra parser syntax**:

```text
function body with return ^r    ↦  μ r.C
let %x = P; C                    ↦  ⟨P | μ̃ x.C⟩
⟨v | μ̃ x.C⟩                     ↦  C[v/x]       when v is a value
⟨μ r.C | K⟩                     ↦  C[K/r]       for the receiving continuation K
```

Substitution is capture-avoiding. Evaluate a non-value producer before substituting it for a value variable. Operationally a call saves its caller's remaining command and environment, enters the callee with the evaluated arguments and resumes the saved command once on normal return. Even an unused result cannot justify deleting a possibly trapping or diverging call. The restriction to named joins avoids an ambiguous choice of reduction strategy in the first syntax.

## What a verifier owes

Check every declaration and branch, including statically dead paths. Reject duplicate binders, undefined names, out-of-scope captures, non-`i1` conditions, mismatched argument widths and returning to a destination of the wrong type. Distinguish lexical failure, parse failure, binding failure and type failure. A nonterminating but well-typed loop is legal. No proof of termination or compulsory borrowing policy is implied.

See [the lowering rules](lowering.md) and [negative examples](../examples/README.md) for tests of these distinctions.
