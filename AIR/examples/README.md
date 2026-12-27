# Conformance workbook · expected behavior, not test results

These are handwritten pairs. Each file stands alone. Run `make test` from `AIR/` for the CLI probes and test-only evaluation of each pair and its serialized lowering.

| Pair | Export | Inputs → expected outcome | Why it matters |
|---|---|---|---|
| [AIR](tick.air) · [LAIR](../../LAIR/examples/tick.lair) | `@tick` | 0 → 1, 254 → 255, 255 → 255 | Saturation is a choice by the author, not implicit overflow behavior. |
| [AIR](sum.air) · [LAIR](../../LAIR/examples/sum.lair) | `@sum` | 0 → 0, 1 → 1, 3 → 6, 92682 → 55607 | Initial transfer, backedge, simultaneous argument passing, 32-bit wrap. |
| [AIR](guard.air) · [LAIR](../../LAIR/examples/guard.lair) | `@checked_square` | 0 → 0, 15 → 225, 16 → trap, 255 → trap | Forward call, unary continuation, strict unsigned comparison and observable refusal at execution. |

Oracles: `min(x+1,255)`; `(n*(n+1)/2) mod 2^32` with exact mathematical division **before** reducing; and `x*x` for unsigned x below 16, trap otherwise. Exhaust both `i8` domains. For large loop inputs use the formula, not billions of interpreter steps.

## One-change negative cases

Start from the named file, make exactly the specified edit and check for the indicated failure class. A parser-only test must not claim to catch a semantic error.

| File | Edit | Required rejection |
|---|---|---|
| `tick.air` | Change the header to `air 4.0 low;` | Syntax: two languages, no profile switch. |
| `tick.air` | Change `255:i8` to `256:i8` | Literal range. |
| `tick.air` | Replace `if %full` with `if %x` | Non-`i1` condition. |
| `sum.air` | Change initial `jump ^loop(%n, 0:i32);` to `jump ^loop(%i, 0:i32);` | Scope: `%i` belongs to the join body. |
| `guard.air` | Change `call @square(%y)` to `call @square()` | Call arity. |
| `guard.lair` | Remove `trap;` | Block without a terminator. |
| `sum.lair` | Replace `ret %acc;` with `ret %total;` | Dominance: the first iteration can exit before `%total` exists. |
| `sum.lair` | Change `jump ^loop(%next, %total);` to `jump ^loop(%next);` | Edge arity. |
| `tick.lair` | Change `255 : i8` to `255 : i16` | Operand width mismatch with `%x`. |

**Positive control:** in AIR replace the Unicode cut brackets by ASCII `<` and `>`. The same structure must be recovered. Rename a block and every reference to it consistently in LAIR; the outcome must not change.

**Well-formed but wrong control:** change `ult %x, 16 : i8` to `ult %x, 17 : i8` in `guard.lair`. The verifier should accept it, but a comparison at 16 must distinguish 0 from a trap. If both tests pass as equivalent, the equivalence test is inadequate.
