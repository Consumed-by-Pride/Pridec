#pragma once
#include "ir.hpp"

namespace air4 {
// Opt-in optimizers for structured AIR and lowered LAIR. Fast mode never
// calls either pass. Work and abstract-space limits are deterministic per-pass
// budgets; space units are not a promise about exact process memory or bytes.
struct OptimizeBudget {
    size_t work = 2'000'000;
    size_t space = 1'000'000;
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
};
// Optimizes a verified or unverified LAIR module. On success the input is
// replaced by a freshly verified candidate. On budget exhaustion the input
// and its previous verification state are untouched. Invalid input or output
// throws; an optimizer bug is never reported as a budget event.
OptimizeReport optimize(Module& low, OptimizeBudget allowance = {});
// Optimize verified AIR while its structured regions are still explicit.
// The pass folds and propagates pure bindings and reuses dominating pure
// expressions; calls and control structure are preserved. On exhaustion the
// original module remains untouched.
OptimizeReport optimize_air(Module& air, OptimizeBudget allowance = {});
} // namespace air4
