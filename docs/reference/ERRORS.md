# Diagnostic index

Generated from the front end's call sites by `tools/error_index.py`;
`make test-codes` fails when this file is stale. Messages are the
templates the code was first emitted with — the text at a given site
may carry names and values.

**151 distinct codes.** A code is stable; the message is not a
contract. Run the compiler on a file (`./pfrontc FILE.pie`) to see a
code with its line, column, snippet and help note.

| code | phase | severity | message | sites |
|---:|---|---|---|---:|
| 1001 | parse | error | expression nests too deeply | 1 |
| 1002 | resolve | error | expression nests too deeply to resolve | 1 |
| 2001 | module | error | circular module dependency | 2 |
| 2002 | module | error | cannot find module for this import | 1 |
| 2003 | module | error | module file exists but could not be read | 1 |
| 2004 | module | error | cannot open input file | 1 |
| 2010 | lex | error | _(message built at run time)_ | 2 |
| 3001 | resolve | error | unresolved import: this module could not be loaded | 1 |
| 3002 | resolve | error | this name is not exported by the imported module | 1 |
| 3003 | resolve | error | unknown type name | 1 |
| 3004 | resolve | error | this module does not export that name | 2 |
| 3005 | resolve | add | a similarly named declaration exists | 3 |
| 3006 | resolve | error | unknown struct type in literal | 1 |
| 3007 | resolve | error | break/continue used outside a loop | 1 |
| 3008 | resolve | advisory_hint | assignment to a binding not declared `mut` | 1 |
| 3010 | resolve | warn | duplicate binding in one pattern | 1 |
| 3011 | resolve | error | anytype is only valid as a function parameter type | 1 |
| 3020 | resolve | error | recursive type has infinite size | 1 |
| 3030 | resolve | error | array length must not be negative | 1 |
| 3031 | resolve | error | array length overflows a 64-bit integer | 1 |
| 3032 | resolve | error | division by zero in array length | 2 |
| 3033 | resolve | error | enum discriminant is not a constant expression | 1 |
| 3034 | resolve | error | division by zero in constant expression | 2 |
| 3035 | resolve | error | shift amount out of range (must be 0..63) | 1 |
| 3040 | resolve | error | binding is used in its own initialiser | 2 |
| 3050 | resolve | error | this declaration is private to its module | 2 |
| 3051 | resolve | error | public declaration exposes a private type | 1 |
| 3100 | resolve | error | _(message built at run time)_ | 4 |
| 3101 | resolve | advisory_hint | inferred type refers to itself | 1 |
| 3102 | resolve | advisory | _(message built at run time)_ | 3 |
| 3103 | resolve | advisory | tuple index is past the end of the tuple | 1 |
| 3104 | resolve | advisory | _(message built at run time)_ | 3 |
| 3105 | resolve | advisory | _(message built at run time)_ | 1 |
| 3200 | resolve | error | quotation nesting exceeds the maximum stage level | 1 |
| 3201 | resolve | error | splice appears outside a quotation | 1 |
| 3202 | resolve | error | cross-stage variable escape | 1 |
| 3203 | resolve | error | variable is not captured by the box environment | 1 |
| 3210 | resolve | error | unknown opcode in this dialect | 1 |
| 3211 | resolve | error | wrong number of operands for this dialect opcode | 1 |
| 3220 | resolve | error | scoped operation resumed more than once | 1 |
| 3225 | resolve | warn | graph edge names a node this graph does not declare | 1 |
| 3230 | resolve | error | `ub!` outside an `unsafe` block | 1 |
| 3240 | resolve | error |   gradual sorts    : %d exprs, %d contradictions\n | 1 |
| 3250 | resolve | error | stage level exceeds the maximum nesting depth | 1 |
| 3260 | resolve | error | generic instantiation does not terminate | 1 |
| 3270 | resolve | advisory | cannot verify this type parameter's bound | 2 |
| 3271 | resolve | advisory_hint | one type parameter is used at two different types | 1 |
| 3272 | resolve | advisory_hint | this type parameter appears only in the result | 1 |
| 3273 | resolve | advisory_hint | generic instantiation nests very deeply | 1 |
| 3280 | resolve | error | `comptime` expression is not computable at compile time | 1 |
| 3290 | resolve | error | function performs effects not listed in its signature | 1 |
| 3291 | resolve | add | effects reach the entry point unhandled | 2 |
| 3292 | resolve | advisory_hint | binding is annotated with an uninhabited type | 1 |
| 3300 | resolve | error | box environment is not available here | 1 |
| 3301 | resolve | add | modal type mismatch | 1 |
| 3302 | resolve | error | cannot run an open code fragment | 1 |
| 3310 | resolve | error | value is assigned more than once (SSA form required) | 1 |
| 3311 | resolve | error | use is not dominated by its definition | 1 |
| 3312 | resolve | error | operands of this opcode must share one type | 1 |
| 3313 | resolve | error | effectful operand passed to a Pure opcode | 1 |
| 3320 | resolve | advisory_hint | duplicate impl: this type already implements this interface | 1 |
| 3321 | resolve | advisory_hint | impl is missing a method the interface requires | 1 |
| 3330 | resolve | advisory_hint | assignment to a binding not declared `mut` | 1 |
| 3331 | resolve | advisory | assignment to a `const` binding | 1 |
| 3332 | resolve | advisory_hint | write through a pointer not declared `mut` | 1 |
| 3340 | resolve | advisory_hint | ambiguous call: several overloads match equally well | 1 |
| 3341 | resolve | advisory_hint | several impls provide a method with this name | 1 |
| 3350 | resolve | error | duplicate field name in this type | 1 |
| 3351 | resolve | error | duplicate variant name in this enum | 1 |
| 3352 | resolve | error | two variants share the same discriminant | 1 |
| 3353 | resolve | error | enum payload field must be a single word: enum payloads are i64-valued (a scalar, a pointer, or the enum itself) -- box an array, tuple or struct behind *T | 3 |
| 3354 | resolve | error | variant pattern has more binders than the variant has payloads (the repr holds one payload cell) | 1 |
| 3360 | resolve | error | effect handler arm assigns an outer local: handler frames do not persist outer state (the write is dropped between performs) -- accumulate through the resume value or the computation's dataflow | 2 |
| 3412 | resolve | error | dialect opcode has no lowering rule for these operands, so it has no executable meaning | 1 |
| 3413 | resolve | error | irdl rule head must be `Dialect.opcode` | 3 |
| 3414 | resolve | error | irdl operand must be a name, `_`, or an integer/bool/char literal | 2 |
| 3415 | resolve | error | irdl rule has no `↦ action` template | 2 |
| 3416 | resolve | error | irdl rule operand count differs from this opcode's earlier rules | 2 |
| 3417 | resolve | error | dialect lowering would duplicate, drop or reorder an operand with effects; bind it to a name first | 1 |
| 3418 | resolve | error | dialect lowering did not reach a fixpoint within its fuel/depth limit | 1 |
| 3419 | resolve | warn | irdl template calls `emit_asm`, which has no native implementation here: uses of this opcode will be rejected | 2 |
| 3420 | resolve | error | irdl template names something that is neither an operand nor a top-level declaration of this module | 1 |
| 3421 | resolve | error | a name in the lowering template is shadowed by a local binder at this use | 1 |
| 3423 | resolve | error | no irdl rule fired for this use: the rule(s) matching these operands have guards that decided false or could not be decided (a guard decides only on literal operands) | 1 |
| 3424 | resolve | error | a guard needs operands to decide over: write `D.op [x, y], guard ↦ action` | 3 |
| 3426 | resolve | error | a `..rest` operand must be the last operand of an irdl rule | 1 |
| 3427 | resolve | error | a `..rest` operand binds only as a call argument: write `f(a, rest)`, not `rest` alone or in a nested value | 1 |
| 4001 | resolve | warn | unused binding (prefix with '_' if intentional) | 1 |
| 4002 | resolve | warn | unreachable code (a previous statement always diverges) | 1 |
| 4010 | resolve | warn | match may not cover every variant of this enum | 1 |
| 4011 | resolve | add | match is non-exhaustive | 1 |
| 4012 | resolve | warn | match is non-exhaustive | 1 |
| 4020 | resolve | add | function is never called from any entry point | 1 |
| 4021 | resolve | warn | unreachable statement | 1 |
| 4022 | resolve | warn | function body is empty but a value is expected | 1 |
| 4023 | resolve | warn | function may not return a value on every path | 1 |
| 4030 | resolve | warn | rewriting stopped early: this rule set has no termination proof and exhausted its fuel/node budget; the subject is left unrewritten | 1 |
| 4031 | resolve | warn | rewrite rules overlap; the result may depend on rule order | 1 |
| 4034 | resolve | error | _(message built at run time)_ | 2 |
| 4040 | resolve | warn | some clauses can never match (an earlier clause always succeeds) | 1 |
| 4050 | resolve | warn | `ub!` has no explanation string | 1 |
| 4060 | resolve | warn | self-assignment: both sides are the same binding | 2 |
| 4061 | resolve | warn | condition is the literal true: the else arm is dead | 1 |
| 4062 | resolve | advisory | no-effect assume: the condition is discarded and no analysis consumes the hint | 1 |
| 4063 | resolve | advisory | operator in a loop lowers to a software helper: its cost repeats every iteration | 1 |
| 4064 | resolve | advisory | duplicate load: the same address is read twice here; bind it to a local once | 1 |
| 4070 | resolve | warn | handler arm does not name a known effect operation | 1 |
| 4071 | resolve | warn | duplicate handler arm for the same operation | 1 |
| 4072 | resolve | warn | handler does not cover every operation of this effect | 1 |
| 4080 | resolve | warn | a theory transformation altered the declaration set | 1 |
| 4090 | resolve | add | match is not exhaustive; this value is unhandled | 1 |
| 4091 | resolve | warn | this clause can never match: an earlier clause covers it | 1 |
| 4100 | resolve | warn | this arm's pattern type cannot match the scrutinee | 1 |
| 4110 | resolve | warn | box environment contains a non-identifier | 1 |
| 4111 | resolve | warn | quotation has a negative stage level | 1 |
| 4112 | resolve | warn | effect appears after the row tail variable | 1 |
| 4120 | resolve | warn | this condition contradicts what is already known here | 1 |
| 4121 | module | add | match arm is unreachable (preceded by an exhaustive set of patterns) | 1 |
| 4122 | module | add | match is not exhaustive | 1 |
| 4130 | resolve | warn | divisor may be zero on some path | 2 |
| 4131 | resolve | warn | value may not fit in the target type | 1 |
| 4132 | resolve | add | condition is always true | 1 |
| 4140 | resolve | warn | shift by a negative amount (%ld) is poison | 1 |
| 4141 | resolve | warn | %d statement%s after this `%s` can never run | 1 |
| 4142 | resolve | note | _(message built at run time)_ | 1 |
| 4150 | resolve | warn | recursion of `%s` terminates: every cycle strictly decreases a parameter (size-change; e.g. `%s`) | 1 |
| 4151 | resolve | note | recursion of `%s` is not proved terminating: `%s` increases here but nothing bounds it above | 1 |
| 4152 | resolve | note | _(message built at run time)_ | 1 |
| 4200 | resolve | warn | _(message built at run time)_ | 1 |
| 4201 | resolve | note | _(message built at run time)_ | 1 |
| 4203 | resolve | note | _(message built at run time)_ | 1 |
| 4210 | resolve | note | === dtree: %s %s @%d:%d ===   [%d rows%s, tree %d → dag %d nodes, worst %d tests, %d/%d samples agree%s%s]\n | 1 |
| 4220 | resolve | warn | _(message built at run time)_ | 1 |
| 4221 | resolve | warn | _(message built at run time)_ | 1 |
| 4222 | resolve | advisory_note | _(message built at run time)_ | 1 |
| 4223 | resolve | advisory_note | `%s` has no proven external writes; its result may depend on memory read through arguments%s | 1 |
| 4230 | resolve | note | _(message built at run time)_ | 1 |
| 4231 | resolve | note | _(message built at run time)_ | 1 |
| 4240 | resolve | add | enum `%s` embeds itself by value through a variant payload%s%s%s: its representation needs an indirection (box the payload or use `*%s`) | 1 |
| 4241 | resolve | note | _(message built at run time)_ | 1 |
| 4242 | resolve | note | _(message built at run time)_ | 1 |
| 4243 | resolve | warn | _(message built at run time)_ | 1 |
| 4250 | resolve | warn | _(message built at run time)_ | 1 |
| 4251 | resolve | note |   mu-types         : %d type decls, %d recursive → μ-types: %d contractive, %d non-contractive, %d uninhabited; %d pairs compared: %d structurally equal, %d one-way subtypes\n | 1 |
| 4260 | resolve | warn | then | 1 |
| 4261 | resolve | warn | channel parameter `%s` follows the protocol %s%s | 1 |
| 4262 | resolve | note | _(message built at run time)_ | 1 |
| 4270 | resolve | note | _(message built at run time)_ | 1 |
| 4271 | resolve | note | _(message built at run time)_ | 1 |
| 4272 | resolve | note | _(message built at run time)_ | 1 |
| 4273 | resolve | note | _(message built at run time)_ | 1 |
