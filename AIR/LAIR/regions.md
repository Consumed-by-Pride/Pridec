# LAIR · extended SSI over regional dependencies

**Working design 0.2.** The [file language](README.md) remains typed SSA with block arguments. The optimizing form combines sparse branch refinements and RVSDG-inspired value/state regions over the same instruction identities. Neither is a new textual dialect. No producer has to compute these analyses just to submit valid LAIR.

## What “extended SSI” means here

Static single information (SSI) distinguishes information at a split as well as at a merge. LAIR uses a **demand-driven subset** of that idea. This is a local definition, not a claim to satisfy every formal property of full SSI construction.

- **φ, merge:** a block parameter gets its value from an incoming edge. The existing argument lists already encode these merges. There is no separate phi list.
- **σ, split:** an edge can refine what is known about an existing value without changing its bits. Give a refinement a virtual identity `(definition, terminator, successor slot)`. The true and false slots are different even if both target the same block. Do not create a runtime copy or a physical edge block for every fact.
- **Extensions:** track unsigned intervals, predicate origin and analysis revision initially. Allow later analyses to request facts about particular state versions; do not make a value range imply a memory guarantee. Record why a fact is available, not just its result.

Index uses once per analyzed function. Start at a use that needs a fact, such as a redundant comparison. Follow relevant definitions, edge arguments and predicates. Materialize a σ only for a live, requested value that the predicate can actually refine. Cache by revision, definition, context and fact kind. Never build the Cartesian product of values and edges. An unavailable fact means unknown. The optimizer must not require a complete SSI expansion.

## Example: checked square

In [guard.lair](examples/guard.lair), `%fits = ult %x, 16 : i8;` chooses between a call and a trap.

```text
                          %x : [0,255]
                              │
                         ult %x, 16
                         /         \
             true slot 0           false slot 1
               [0,15]                [16,255]
                  │                     │
           ^pass → ^accept(%y)        ^fail
                  │                     │
           call @square(%y)            trap
```

The left edge establishes `%y ∈ [0,15]` on entry to `^accept` because that block has only this incoming argument. A second unsigned `< 16` test there is redundant. But `@square` itself cannot assume this range for arbitrary callers. The program still needs its original trap at 16. No amount of branch knowledge turns a trapping program into a total one.

## Merge and loop rules

Within a branch intersect the prior range with the predicate or its complement. At a join take the conservative union of incoming possibilities (the interval hull in the first domain). Ignore an edge only when it is independently known unreachable. An unknown incoming range contributes the full type range. An empty intersection denotes an infeasible edge, not permission to invent an arbitrary value. A fact may travel beyond its edge only where that edge dominates the use or all feasible incoming paths imply the fact.

For [sum.lair](examples/sum.lair), `%acc` starts at zero, but the backedge contributes `%total`. Never fold `%acc` to zero using the first visit. Iterate changed facts on a worklist, not paths. Widen unstable loop facts to the full representable range; wrapping arithmetic must use modular transfer or conservatively forget precision. Consume loop facts only after checking the inductive invariant against entry and every backedge. On incomplete analysis discard dependent tentative conclusions. A dead branch cannot justify the evidence used to delete itself.

## Regional dependency view

Maintain a region index referring to blocks and SSA definitions, not a second editable copy of them. Discover only requested regions. For simple diamonds, record a γ-like choice with alternative subregions and exit values. For a single-entry natural loop, record a θ-like region with initial inputs, feedback ports and exits. Keep explicit exceptional exits such as `trap`. Do not force multi-entry cycles or unrecognized control into structured regions: use the original CFG with conservative ordering. No node splitting to make a region fit.

| Port or dependency | Meaning | In the first core |
|---|---|---|
| Value | Exact SSA definition required by a user | Parameters, operands, block arguments and live-out definitions |
| Control | Which path executes this operation | Branches, termination, loop entry and exit |
| State | Ordering between operations that may interact | Conservatively pin calls and traps; no memory syntax yet |
| Feedback | Mapping from an iteration's outputs to the next inputs | Edge arguments bound simultaneously, never sequential assignments |

SSI says **what is true along an edge**. The regional graph says **which nodes depend on that edge or state**. A replacement relying on a σ inherits its control dependency even when its data operands are available earlier. Before moving it outside the region, re-establish the fact at the destination or reject the move. For future memory operations, unknown aliasing joins the conservative state chain; no read may float past a potentially conflicting write based on an integer range alone.

A pass submits a change to the SSA graph, not to two views. On a committed change bump the function revision and discard the old facts, dominance, region summaries and placement bounds for that function. Recompute lazily under the [shared work budget](../specs/optimization.md#bounding-optional-work). Stop optional passes if they cannot afford the rebuild. Finer invalidation requires evidence that dependencies are complete.

## Regression probes for the first implementation

1. In `guard.lair` change the threshold to 17. A cached `[0,15]` must not survive. Input 16 now returns 0 rather than trapping.
2. In a copy replace the entry branch with `br %fits, ^accept(%x), ^accept(%x);` and remove the old pass/fail blocks. Both slots reach the same parameter. The safe merged range is `[0,255]`, not either arm's range. Input 16 must now reach `@square`.
3. Analyze `sum(3)` under minimal fuel. Either derive a valid invariant or keep the original loop. The result must remain 6. A budget failure is not evidence that the backedge is dead.
4. Construct a multi-entry cycle. Failure to form a θ region must not reject a valid graph or cause node duplication. Compare behavior with region construction off.
5. Build a branch where neither successor uses the tested value and no client requests its range. Expect no persistent σ entries. On a long diamond chain, count work and live entries rather than assuming a complexity bound from structured source syntax.
