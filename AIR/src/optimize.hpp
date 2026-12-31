#pragma once
#include "ir.hpp"

namespace air4 {
// Opt-in optimizers for structured AIR and lowered LAIR. Fast mode never
// calls either pass. Work and abstract-space limits are deterministic per-pass
// budgets; space units are not a promise about exact process memory or bytes.
// The flags disable individual passes so a test can prove that pass
// is what reduced the graph; production runs leave them false.
struct OptimizeBudget {
    // Sized against the corpus: examples/tokei/main.air is a ~1.1 MB
    // module (estimate ~604k units) whose optimization needs ~12M work
    // charges. The old 2M/1M defaults exhausted mid-run (or refused the
    // module at the space/2 gate), so optimize-air silently produced the
    // input unchanged and left its mergeable ifs untouched. These limits
    // still bound pathological blowup; they no longer reject the largest
    // real input. The AIR pass alone needs more (see optimize_air's
    // default): the lowered-LAIR passes re-scan on a different curve and
    // 1G there runs the pride programs for minutes.
    size_t work = 64'000'000;
    size_t space = 8'000'000;
    bool no_thread = false; // skip jump threading and block merging (LAIR)
    bool no_mem = false;    // skip same-block load forwarding (LAIR)
    bool no_cut = false;    // skip continuation-tree cut elimination (AIR)
    bool no_sched = false;  // skip pure-node late scheduling within blocks (AIR)
    bool no_trap = false;   // skip proof-driven trap pruning (both stages)
    bool no_tree = false;   // skip structured tree rewrites (arm merge, test factor)
    bool no_egraph = false; // skip the per-block e-graph stage (LAIR)
    bool no_hoist = false;  // skip loop-invariant motion (LAIR)
    bool no_scale = false;  // skip scaled-address folding (LAIR, C4)
    // Multiply by a literal power of two as a shift (AIR, opt-in): it is a
    // size trade, since the LAIR address-scaling and multiply reassociation
    // rules match `mul` and do not match `shl` (corpus gate: 52 files rose).
    bool shift_powers = false;
    // C13's conversion is the one pass here that TRADES size for control flow:
    // each converted branch adds a `select` binding, and the corpus gate
    // (tests/opt) forbids an optimized file that outgrows either its own
    // lowering or its recorded baseline. Measured with it on: 98 of 662 sources
    // end 1-3 bindings above their baseline while branches and joins fall, so
    // it stays opt-in until the owner decides that trade in the gate (or a
    // branch-count floor lands). Off by default, so the default pipeline is
    // unchanged; `AIR/tests/optimize.cpp` turns it on and proves it.
    bool convert_select = false; // branch-to-select conversion (LAIR and AIR, opt-in)
    bool no_inline = false;      // skip inlining of one-binding callees (LAIR, C14)
    bool no_factor = false;      // skip distributive factoring (LAIR, C15)
    // C17's split is the one pass here that spends SIZE on purpose: an
    // unroll-by-two body copy, a mid-loop test and a combine, to halve a
    // reduction's recurrence (one fold per two elements instead of one per
    // element). The size is not free and cannot be made free -- the second copy
    // is what the pass is -- so it runs under a budget instead: a function that
    // the rest of the pass already shrank below its own lowering may spend those
    // rows on a split, and a function that would end up bigger keeps its rolled
    // loop. That is the whole rule; with it on, no source outgrows its lowering
    // and the corpus gate's size column stays at zero growth.
    bool split_reductions = true; // split reduction loops over two accumulators (LAIR, C17)
    // The latency-bound profile of the same pass (exp18's trade, measured on the
    // corpus): let the split spend rows a function has not saved yet, i.e. take
    // the size cost on purpose. Measured that way `@sum` over 0..10 executes 113
    // blocks instead of 143 and `@guarded` over 0..8 79 instead of 144, at +49
    // bindings over 10 of 666 sources. Off by default; the budget above is what
    // makes the pass shippable, this is what makes it reachable.
    bool split_growth = false; // let the split outgrow its function (LAIR, C17)
};
struct OptimizeReport {
    bool changed = false;
    bool exhausted = false;
    string meter; // "work" or "space" after exhaustion; empty otherwise
    size_t work = 0;
    size_t folded = 0;
    size_t propagated = 0;
    size_t removed = 0;
    size_t reused = 0;
    size_t branches = 0;
    size_t reassociated = 0;
    size_t forwarded = 0; // loads replaced by a stored or earlier-loaded value
    size_t threaded = 0;  // blocks removed by jump threading or merging
    size_t beta = 0;      // single-entry joins inlined into their one jump site
    size_t joinparams = 0;  // join parameters folded away
    size_t deadjoins = 0;   // joins deleted with no entry from outside K
    size_t scheduled = 0;   // pure bindings moved to their latest legal position
    size_t traps = 0;       // trap blocks deleted because their guard was proven
    size_t merged = 0;      // ifs deleted because their two arms are equal
    size_t factored = 0;    // shared arm test moved above its if
    size_t egraph = 0;      // class members rewritten to their representative
    size_t hoisted = 0;     // loop-invariant bindings moved into a preheader
    size_t scaled = 0;      // addrs that absorbed a scaling multiply (C4)
    size_t selected = 0;    // branches replaced by a select on their join (C13)
    size_t inlined = 0;     // calls replaced by their callee's body (C14)
    size_t distributed = 0; // mul(a,k)+mul(b,k) turned into mul(a+b,k) (C15)
    size_t strength = 0;    // AIR: mul by a literal power of two rewritten as shl
    size_t ifselects = 0;   // AIR: ifs whose pure arms were hoisted into a select
    size_t split = 0;       // reduction loops split over two accumulators (C17)
};
// Optimizes a verified or unverified LAIR module. On success the input is
// replaced by a freshly verified candidate. On budget exhaustion the input
// and its previous verification state are untouched. Invalid input or output
// throws; an optimizer bug is never reported as a budget event.
OptimizeReport optimize(Module& low, OptimizeBudget allowance = {});
// Optimize verified AIR while its structured regions are still explicit.
// The pass folds and propagates pure bindings and reuses dominating pure
// expressions; direct calls and control structure are preserved, and a
// `calli` whose code pointer provably comes from a local non-escaping
// vtable becomes that function's direct call. Continuation-tree cut
// elimination then inlines a single-entry join into its one jump site,
// folds join parameters the sites agree on, and deletes joins nothing
// enters from outside their continuation. Each block then sinks its pure
// bindings to their latest legal position inside the block. On exhaustion
// the original module remains untouched.
// The AIR pass defaults higher than the shared struct: the structured
// module holds the corpus's worst shapes — legacy/tests/air3/prog_asm/
// mini_os unrolls three [u8; 4096] global initializers into ~8k-binding
// accessors whose tree-rewrite rounds alone pass 256M charges — and 1G
// finishes it in ~8s, draining the misplaced bindings the gate counts.
OptimizeReport optimize_air(Module& air,
                            OptimizeBudget allowance = {1'000'000'000, 8'000'000});
// How many pure bindings in a verified AIR module could still sink inside
// their block: zero on the output of optimize_air, positive before it.
size_t misplaced_pure(const Module& air);
size_t mergeable(const Module& air);
} // namespace air4
