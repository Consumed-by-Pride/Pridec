# Shared text conventions · core draft 0.1

Both languages use UTF-8, are case-sensitive, and have an explicit header. A file is exactly one module. The header is the first non-comment construct. `air 4.0;` and `lair 4.0;` select different grammars. Read `4.0` as an exact version token in that position, never as a floating-point number. Reject `4.00`, `4.1`, `4.0 low`, a second header and trailing non-comment tokens. Conventionally AIR text lives in files named `.air` and LAIR text in files
named `.lair`; extensions are hints, not dispatch authority — the header
selects the grammar, and `air4 lower`/`air4 optimize` write their `-o`
target under that convention.

In the grammars quoted words are terminals; `|` chooses alternatives, `[X]` means optional and `{X}` means zero or more. Parentheses outside quotes group grammar expressions. Whitespace is permitted between tokens, not inside one. The common lexical definitions are:

```ebnf
letter  = "A" … "Z" | "a" … "z" | "_" ;
digit   = "0" … "9" ;
name    = letter, {letter | digit | "."} ;
global  = "@", name ;
local   = "%", name ;
dest    = "^", name ;
natural = "0" | ("1" … "9"), {digit} ;
decimal = ("0" … "9"), {digit}, ".", ("0" … "9"), {digit} ;
string  = "\"", {strchar}, "\"" ;
strchar = escape | "\t" | " " … "!" | "#" … "~" ;
escape  = "\\", ("\"" | "\\" | "n" | "t" | "r" | "0") ;
type    = "i1" | "i8" | "i16" | "i32" | "i64" | "ptr" | "f32" | "f64" ;
param   = local, ":", type ;
params  = "(", [param, [paramtail]], ")" ;
paramtail = ",", (param, paramtail | "...") ;
```

A sigil and its name are one token: `@f`, not `@ f`. Scan maximal names. `@a.b` is a single symbol, not a field access. Sigils keep names separate from keywords: `%if` is legal. A single module name is not a callable declaration. Function names must be unique within the module, local and destination names within their respective per-function namespaces. No implicit imports, overload resolution, entry point or reserved `@main`. `pub` exports a function; it does not change evaluation.

Spaces, tabs, CR and LF separate tokens. CRLF counts as one newline, as do lone CR and LF. Reject an initial byte-order mark, malformed UTF-8 and embedded NUL, including malformed bytes or NUL inside comments. `//` starts a comment through end of line or EOF. No block comments, escaped names or implicit semicolons in this slice. A string is a double-quoted run of bytes that never spans a line; the only escapes are `\"`, `\\`, `\n`, `\t` and `\r`, `\0` (a NUL byte), and any other backslash is rejected. Strings carry asm templates and constraint lists — no other production takes one. `...` is one token, the trailing variadic marker of a parameter list. Recognize `->` as one token. AIR accepts either `⟨` and `⟩` (U+27E8 and U+27E9) or `<` and `>` as cut punctuation. The corresponding left and right tokens have identical meanings in either spelling. No Unicode normalization or visually similar substitutes. LAIR needs only ASCII outside comments.

### Shared value model

`iN` is an N-bit vector. The integer spelling is unsigned decimal in `[0, 2^N)`. `255:i8` is valid in AIR; `256:i8`, `-1:i8` and `01:i8` are not. Negative signed numbers can be represented by their bit patterns. `i1` has values 0 and 1. No implicit widths, coercions or truthiness. LAIR takes a literal's width from the explicit operand context instead of attaching it to the literal.

`f32` and `f64` are IEEE-754 binary32 and binary64 values. Arithmetic is `add`, `sub`, `mul` and `fdiv`, all pure and total under IEEE-754: division by zero yields ±∞, `0/0` yields NaN, and NaN propagates — no trap, no undefined result. `feq`, `flt` and `fle` are the IEEE comparisons, also total: any comparison involving NaN is false. The integer `eq` stays a bit-pattern comparison, `ult` is the unsigned integer ordering and `slt` the signed one. `and`, `or` and `xor` are the bitwise operators on the same patterns; `shl` shifts left, `shr` shifts right logically and `sar` shifts right arithmetically on the signed value (floor division) \u2014 shift amounts at or beyond the width saturate rather than wrap. The verifier requires equal operand widths (a `ptr` equality is admissible) and rejects float operands in the ordering and bitwise/shift roles. Signedness is not part of a float: `sitofp`/`uitofp` name the integer's signedness when an integer becomes a float, `fptosi`/`fptoui` name it when a float becomes an integer — the producer picks from the source and target types it knows. `fpext`/`fptrunc` widen and narrow between the two float widths. `bitcast` reinterprets the bits across types of equal size (`f32` ↔ `i32`, `f64` ↔ `i64`) and changes no bits. There are no `uN` type spellings; signedness is carried by the choice of operation, not the type. Float literals are plain decimals (`1.5:f64` in AIR, bare `1.5` in LAIR); the printer never emits an exponent form, so what it prints lexes back unchanged. NaN and infinities are computed, never written as literals. An integer literal in a float position denotes that exact value (`5:f64` is `5.0`); a decimal literal in an integer position is rejected.

| Operator | Inputs | Output | Exact meaning |
|---|---|---|---|
| `add`, `sub`, `mul` | two `iN` | `iN` | mathematical sum, difference or product modulo `2^N` |
| `eq` | two `iN` | `i1` | 1 iff bit patterns match |
| `ult` | two `iN` | `i1` | 1 iff first unsigned value is less than second |
| `slt` | two `iN` | `i1` | 1 iff first signed value is less than second |
| `and`, `or`, `xor` | two `iN` | `iN` | bitwise AND, OR, XOR of the bit patterns |
| `shl` | two `iN` | `iN` | first value shifted left by the second; an amount \u2265 N yields 0 |
| `sar` | two `iN` | `iN` | arithmetic right shift of the signed first value (floor division by 2^amount); an amount \u2265 N yields 0 or all-ones by sign |
| `shr` | two `iN` | `iN` | logical right shift of the unsigned first value; an amount \u2265 N yields 0 |

Both inputs must have the same width. All twelve operators are pure and total. No implicit overflow assumptions, poison, traps or host-language signed overflow. This is a small defined baseline, not a choice of arithmetic for every source language.

Three conversion operators change the width. Each takes one input and names its result type where the language grammar annotates an instruction (`let %r = sext(%x) : i64;` in AIR, `%r = sext %x : i64;` in LAIR):

| Operator | Input | Result | Exact meaning |
|---|---|---|---|
| `trunc` | `iN` | `iM`, M < N | the low M bits of the input |
| `zext` | `iN` | `iM`, M > N | the input in the low N positions, zeros above |
| `sext` | `iN` | `iM`, M > N | the input with bit N−1 copied into every position at or above N |

A conversion whose result width equals its input width is not a conversion and is rejected (the one exception is `bitcast`, which requires exactly equal bit sizes and reinterprets rather than converts). A pointer is the one non-integer that converts: `bitcast` between `ptr` and `i64` reads or names the address as its 64-bit value, and is the only pointer/integer conversion. The three conversions are pure and total like the twelve operators. Signedness is not part of an `iN`: a producer that knows a value is negative chooses `sext`, one that knows it is not chooses `zext`.

`ptr` is an opaque address; the IR carries no pointee type. Four memory operations give it meaning, and each is an ordered binding like `call` — its position in the binding list is its order:

| Operation | Inputs | Output | Exact meaning |
|---|---|---|---|
| `load` | `ptr` | the annotated type | the value stored at the address |
| `store` | `ptr`, `T` | `T` | writes the value at the address; returns that value |
| `addr` | `ptr`, `iN` | `ptr` | the address advanced by the offset's **byte** value |
| `stack` | `iN` | annotated `ptr` | a fresh data-stack slot of the argument's **byte** size |

`load` names its result type because the pointer does not. `store` returns its value operand: the binding grammar always binds a result, and returning the value keeps the write forwardable. `addr` scales nothing — a producer that thinks in elements multiplies before the call. `stack` names its result type for the same reason as `load`: it produces a pointer out of a byte count. A `stack` slot belongs to the frame of the function whose body contains the binding — it is live from the binding until that function returns, and every execution of the binding (a loop body runs it each iteration) yields a distinct slot. The verifier checks types, not provenance: address spaces, alignment and bounds are reserved refinements, not current rules, and no rule ties a `ptr` back to the slot it came from.

### Text stability goal

Print one header line, one module, declarations and operands in input order, decimal literals in shortest form, one space after `,` and `:` except for AIR literal annotations, LF endings and a final newline. Use the Unicode cut spelling in canonical AIR. Preserve symbol names; omit comments in canonical output. The specimens illustrate preferred layout. Exact byte formatting is not frozen. Future tests must compare parsed structure as well as printer idempotence; a stable printer that drops operands is still wrong.
