# Extension design · proposal, not core grammar

A dialect is a named family of operations with a shared definition of what they mean. A programmer should be able to give an operation that meaning without editing the compiler. A declaration of its name and arity is insufficient.

## First experiment: a portable saturating increment

Imagine a library that defines `counter.tick` over eight-bit unsigned counters. The following table is a **design record**, not new file syntax.

| Contract field | Proposed value |
|---|---|
| Identity | `counter`, revision 1, operation `tick`; bind to an exact definition, not the latest installed package. |
| Inputs and output | One `i8` in, one `i8` out. Reject other widths at the use site. |
| Behavior | `min(unsigned(x) + 1, 255)` using mathematical addition. Pure, total. |
| Fallback | The branch in [tick.air](../examples/tick.air). Fully expressible in core AIR. |
| Allowed rewrite | `tick(255)` → `255`. |
| Invalid rewrite | `tick(x)` → wrapping `add(x, 1)` without establishing `x != 255`. |
| Portability check | A tool with no Pfront installation can expand the declared fallback and obtain the same results for all 256 inputs. |

The first interchange option is simple: run the extension in the producer and publish expanded core AIR. That is usable without shipping the extension. A later **extended artifact** could preserve the operation and its portable definition for other tools. It needs a separate manifest grammar, dependency resolution, conflict rules and validation before it can be accepted. An unknown operation is never silently an identity operation.

## Which work belongs where?

- **IRDL:** describe operands, results, regions, constraints, effects and a route to a lower dialect. A schema validates shape; it does not by itself implement meaning.
- **PGN / pattern generation:** select and synthesize transformations. State match priority, scope, side conditions, evaluation count and termination behavior. Do not assume a pattern declaration fires globally.
- **Multi-stage programming:** let the author inspect the active compilation, generate code and replace decisions. The result must be expressible in the selected interchange language. Downstream tools need not execute arbitrary source metaprograms to interpret expanded core AIR.
- **Policy:** keep imports and activation distinct. A library can use a discipline internally. The importer chooses which exported disciplines to activate locally. Report an unresolved conflict with both origins instead of picking by import order.

A future transformation API should expose what a pass reads, which definitions it changes and which facts it invalidates. A program-selected policy can decline a check; that does not manufacture evidence that the check succeeded. A consumer may discard an optional optimization hint, but not an operation's defined behavior.

## What to prove before adding grammar

Run two independent libraries defining incompatible `tick` operations. Import them in both orders; the qualified results must not change. Replace one lowering locally; the other module must remain unchanged. Change the operand to a trapping call and establish that expansion evaluates the argument exactly once. Introduce a cycle in lowering dependencies and report the cycle or resource exhaustion, never a false semantic judgment. Finally, repeat the test using only the exported artifacts in a fresh process.

The goal is not to make every language adopt the same discipline. It is to let different languages communicate without a private agreement between their compilers.
