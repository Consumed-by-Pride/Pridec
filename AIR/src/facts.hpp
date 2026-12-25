#pragma once
#include "ir.hpp"
#include <memory>
#include <optional>

namespace air4 {
// An unsigned interval over a value's declared width, inclusive on both ends.
// Infeasible information is an absent optional, never an inverted interval.
struct Range {
    uint64_t lo = 0, hi = 0;
    auto operator<=>(const Range&) const = default;
    bool singleton() const { return lo == hi; }
    static Range full(unsigned width);
};
Range range_union(Range a, Range b);
std::optional<Range> range_intersect(Range a, Range b);

// Forward unsigned-interval facts for one verified LAIR function; see
// LAIR/analysis.md for the transfer, refinement and widening rules. Each reachable
// block entry records a sound range for every value available there. A
// comparison named as branch condition refines its tested operand along the
// matching edge. Block parameters take the interval hull of incoming edge
// arguments. A value changed around a repeated edge is widened to its full
// width, so no fact can depend on an unchecked back-edge. The analysis is
// work-metered; when the meter runs out every query answers unknown.
class Facts {
    const Function& function;
    size_t work_limit;
    size_t work_used = 0;
    bool stopped = false;
    struct State;
    std::unique_ptr<State> state;

  public:
    explicit Facts(const Function& verified, size_t work_budget = 500000,
                   bool trap_proof = true);
    Facts(const Facts&) = delete;
    Facts& operator=(const Facts&) = delete;
    ~Facts();
    // Range at entry to block. Empty when block is unreachable, the name does
    // not dominate the block, or the analysis stopped.
    std::optional<Range> at_block(size_t block, const string& name) const;
    // Range of a binding result immediately after it is produced in block.
    std::optional<Range> result_of(size_t block, const string& name) const;
    // Range on entry to block for its parameter at index. Block 0 parameters
    // are absent; use at_block for function parameters.
    std::optional<Range> parameter(size_t block, size_t index) const;
    bool reachable(size_t block) const;
    bool exhausted() const { return stopped; }
    size_t work() const { return work_used; }
    size_t limit() const { return work_limit; }
};
// JSON report of the facts for every function of a verified LAIR module.
// Intended for inspection and tests; never consumed by the verifier.
string facts_report(const Module& verified_lair);
} // namespace air4
