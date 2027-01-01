# Diagnostic index

Generated from the front end's call sites by `tools/error_index.py`;
`make test-codes` fails when this file is stale. Messages are the
templates the code was first emitted with — the text at a given site
may carry names and values; a template is shown in backticks.

A code whose message is composed at run time (into a buffer, by
`snprintf` or a string builder) names that buffer instead of quoting
some other statement's string. `help` is the suggestion the call site
attaches, which is what `--help`-style output prints under the message.

**167 distinct codes**: 120 pass the message literally,
47 compose it at run time, 39 attach a help note. A code is
stable; the message is not a contract. Run the compiler on a
file (`./pfrontc FILE.pie`) to see a code with its line, column,
snippet and help note.

| code | phase | severity | message | help | sites |
|---:|---|---|---|---|---:|
| 1001 | parse | error | expression nests too deeply | — | 1 |
| 1002 | resolve | error | expression nests too deeply to resolve | — | 1 |
| 2001 | module | error | circular module dependency | — | 2 |
| 2002 | module | error | cannot find module for this import | checked <root>/a/b/c.pie, /mod.pie, /c.pie and a.b.c.pie | 1 |
| 2003 | module | error | module file exists but could not be read | — | 1 |
| 2004 | module | error | cannot open input file | — | 1 |
| 2010 | lex | error | _(built at run time: `d.msg`)_ | — | 2 |
| 3001 | resolve | error | unresolved import: this module could not be loaded | check the module name and that the file exists on the search path | 1 |
| 3002 | resolve | error | this name is not exported by the imported module | — | 1 |
| 3003 | resolve | error | unknown type name | declare it, or import the module that defines it | 1 |
| 3004 | resolve | error | this module does not export that name | — | 2 |
| 3005 | resolve | note | a similarly named declaration exists | check spelling, or import the module that defines it; check spelling, or declare the function or method | 4 |
| 3006 | resolve | error | unknown struct type in literal | — | 1 |
| 3007 | resolve | error | break/continue used outside a loop | — | 1 |
| 3008 | resolve | advisory | immutable binding: assignment to a binding not declared `mut` | Pride allows this; `let mut` documents the intent | 1 |
| 3010 | resolve | warning | _(built at run time: `same_pattern ? "duplicate binding in one pattern" : "this binding shadows an earlier one in the same scope"`)_ | — | 1 |
| 3011 | resolve | error | anytype is only valid as a function parameter type | write the record shape { x : i64, ... } here, or move anytype into a fn signature | 1 |
| 3020 | resolve | error | recursive type has infinite size | insert a pointer (`*T`) to break the cycle | 1 |
| 3030 | resolve | error | array length must not be negative | — | 1 |
| 3031 | resolve | error | array length overflows a 64-bit integer | — | 1 |
| 3032 | resolve | error | division by zero in array length | — | 2 |
| 3033 | resolve | error | enum discriminant is not a constant expression | — | 1 |
| 3034 | resolve | error | division by zero in constant expression | — | 2 |
| 3035 | resolve | error | shift amount out of range (must be 0..63) | — | 1 |
| 3040 | resolve | error | binding is used in its own initialiser | the name is not in scope until the `let` completes | 2 |
| 3050 | resolve | error | this declaration is private to its module | mark it `pub` to export it | 2 |
| 3051 | resolve | error | public declaration exposes a private type | make the type `pub`, or the declaration private | 1 |
| 3060 | resolve | error | _(built at run time: `m`)_ | — | 1 |
| 3061 | resolve | error | _(built at run time: `m`)_ | — | 1 |
| 3100 | resolve | error | _(built at run time: `&inf.composed_buf[0]`)_ | only structs have fields; this value is a scalar | 10 |
| 3101 | resolve | warning | inferred type refers to itself | an indirection (`*T`) would make the shape finite | 1 |
| 3102 | resolve | warning | _(built at run time: `inf.arity_text(at, a, b)`)_ | — | 4 |
| 3103 | resolve | warning | tuple index is past the end of the tuple | — | 1 |
| 3104 | resolve | error | the struct declares no field of this name; check the spelling against its declaration | the struct declares no field of this name; check the spelling against its declaration | 3 |
| 3105 | resolve | warning | _(built at run time: `&mb[0]`)_ | — | 1 |
| 3106 | resolve | error | integer literal does not fit its type | — | 1 |
| 3107 | resolve | error | cast target type could not be inferred | — | 2 |
| 3108 | resolve | error | `.{ ... }` needs an expected struct type | — | 4 |
| 3109 | resolve | error | a cast cannot convert to or from an aggregate type; destructure or construct the scalar explicitly | — | 1 |
| 3110 | resolve | advisory | did you mean `==`? `=` assigns, it does not compare | — | 1 |
| 3111 | resolve | error | value is outside the type it is declared to have: the set algebra proves they share no value | an intersection needs a value of every member; a negation excludes its operand | 1 |
| 3112 | resolve | warning | argument does not satisfy the generic constraint Num: a number is required | — | 1 |
| 3200 | resolve | error | quotation nesting exceeds the maximum stage level | — | 1 |
| 3201 | resolve | error | splice appears outside a quotation | a splice `~e` may only occur inside `<...>` or a box | 1 |
| 3202 | resolve | error | cross-stage variable escape | capture it in a box environment, or splice it with `~` | 1 |
| 3203 | resolve | error | variable is not captured by the box environment | add it to the box's environment list Γ | 1 |
| 3210 | resolve | error | unknown opcode in this dialect | — | 1 |
| 3211 | resolve | error | wrong number of operands for this dialect opcode | — | 1 |
| 3220 | resolve | error | scoped operation resumed more than once | this operation's continuation is linear: resume it at most once | 1 |
| 3225 | resolve | warning | graph edge names a node this graph does not declare | — | 1 |
| 3230 | resolve | error | `ub!` outside an `unsafe` block | wrap it in `unsafe`: declaring UB is a proof obligation | 1 |
| 3240 | resolve | error | _(built at run time: `msg`)_ | — | 1 |
| 3250 | resolve | error | stage level exceeds the maximum nesting depth | — | 1 |
| 3260 | resolve | error | generic instantiation does not terminate | a type parameter grows on each recursive call | 1 |
| 3270 | resolve | advisory | cannot verify this type parameter's bound | — | 2 |
| 3271 | resolve | advisory | one type parameter is used at two different types | the first binding is kept | 1 |
| 3272 | resolve | advisory | this type parameter appears only in the result | it cannot be inferred from the arguments | 1 |
| 3273 | resolve | advisory | generic instantiation nests very deeply | a type parameter may be growing on each call | 1 |
| 3280 | resolve | error | `comptime` expression is not computable at compile time | it depends on a runtime value, a call, or memory | 1 |
| 3290 | resolve | error | function performs effects not listed in its signature | add the missing effects, or handle them internally | 1 |
| 3291 | resolve | note | effects reach the entry point unhandled | an intersection of disjoint sets reduces to the empty set | 2 |
| 3292 | resolve | advisory | binding is annotated with an uninhabited type | no value can satisfy this type annotation | 1 |
| 3293 | resolve | error | function value performs an effect its expected type does not list | the expected function type's `! [...]` row must list every effect the value performs (or be open with `..r`) | 1 |
| 3300 | resolve | error | box environment is not available here | the current scope lacks a variable the box captured | 2 |
| 3301 | resolve | error | modal type mismatch | — | 1 |
| 3302 | resolve | error | cannot run an open code fragment | the box still depends on captured variables; splice it instead | 1 |
| 3310 | resolve | error | value is assigned more than once (SSA form required) | — | 1 |
| 3311 | resolve | error | use is not dominated by its definition | on some path this value is read before it is set | 1 |
| 3312 | resolve | error | operands of this opcode must share one type | — | 1 |
| 3313 | resolve | error | effectful operand passed to a Pure opcode | — | 1 |
| 3320 | resolve | advisory | duplicate impl: this type already implements this interface | method resolution would be ambiguous | 1 |
| 3321 | resolve | advisory | impl is missing a method the interface requires | add the method, or remove the interface | 1 |
| 3330 | resolve | advisory | immutable binding: assignment to a binding not declared `mut` | Pride allows this; `let mut` documents the intent | 1 |
| 3331 | resolve | advisory | assignment to a `const` binding | — | 1 |
| 3332 | resolve | advisory | write through a pointer not declared `mut` | Pride permits this; the write is emitted as written | 1 |
| 3340 | resolve | advisory | ambiguous call: several overloads match equally well | add an explicit type annotation to disambiguate | 1 |
| 3341 | resolve | advisory | several impls provide a method with this name | the first match in declaration order is used | 1 |
| 3350 | resolve | error | duplicate field name in this type | — | 1 |
| 3351 | resolve | error | duplicate variant name in this enum | — | 1 |
| 3352 | resolve | error | two variants share the same discriminant | — | 1 |
| 3353 | resolve | error | enum payload field must be a single word: enum payloads are i64-valued (a scalar, a pointer, or the enum itself) -- box an array, tuple or struct behind *T | — | 1 |
| 3354 | resolve | error | _(built at run time: `binders > payloads ? "variant pattern has more binders than the variant has payloads (the repr holds one payload cell)" : "variant pattern has fewer binders than the variant has payloads"`)_ | — | 1 |
| 3360 | resolve | error | effect handler arm assigns an outer local: handler frames do not persist outer state (the write is dropped between performs) -- accumulate through the resume value or the computation's dataflow | — | 2 |
| 3412 | resolve | error | dialect opcode has no lowering rule for these operands, so it has no executable meaning | — | 1 |
| 3413 | resolve | error | irdl rule head must be `Dialect.opcode` | — | 3 |
| 3414 | resolve | error | irdl operand must be a name, `_`, or an integer/bool/char literal | — | 2 |
| 3415 | resolve | error | irdl rule has no `↦ action` template | — | 2 |
| 3416 | resolve | error | irdl rule operand count differs from this opcode's earlier rules | — | 2 |
| 3417 | resolve | error | dialect lowering would duplicate, drop or reorder an operand with effects; bind it to a name first | — | 1 |
| 3418 | resolve | error | dialect lowering did not reach a fixpoint within its fuel/depth limit | — | 1 |
| 3419 | resolve | warning | irdl template calls `emit_asm`, which has no native implementation here: uses of this opcode will be rejected | — | 2 |
| 3420 | resolve | error | irdl template names something that is neither an operand nor a top-level declaration of this module | — | 1 |
| 3421 | resolve | error | a name in the lowering template is shadowed by a local binder at this use | — | 1 |
| 3423 | resolve | error | no irdl rule fired for this use: the rule(s) matching these operands have guards that decided false or could not be decided (a guard decides only on literal operands) | — | 1 |
| 3424 | resolve | error | a guard needs operands to decide over: write `D.op [x, y], guard ↦ action` | — | 3 |
| 3426 | resolve | error | a `..rest` operand must be the last operand of an irdl rule | — | 1 |
| 3427 | resolve | error | a `..rest` operand binds only as a call argument: write `f(a, rest)`, not `rest` alone or in a nested value | — | 1 |
| 3705 | resolve | error | no field with this name is known on the required row | name it in the row type { x : i64, .. } at the fn signature | 2 |
| 3800 | resolve | error | type or obligation table is full: checks were dropped | split the program into smaller modules | 1 |
| 4001 | resolve | add_labeled | unused binding (prefix with '_' if intentional) | — | 1 |
| 4002 | resolve | warning | unreachable code (a previous statement always diverges) | — | 1 |
| 4011 | resolve | warning | match is non-exhaustive | — | 1 |
| 4013 | resolve | warning | match arm is unreachable | — | 1 |
| 4020 | resolve | warning | function is never called from any entry point | — | 1 |
| 4021 | resolve | warning | unreachable statement | — | 1 |
| 4022 | resolve | warning | function body is empty but a value is expected | — | 1 |
| 4023 | resolve | warning | function may not return a value on every path | — | 1 |
| 4030 | resolve | warning | _(built at run time: `(rs.analysed && !rs.terminating) ? "rewriting stopped early: this rule set has no termination proof and exhausted its fuel/node budget; the subject is left unrewritten" : "rewriting stopped early: fuel exhausted; the subject is left unrewritten"`)_ | — | 1 |
| 4031 | resolve | warning | rewrite rules overlap; the result may depend on rule order | — | 1 |
| 4034 | resolve | error | _(built at run time: `msg`)_ | — | 2 |
| 4040 | resolve | warning | some clauses can never match (an earlier clause always succeeds) | — | 1 |
| 4050 | resolve | warning | `ub!` has no explanation string | — | 1 |
| 4060 | resolve | warning | self-assignment: both sides are the same binding | — | 2 |
| 4061 | resolve | warning | _(built at run time: `c.p.ival != 0 ? "condition is the literal true: the else arm is dead" : "condition is the literal false: the then arm is dead"`)_ | — | 1 |
| 4062 | resolve | advisory | no-effect assume: the condition is discarded and no analysis consumes the hint | — | 1 |
| 4063 | resolve | advisory | operator in a loop lowers to a software helper: its cost repeats every iteration | — | 1 |
| 4064 | resolve | advisory | duplicate load: the same address is read twice here; bind it to a local once | — | 1 |
| 4070 | resolve | warning | handler arm does not name a known effect operation | — | 1 |
| 4071 | resolve | warning | duplicate handler arm for the same operation | — | 1 |
| 4072 | resolve | warning | handler does not cover every operation of this effect | — | 1 |
| 4080 | resolve | warning | a theory transformation altered the declaration set | — | 1 |
| 4090 | resolve | warning | match is not exhaustive; this value is unhandled | — | 1 |
| 4091 | resolve | warning | this clause can never match: an earlier clause covers it | — | 1 |
| 4100 | resolve | warning | this arm's pattern type cannot match the scrutinee | — | 1 |
| 4110 | resolve | warning | box environment contains a non-identifier | — | 1 |
| 4111 | resolve | warning | quotation has a negative stage level | — | 1 |
| 4112 | resolve | warning | effect appears after the row tail variable | — | 1 |
| 4120 | resolve | warning | this condition contradicts what is already known here | — | 1 |
| 4130 | resolve | warning | divisor may be zero on some path | — | 2 |
| 4131 | resolve | warning | value may not fit in the target type | — | 1 |
| 4132 | resolve | note | _(built at run time: `known_true ? "condition is always true" : "condition is always false"`)_ | — | 1 |
| 4140 | resolve | warning | _(built at run time: `msg`)_ | — | 1 |
| 4141 | resolve | warning | _(built at run time: `msg`)_ | — | 1 |
| 4142 | resolve | note | _(built at run time: `msg`)_ | — | 1 |
| 4150 | resolve | warning | _(built at run time: `msg`)_ | — | 1 |
| 4151 | resolve | note | _(built at run time: `msg`)_ | — | 1 |
| 4152 | resolve | note | _(built at run time: `msg`)_ | — | 1 |
| 4200 | resolve | warning | _(built at run time: `m`)_ | — | 2 |
| 4201 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4203 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4210 | resolve | note | _(built at run time: `msg`)_ | — | 1 |
| 4220 | resolve | warning | _(built at run time: `m`)_ | — | 1 |
| 4221 | resolve | warning | _(built at run time: `m`)_ | — | 1 |
| 4222 | resolve | advisory | _(built at run time: `m`)_ | — | 1 |
| 4223 | resolve | advisory | _(built at run time: `m`)_ | — | 1 |
| 4230 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4231 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4240 | resolve | error | _(built at run time: `m`)_ | — | 1 |
| 4241 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4242 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4243 | resolve | error | _(built at run time: `m`)_ | — | 1 |
| 4244 | resolve | note | _(built at run time: `mp`)_ | — | 1 |
| 4245 | resolve | note | _(built at run time: `mp`)_ | — | 1 |
| 4250 | resolve | warning | _(built at run time: `m`)_ | — | 1 |
| 4251 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4260 | resolve | warning | _(built at run time: `m`)_ | — | 1 |
| 4261 | resolve | warning | _(built at run time: `m`)_ | — | 1 |
| 4262 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4270 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4271 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4272 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4273 | resolve | note | _(built at run time: `m`)_ | — | 1 |
| 4274 | resolve | error | record certificate failed: the lattice did not verify its own laws | — | 1 |
| 4280 | resolve | advisory | the known attributes are extern, cc, align, packed, inline, noinline, test, cold (spec section 9); an unknown one is ignored, so this may be a typo | — | 1 |
| 4281 | resolve | warning | _(built at run time: `&mb[0]`)_ | — | 1 |
| 4282 | resolve | warning | _(built at run time: `&mb[0]`)_ | — | 2 |
| 4283 | resolve | warning | _(built at run time: `&mb[0]`)_ | — | 1 |
