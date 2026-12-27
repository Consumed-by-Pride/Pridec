# From a draft to a frozen pair of languages

**Current work: standalone C++23 reference core.** Existing AIR 3.1 stays frozen and operational outside this directory. No 4.0 gate has been declared complete. A version number in a specimen is a design target, not an implementation claim.

## 1. Agree on the small language before growing it

Review the [shared text rules](specs/text.md), [AIR](specs/air.md), [LAIR](../LAIR/README.md) and [translation](specs/lowering.md) together. For each proposed operation require one positive example, one malformed or ill-typed case, a meaning for edge cases, and a translation or explicit reason that it cannot yet lower. Keep design notes out of the accepted grammar until those answers exist.

First milestone: two independently readable grammars, paired programs, rejection cases and an explanation of evaluation order. Review the first ambiguous or unrepresentable case before multiplying opcodes.

## 2. Prove the boundary can stand alone

The reference CLI parses, prints and verifies each language without linking Pfront. Require canonical print stability and structural round-trip separately. Run the [workbook](examples/README.md), including the accepting-but-wrong control. Test paths with trapping calls, nested joins, an unused join and name collisions. Expand bounded reference evaluation beyond the workbook; report timeouts as inconclusive.

Next, lower serialized AIR in a separate process and compare behavior against independently authored LAIR. Test a non-Pride producer. No dependence on a source AST, a compiler cache or a backend library is acceptable. Reject unsupported constructs with a location and reason; never publish a partial artifact as success.

### Optimization checkpoint

Keep the direct route as the comparison baseline. The bounded AIR search and the LAIR optimizer (including [range facts](../LAIR/analysis.md)) are implemented as independently switchable passes; wider program-level search remains an experiment. Test hostile growth, insufficient fuel and invalidation before evaluating profitability. Do not enable new search by default based on a smaller example alone.

## 3. Expand by semantic dependencies, not by copying an opcode list

| Design area | Decision needed before calling it supported |
|---|---|
| Modules and linkage | Stable symbol identity, signature compatibility, explicit dependencies and conflicts independent of import order. |
| Products, sums and semantic types | Layout selection, tagged alternatives, specialization, erasure and what happens when no representation is known. |
| Functions as values and effects | Capture, environment lifetime, unwinding, handler selection and whether continuations may resume more than once. |
| Memory | Layout inputs, bounds and alignment, aliasing, lifetime, invalid accesses and separation of unchecked requests from proofs. |
| Extensions and staging | Portable meaning, scoped activation, expansion order, generated names, invalidation and failure budgets. See [extension experiment](specs/extensions.md). |
| Full LAIR | Explicit pointer, vector, float, atomic, calling-convention and behavior specifications. Test on more than one declared layout. |

These areas can be investigated in parallel; shared grammar and semantic changes should be reviewed together. No worker should change 3.1 to make a 4.0 experiment easier. This is not authorization for machine-code generation.

## 4. Migration and retirement

1. Inventory each supported construct and diagnostic contract in **both** 3.1 profiles. Map it to a 4.0 form, a translation or an explicit unresolved gap. Do not treat old refusals as successes.
2. Introduce opt-in production only after the independent tools work. Run old and new paths on the same corpus. Compare observable behavior and required information, not generated labels or textual identity. Preserve cases where 3.1 was wrong as regression tests, not specifications of the wrong behavior.
3. Exercise external files, custom producers, archives and downstream tooling. Publish a conversion story and a rollback point. Rehearse a clean build with the old implementation absent. Record remaining gaps and get an explicit release decision.
4. Only after sign-off, retire the production 3.1 paths, retain historical fixtures and migration records, and freeze AIR 4.0 and LAIR 4.0 with versioned compatibility tests. Subsequent revisions can evolve separately with a declared support matrix.

A successful migration means an independent tool can understand the artifact and reproduce its intended meaning. It does not mean that every file happened to parse.
