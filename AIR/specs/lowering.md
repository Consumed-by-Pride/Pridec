# AIR → LAIR · reference translation for the first slice

**Core draft 0.1.** The input is a verified, closed [AIR module](air.md); the output is a [LAIR module](../../LAIR/README.md) with the same module name, function names, visibility, signatures and behavior. This translation is deliberately unoptimized. It gives a second implementation something precise to compare against without demanding identical text.

The [optional optimizer](optimization.md) may transform verified AIR before this procedure or verified LAIR afterward. Its scratch graphs are not translation inputs. Zero optimization fuel must leave this path available.

## Procedure

1. Index all function signatures. Preserve the bit widths, including `i1`. For each function create `^entry:`. Map its value parameters to LAIR function parameters. Map its `as` destination to the special action **return**, not a block. Use fresh block names, even when the AIR author already uses `^entry`. Never identify a binding by a generated string prefix.
2. Translate a command into the current block using a lexical map from AIR variables to SSA values and from destinations to blocks or return. A literal becomes its decimal bits in the verified expected type. A binding emits exactly one instruction before translation continues. Never move evaluation into a different branch.
3. Translate terminal commands by the table below. A recursive descent into a body gets its own lexical map; a new binding in one branch cannot leak into the other. Allocate the join block **before** translating either body so backedges resolve.
4. Remove structurally unreachable blocks before LAIR verification. In particular, an unused join may capture outer SSA values even though no path reaches its body. Reachability follows both edges of a conditional, even for a literal condition. This step is not constant folding. Check the resulting module with an independent LAIR verifier.

| AIR | LAIR action |
|---|---|
| `let %r = add(a, b);` (likewise `sub`, `mul`, `eq`, `ult`) | Emit `%r = add a, b : T;` using the **input** type T. Bind the result with its actual type, `i1` for comparisons. |
| `let %r = call @f(args);` | Emit `%r = call @f(args) : R;` using the callee's declared result type R. Preserve call order even if `%r` is unused. |
| `let %r = trunc(%x) : i8;` (likewise `zext`, `sext`) | Emit `%r = trunc %x : i8;`. The AIR annotation is the result type; the operand keeps its own width. |
| `let %c = flt(%a, %b);`, `fdiv`, and the float conversions | Lower exactly like their integer counterparts: same binding shape, same annotation rules — the widths are just `f32`/`f64`. |
| `let %v = load(%p) : i64;` (likewise `store`, `addr`) | Emit `%v = load %p : i64;`. The binding moves unchanged; `store` and `addr` carry their result width the same way a binary operation does. |
| `⟨v \| ^k⟩` | If `^k` is the return consumer, `ret v;`. Otherwise `jump ^K(v);` to the mapped unary join. |
| `jump ^k(a, b);` | Terminate with `jump ^K(a, b);`, preserving simultaneous argument binding. |
| `if c { A } else { B }` | Create two zero-parameter blocks, emit `br c, ^a(), ^b();` and translate A and B into them. Neither needs a hidden fallthrough. |
| `join ^k(params) { K } in { C }` | Create block `^K(params):`. Translate C **in the current block** and K in the new block with its parameters. Both bodies can jump to K. Declaring a join does not execute it. |
| `trap;` | Emit `trap;`. No successor or dummy return. |

Every binding not listed above — `vload`, `vstore`, `stack`, `fnptr`, `calli`, `gptr`, `asm`, the float conversions and comparisons — is copied unchanged (lowering moves the binding list wholesale); only its LAIR annotation is re-spelled per the [LAIR rules](../../LAIR/README.md#types-and-the-annotation). Extern functions keep their signatures and gain no body; globals copy with bare initializers. Generated block names are `^entry`, then `^b1`, `^b2`, … in allocation order — the hand-named blocks in `LAIR/examples/` are author-chosen equivalents, not lowerer output.

Well-scoped captures dominate their reachable uses: all incoming edges to a join arise within the scope where its captured values already exist. This property would not hold for arbitrary escaping continuations. Do not apply this rule to a future resumable effect without a separate lowering argument.

## Worked trace: sum(3)

See [AIR](../examples/sum.air) and [LAIR](../../LAIR/examples/sum.lair). The AIR join is a reusable destination for two values; LAIR makes it a block with two parameters. There is no mutable counter or hidden stack of recursive calls.

| Entry to `^loop` | `%i` | `%acc` | Next transfer |
|---|---:|---:|---|
| initial | 3 | 0 | step → loop(2, 3) |
| second | 2 | 3 | step → loop(1, 5) |
| third | 1 | 5 | step → loop(0, 6) |
| fourth | 0 | 6 | return 6 |

Swapping the two backedge operands still satisfies the types. It violates the trace. A verifier alone cannot establish correct lowering.

## Equivalence obligation

For any legal inputs, match the observable outcome: normal return of the same bits, trap, or divergence. These are distinct. A timeout is inconclusive, not proof of divergence. In this fragment, each binding performs the same primitive or call, each control transfer selects the same continuation, and join declaration is administrative. This is the intended simulation argument, not a machine-checked proof. Future effects must extend observations to ordered effects and externally visible memory changes before relying on these tests.

A producer with intentionally different source semantics may emit different AIR. A translator claiming to lower **that AIR** may not silently change its semantics. No profile requires byte-for-byte reproduction of another producer's output.
