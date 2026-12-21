# Optimization architecture · draft 0.2

**Decision:** two file formats, not a pipeline of graph formats. Each layer owns one program. The optimizer asks for extra views of a particular region when it has a question to answer. Discarding every view must leave a valid program. The e-graph and regional scheduling designs below remain proposals, not implemented features or timing claims. The current opt-in pipeline has two bounded passes: a structured-AIR pass runs before lowering, followed by LAIR cleanup and branch-fact simplification.

| | AIR: which computation? | LAIR: which facts hold here, and what can move? |
|---|---|---|
| Authoritative meaning | Producers, consumers, cuts and declared operations | Typed instructions, blocks and edges |
| Working structure | Semantic regions with value and state dependencies | Extended SSI over the SSA graph, with regional value and state dependencies |
| Optional search | Typed local e-graphs for competing implementations | Sparse propagation, redundancy elimination and local placement; no second saturation engine |
| Cheap route | [Reference lowering](lowering.md), no equality search | Verify the graph as written, no refinement or scheduling required |

A **region** is a computation viewed through a small interface of inputs, outputs and observable state. An **e-graph** stores alternative ways to compute an answer. **SSI** distinguishes what is known about a value on different paths. The region answers *where* a transformation applies; equality or branch reasoning answers *why* it is legal.

## Implemented conservative passes

`optimize_air` requires an AIR module and preserves its structured `if` and `join` bodies — except for an `if` whose condition has folded to a literal: the taken arm's bindings and end take the block's place and the discarded arm's subtree leaves with it, so a guard the facts retired cannot keep its trap. Within each block it substitutes proven aliases/constants, folds the five total primitive operations, applies modular identities and combines adjacent constant terms in `add`, `sub` and `mul`. It reuses identical pure expressions (canonicalizing operands only for commutative `add`, `mul` and `eq`) in the same visible scope, then removes unused pure bindings. Branch and join child scopes receive independent copies of the dominating environment; join parameters are kept unknown in the continuation. A `calli` whose code pointer provably comes from a local non-escaping `fnptr` becomes that function's direct call. Calls are never folded, moved, merged or deleted because they may trap or diverge.

Cut elimination then rewrites the continuation tree. A join whose continuation body holds no transfer to itself has exactly one entry — its single site — and the body takes that site's block; a join no site outside its continuation ever enters is deleted with its body; a join that stays loses every parameter its body never reads, and a parameter whose sites all pass the same value — a literal, or a name visible above the join — is substituted and dropped. Scoping alone does the guarding: verify places every transfer to a join inside that join's construct, so anything visible above the join is visible at the continuation and at every site, a loop header keeps its back edge, and a multi-entry join keeps its body. A cut that loses its only parameter becomes a plain jump. `air4 optimize-air` runs this pass alone and writes AIR; `air4 ops` reports the join, jump, cut, calli and trap counts that `opt-gate` compares before and after.

The following LAIR pass remains separately metered. It performs the same scalar algebra and common-expression cleanup where dominance permits, then uses verified branch facts to fold proven comparisons and branches, and to delete a trap block whose guard those facts retire. A conversion keeps its source range when the move is representable — widening without reinterpretation, a truncation that fits, a sign extension of a range wholly on one side of the sign bit — and a branch on a boolean negation refines through the flip; a trap arm that only those two gaps defended then loses its last entry and leaves with the round that orphaned it. Two structural passes join it. Jump threading bypasses an empty block whose only act is a jump and splices a block into the single predecessor that reaches it by an unconditional jump, composing the incoming edge arguments for the removed parameters; an operand some other block mentions by name stops the transform, because LAIR names are visible to dominated blocks. Same-block memory forwarding replaces a load with an earlier load from, or a store to, the same address when that address resolves to one stack slot and constant offset; a store to another or unresolved address, a call, or any operation of unknown effect clears the state, and a load whose result is used outside its block keeps its binding. `air4 optimize` runs the AIR pass before lowering, then the LAIR pass; ordinary `check`, `fmt` and `lower` do not run either. Exhaustion discards the candidate for the pass that ran out of budget.

## AIR: select before searching

1. Start with a verified body. Index definitions and uses. Treat a function as the outer region. Represent an `if` by a γ-like choice with separate arms; only the selected arm executes. A recursive join is a candidate for a θ-like loop only if its entry, feedback and exits can be represented faithfully. Do not assume every continuation is a loop. Otherwise keep explicit control transfers.
2. Represent inputs by binding identity and type, never printed name. State dependencies order operations whose effects cannot commute. For the current core, unknown calls, possible divergence and traps are control barriers. For later dialects, start with a single ordered state chain for unknown effects; separate independent state chains only with evidence. State ports are internal dependencies, not source ownership rules.
3. Try inexpensive folding and exact common-subexpression reuse where dominance allows. Skip equality search unless the remaining region matches a registered rule family with a concrete opportunity. Index rules by root operation and type; do not try every dialect rule at every node.
4. Build a scratch e-graph only for a selected, acyclic slice of pure, total operations. Parameters, existing call results, region inputs and loop-carried values are **opaque leaves**. Preserve distinct definition identities. Never add the call itself as a freely duplicable term. Keep the slice within one scope and one control context. Do not merge classes across guards, widths, arithmetic modes or assumption sets.
5. Apply only type-preserving equalities valid under the active semantics. A directional lowering is not automatically an equality. A missing side condition means skip the rule. Match and rebuild under the [shared budget](#bounding-optional-work). Saturation is not a prerequisite for extraction.
6. Extract an acyclic candidate with a bounded local cost estimate. Count shared operations once across **all** live outputs, include uses outside the slice and charge any newly duplicated work. Prefer the original on a tie or an incomplete estimate. No global optimality claim. Validate binding, types, dominance, dependency order and rule side conditions before replacing the slice. A verifier alone cannot establish equivalence.

**Core example:** for `i8`, `add(mul(x, 2), x)` and `mul(x, 3)` agree modulo 256. If the multiplication by two is also exported, replacing the addition with a second multiplication is not automatically cheaper. If `x` is the result of a call, both alternatives reuse that one result. Two separate calls must never become one merely because their spellings match.

High-level dialect fusion, specialization, handler simplification and equivalent loop bodies belong on the AIR side when their semantics exist. Whole-region equality saturation, effectful equalities and cross-binder matching are outside this first design. User-selected metaprograms may request expensive work explicitly. Mandatory elaboration must not be discarded as if it were an optional rewrite.

## LAIR: specialize facts, not paths

Use [extended SSI and regional dependencies](../LAIR/regions.md) on the concrete graph. Do not serialize the AIR e-graph or depend on its identity maps. If the producer supplies no region hints, a standalone LAIR reader must still work. A downstream analysis reconstructs only what it needs from validated control flow.

Borrow the useful idea from Sea of Nodes: a pure node can have more than one legal position. In the first scheduling experiment, move only within a selected block, after all operands and before the first use, without crossing a barrier. Keep control transfers fixed. This requires no third persistent graph and no whole-function rescheduling. More aggressive placement needs a separate justification and measurements.

## Bounding optional work

**Fast mode is the initial default.** Parse, verify, perform required elaboration and lower directly. Allocate no e-graph, no SSI side tables and no regional scheduler. In optimized mode each view is lazy. Avoid running high-level algebraic search again after lowering. Enable a pass by default only after measuring its incremental benefit.

The intended architecture is one finite optimization allowance per compilation, subdivided per function and region. A thousand small regions must not get a thousand fresh global allowances. **Current implementation does not yet provide that shared parent meter:** `air4 optimize` invokes the AIR and LAIR APIs with separate per-pass defaults. Their space units are deterministic structural estimates, not exact bytes or an RSS cap. Treat module-wide subdivision and strict aggregate scratch-memory caps as future work, not current guarantees. Process functions and regions in stable source order initially. For parallel workers reserve deterministic slices before dispatch, cap aggregate live scratch memory and never let thread completion order select winners.

| Meter | Charge before doing work | Exhaustion behavior |
|---|---|---|
| Work | Region discovery, visited nodes/edges, attempted matches **including failures**, substitutions, unions, rebuild visits, extraction relaxations, SSI propagation and candidate checks | Abandon unfinished candidate; no restart with a fresh budget. |
| Space | Scratch allocations, worklists, fact entries, memo tables and proposed replacement nodes | Refuse allocation for the optimization; free its scratch arena. |
| Growth | Net added live operations and edges across committed rewrites, in addition to scratch limits | Decline expansion even if a local rule predicts a win. |

An iteration cap alone is insufficient: one pattern match can enumerate a large product. Charge inner loops and use bounded primitives. An opaque user callback cannot be bounded by counting invocations; require metered execution or leave it out of automatic search. Use deterministic counters for reproducibility, not a timer as the profitability heuristic. External cancellation stops the build explicitly.

Keep the last verified program until a candidate commits. On budget exhaustion retain that program, discard partial facts, and record the pass, region and exhausted meter. Never treat an incomplete proof as true. An invalid transformation is an optimizer defect to report, not a budget event. A failed **required** lowering remains a diagnostic. Verification is mandatory and outside optional fuel. These controls bound extra exploration, not parsing cost, mandatory computation or total wall time.

## Experiments before enabling by default

Compare identical inputs and toolchain settings: direct path, AIR search only, LAIR SSI only, LAIR regions only, combined. Measure cold and warm runs separately. Record median and p95 elapsed time, peak resident memory, per-pass work, peak graph size, fallback reason, output size and changed operations. Compare against the unoptimized semantic oracle, not text identity. No runtime speed claim from a smaller graph.

- Ordinary small files with no matching rule: zero e-graph nodes. Fast mode: zero optional views even for a hot candidate.
- Repeated expressions with many failed matches and cyclic equations: exhaust work predictably, never extract a cycle. Run again with zero and tiny budgets.
- Thousands of small functions: assert total charged work stays within the module allowance. Grow a chain of diamonds: no complete-path enumeration or automatic block cloning.
- Changing loop bounds, parallel edges and irreducible control: run the [LAIR counterexamples](../LAIR/regions.md). No branch-local fact may escape its valid context.
- Reject a default-on proposal without a measured front-end cost distribution and an owner-approved regression budget. Numerical thresholds are intentionally unset until there is a real baseline.
