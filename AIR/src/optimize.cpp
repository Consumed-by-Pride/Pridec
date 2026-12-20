#include "optimize.hpp"
#include "facts.hpp"
#include <algorithm>
#include <charconv>
#include <map>
#include <optional>
#include <limits>

namespace air4 {
namespace {
bool literal(const Value& v) { return !v.text.starts_with('%'); }
bool pure(const string& op) {
    return op == "add" || op == "sub" || op == "mul" || op == "eq" || op == "ult";
}
uint64_t bits(const string& text) {
    uint64_t value = 0;
    auto end = text.data() + text.size();
    auto [ptr, ec] = std::from_chars(text.data(), end, value);
    if (ec != std::errc{} || ptr != end)
        throw std::logic_error("optimizer saw a malformed literal");
    return value;
}
uint64_t mask(unsigned width) {
    if (width == 64)
        return ~uint64_t{0};
    if (width == 0 || width > 64)
        throw std::logic_error("optimizer saw an unannotated width");
    return (uint64_t{1} << width) - 1;
}
Value constant(const Binding& at, uint64_t value) {
    Value v;
    v.at = at.at;
    v.text = std::to_string(value);
    return v;
}
struct Meter {
    OptimizeBudget limit;
    OptimizeReport& report;
    bool exhausted() const { return report.exhausted; }
    bool charge(size_t units = 1) {
        if (units > limit.work || report.work > limit.work - units) {
            report.exhausted = true;
            report.meter = "work";
            limit.work = 0;
            return false;
        }
        report.work += units;
        return true;
    }
};
struct Estimate {
    size_t space = 0;
    size_t work = 0;
    static void add(size_t& total, size_t amount) {
        if (amount > std::numeric_limits<size_t>::max() - total)
            total = std::numeric_limits<size_t>::max();
        else
            total += amount;
    }
    void item(std::string_view text = {}) {
        add(space, 1);
        add(work, 1);
        add(space, text.size());
        add(work, text.size());
    }
};
Estimate size_of(const Module& module) {
    Estimate estimate;
    estimate.item(module.name);
    for (const auto& function : module.functions) {
        estimate.item(function.name);
        estimate.item(function.exit);
        for (const auto& parameter : function.params)
            estimate.item(parameter.name);
        for (const auto& block : function.blocks) {
            estimate.item(block.label);
            for (const auto& parameter : block.params)
                estimate.item(parameter.name);
            for (const auto& binding : block.bindings) {
                estimate.item(binding.name);
                estimate.item(binding.op);
                for (const auto& argument : binding.args)
                    estimate.item(argument.text);
            }
            estimate.item(block.end.value.text);
            estimate.item(block.end.dest);
            for (const auto& parameter : block.end.params)
                estimate.item(parameter.name);
            for (const auto& edge : block.end.edges) {
                estimate.item(edge.label);
                for (const auto& argument : edge.args)
                    estimate.item(argument.text);
            }
        }
    }
    return estimate;
}
// A primitive is total and pure, so an unused result may disappear. Calls
// may trap or diverge even when their result is unused and must stay.
bool conversion_op(const string& op) {
    return op == "trunc" || op == "zext" || op == "sext" || op == "fpext" ||
           op == "fptrunc" || op == "sitofp" || op == "uitofp" || op == "fptosi" ||
           op == "fptoui" || op == "bitcast";
}
// A conversion's input width is not recoverable from a bare LAIR literal
// (the binding annotation is the RESULT type), so a folded constant must
// not replace a conversion operand — the caller keeps the binding.
bool conversion_operand_use(const Block& b, size_t after, const string& name) {
    for (size_t i = after; i < b.bindings.size(); ++i) {
        const auto& inst = b.bindings[i];
        if (!conversion_op(inst.op))
            continue;
        for (const auto& arg : inst.args)
            if (arg.text == name)
                return true;
    }
    return false;
}
bool replace_uses(Block& b, size_t after, const string& name, const Value& with, Meter& meter) {
    auto substitute = [&](Value& v) -> bool {
        if (!meter.charge())
            return false;
        if (v.text != name)
            return true;
        v = with;
        return true;
    };
    for (size_t i = after; i < b.bindings.size(); ++i) {
        for (auto& arg : b.bindings[i].args)
            if (!substitute(arg))
                return false;
    }
    auto& e = b.end;
    if (!substitute(e.value))
        return false;
    for (auto& edge : e.edges)
        for (auto& arg : edge.args)
            if (!substitute(arg))
                return false;
    return true;
}
bool used_outside(const Function& f, size_t current, const string& name, Meter& meter) {
    for (size_t i = 0; i < f.blocks.size(); ++i) {
        if (i == current)
            continue;
        const auto& b = f.blocks[i];
        for (const auto& inst : b.bindings) {
            for (const auto& arg : inst.args) {
                if (!meter.charge())
                    return true;
                if (arg.text == name)
                    return true;
            }
        }
        if (!meter.charge())
            return true;
        if (b.end.value.text == name)
            return true;
        for (const auto& edge : b.end.edges) {
            for (const auto& arg : edge.args) {
                if (!meter.charge())
                    return true;
                if (arg.text == name)
                    return true;
            }
        }
    }
    return false;
}
struct Candidate {
    Value value;
    bool fold = false;
};
// Fold or remove an operation whose replacement is a value. Returning no
// candidate defers to dead-result removal, which only applies to primitives.
std::optional<Candidate> simplify(const Binding& inst, Meter& meter) {
    if (!pure(inst.op))
        return {};
    auto& left = inst.args.at(0);
    auto& right = inst.args.at(1);
    unsigned width = inst.width;
    // bits()/mask() are integer-only; leave IEEE arithmetic untouched.
    if (is_float_width(width))
        return {};
    if (literal(left) && literal(right)) {
        if (!meter.charge(2))
            return {};
        uint64_t a = bits(left.text), b = bits(right.text);
        uint64_t w = mask(width), result = 0;
        if (inst.op == "add")
            result = (a + b) & w;
        else if (inst.op == "sub")
            result = (a - b) & w;
        else if (inst.op == "mul")
            result = (a * b) & w;
        else if (inst.op == "eq")
            result = a == b;
        else
            result = a < b;
        Candidate c{constant(inst, result), true};
        return c;
    }
    auto zero = [&](const Value& v) { return literal(v) && bits(v.text) == 0; };
    auto one = [&](const Value& v) { return literal(v) && bits(v.text) == 1; };
    if (inst.op == "add") {
        if (zero(right))
            return Candidate{left, false};
        if (zero(left))
            return Candidate{right, false};
    } else if (inst.op == "sub") {
        if (zero(right))
            return Candidate{left, false};
        if (!literal(left) && !literal(right) && left.text == right.text)
            return Candidate{constant(inst, 0), false};
    } else if (inst.op == "mul") {
        if (zero(left) || zero(right))
            return Candidate{constant(inst, 0), false};
        if (one(right))
            return Candidate{left, false};
        if (one(left))
            return Candidate{right, false};
    } else if (!literal(left) && !literal(right) && left.text == right.text) {
        // Two reads of one immutable local have the same bit pattern.
        return Candidate{constant(inst, inst.op == "eq" ? 1 : 0), false};
    }
    return {};
}
// Visit a binding in source order. Earlier replacements already rewrote its
// operands, so no transitive environment is needed. A second sweep removes
// pure results made dead by a later removal.
// Fold pure comparisons whose result has a proven single bit value, and a
// branch on such a value. The facts over-approximate the original graph and
// remain sound after earlier folds and dead-result removals, which only
// substitute equal values or drop unused pure results.
// Exact common-subexpression keys for pure instructions: opcode, result width
// and operand spellings after earlier substitutions. The spelling is compared
// only after this run's substitutions have been applied to it, so a key never
// names a value that a later rewrite replaces. Commutative reordering is not
// attempted; identical spelling is the conservative, cheap test.
struct Expression {
    string op;
    string left, right;
    unsigned width;
    auto operator<=>(const Expression&) const = default;
};
Expression expression_key(const Binding& inst) {
    string left = inst.args[0].text, right = inst.args[1].text;
    if ((inst.op == "add" || inst.op == "mul" || inst.op == "eq") && right < left)
        std::swap(left, right);
    return {inst.op, std::move(left), std::move(right), inst.width};
}
bool pure_expression(const Binding& inst) {
    return !inst.op.starts_with('@') && pure(inst.op) && inst.args.size() == 2;
}
// Combine adjacent constant terms in wrapping add, multiply and subtract
// chains. Each replacement is exact modulo the instruction width. The earlier
// result is not removed here because it may have other users; ordinary
// dead-result cleanup handles that case.
bool reassociate_constants(const Block& block, Binding& inst, size_t current,
                          Meter& meter) {
    if (is_float_width(inst.width))
        return false; // bits()/mask() are integer-only
    if ((inst.op != "add" && inst.op != "mul" && inst.op != "sub") ||
        inst.args.size() != 2)
        return false;
    size_t outer_begin = inst.op == "sub" ? 1 : 0;
    size_t outer_limit = 2;
    for (size_t outer_literal = outer_begin; outer_literal < outer_limit; ++outer_literal) {
        const auto& constant_term = inst.args[outer_literal];
        const auto& nested = inst.args[1 - outer_literal];
        if (!literal(constant_term) || literal(nested))
            continue;
        size_t definition = current;
        while (definition) {
            --definition;
            if (!meter.charge())
                return false;
            if (block.bindings[definition].name == nested.text)
                break;
        }
        if (block.bindings[definition].name != nested.text)
            continue;
        const auto& prior = block.bindings[definition];
        if (prior.op != inst.op || prior.width != inst.width || prior.args.size() != 2)
            continue;
        size_t inner_begin = inst.op == "sub" ? 1 : 0;
        for (size_t inner_literal = inner_begin; inner_literal < 2; ++inner_literal) {
            const auto& inner_constant = prior.args[inner_literal];
            const auto& base = prior.args[1 - inner_literal];
            if (!literal(inner_constant) || literal(base))
                continue;
            if (!meter.charge(2))
                return false;
            auto a = bits(inner_constant.text), b = bits(constant_term.text);
            auto combined = (inst.op == "mul" ? a * b : a + b) & mask(inst.width);
            Value replacement = constant(inst, combined);
            inst.args[1 - outer_literal] = base;
            inst.args[outer_literal] = std::move(replacement);
            return true;
        }
    }
    return false;
}

bool clean_block(Function& f, size_t index, const Facts& facts, Meter& meter,
                 OptimizeReport& report) {
    auto& b = f.blocks[index];
    bool again = true;
    while (again) {
        again = false;
        std::map<Expression, string> available;
        for (size_t i = 0; i < b.bindings.size();) {
            if (!meter.charge())
                return false;
            auto inst = b.bindings[i];
            if (!pure(inst.op)) {
                ++i;
                continue;
            }
            if (reassociate_constants(b, inst, i, meter)) {
                b.bindings[i].args = inst.args;
                ++report.reassociated;
                again = true;
            }
            if (meter.exhausted())
                return false;
            auto candidate = simplify(inst, meter);
            if (meter.exhausted())
                return false;
            // LAIR values may be visible in dominated blocks. Only replace
            // or delete a binding when every occurrence is in this block.
            bool elsewhere = used_outside(f, index, inst.name, meter);
            if (meter.exhausted())
                return false;
            if (elsewhere) {
                if (pure_expression(inst)) {
                    if (!meter.charge(2))
                        return false;
                    available.try_emplace(expression_key(inst), inst.name);
                }
                ++i;
                continue;
            }
            if (pure_expression(inst)) {
                if (!meter.charge(3))
                    return false;
                Expression key = expression_key(inst);
                auto found = available.find(key);
                if (found != available.end() && found->second != inst.name &&
                    !conversion_operand_use(b, i + 1, inst.name)) {
                    Value reuse = inst.args[0];
                    reuse.at = inst.at;
                    reuse.text = found->second;
                    reuse.width = 0;
                    if (!replace_uses(b, i + 1, inst.name, reuse, meter))
                        return false;
                    report.reused++;
                    report.removed++;
                    b.bindings.erase(b.bindings.begin() + static_cast<ptrdiff_t>(i));
                    again = true;
                    break;
                }
                available.try_emplace(key, inst.name);
            }
            if (!candidate && (inst.op == "eq" || inst.op == "ult")) {
                auto range = facts.result_of(index, inst.name);
                if (range && range->singleton() && range->lo <= 1)
                    candidate = Candidate{constant(inst, range->lo), true};
            }
            if (candidate && conversion_operand_use(b, i + 1, inst.name)) {
                // Keep the binding: its name carries the width the
                // conversion operand needs; a substituted value would not.
                candidate = std::nullopt;
            }
            if (candidate) {
                if (!replace_uses(b, i + 1, inst.name, candidate->value, meter))
                    return false;
                report.propagated++;
                if (candidate->fold)
                    report.folded++;
                report.removed++;
                b.bindings.erase(b.bindings.begin() + static_cast<ptrdiff_t>(i));
                again = true;
                // Rebuild the expression map: it may name the erased binding.
                break;
            }
            bool unused = true;
            for (size_t j = i + 1; j < b.bindings.size() && unused; ++j)
                for (const auto& arg : b.bindings[j].args) {
                    if (!meter.charge()) {
                        unused = false;
                        break;
                    }
                    if (arg.text == inst.name)
                        unused = false;
                }
            if (meter.exhausted())
                return false;
            if (unused && b.end.value.text == inst.name)
                unused = false;
            for (const auto& edge : b.end.edges)
                for (const auto& arg : edge.args)
                    if (arg.text == inst.name)
                        unused = false;
            if (unused) {
                report.removed++;
                b.bindings.erase(b.bindings.begin() + static_cast<ptrdiff_t>(i));
                again = true;
                break;
            }
            ++i;
        }
    }
    // A branch on a known bit has one possible successor. The untaken edge
    // carries only scalar operands, so dropping it cannot drop an effect.
    auto& end = b.end;
    if (end.kind == Kind::Branch && !literal(end.value)) {
        auto range = facts.result_of(index, end.value.text);
        if (!range)
            range = facts.at_block(index, end.value.text);
        if (!meter.charge())
            return false;
        if (range && range->singleton() && range->lo <= 1) {
            end.value.text = std::to_string(range->lo);
            end.value.width = 0;
        }
    }
    if (end.kind == Kind::Branch && literal(end.value) &&
        (end.value.text == "0" || end.value.text == "1")) {
        size_t taken = end.value.text == "1" ? 0 : 1;
        if (end.edges.size() != 2)
            throw std::logic_error("optimizer saw a malformed branch");
        end.edges = {end.edges[taken]};
        end.kind = Kind::Jump;
        end.value = {};
        report.branches++;
    }
    return true;
}
bool optimize_function(Function& f, Meter& meter, OptimizeReport& report) {
    if (meter.exhausted())
        return false;
    size_t remaining = meter.limit.work - report.work;
    Facts facts(f, remaining);
    if (!meter.charge(facts.work()))
        return false;
    if (facts.exhausted()) {
        report.exhausted = true;
        report.meter = "work";
        meter.limit.work = 0;
        return false;
    }
    for (size_t i = 0; i < f.blocks.size(); ++i)
        if (!clean_block(f, i, facts, meter, report))
            return false;
    // A folded branch drops the untaken edge. When that arm loses its last
    // predecessor the block is dead code, but verify's unreachable-block
    // rule still rejects its references to the former dominator's values —
    // delete the orphan instead of failing verification.
    {
        Flow flow(f);
        vector<bool> reachable(f.blocks.size());
        for (auto i : flow.order)
            reachable[i] = true;
        if (std::ranges::find(reachable, false) != reachable.end()) {
            vector<Block> kept;
            kept.reserve(f.blocks.size());
            for (size_t i = 0; i < f.blocks.size(); ++i)
                if (reachable[i])
                    kept.push_back(std::move(f.blocks[i]));
            f.blocks = std::move(kept);
        }
    }
    return true;
}
} // namespace
OptimizeReport optimize(Module& low, OptimizeBudget allowance) {
    if (!low.low)
        throw std::invalid_argument("optimization requires LAIR; lower AIR first");
    OptimizeReport report;
    auto estimate = size_of(low);
    if (estimate.space > allowance.space / 2) {
        report.exhausted = true;
        report.meter = "space";
        return report;
    }
    if (estimate.work > allowance.work) {
        report.exhausted = true;
        report.meter = "work";
        report.work = estimate.work;
        return report;
    }
    // Account for the live input representation and the candidate copy in
    // abstract record/string units before allocating the latter.
    report.work = estimate.work;
    Module candidate = low;
    verify(candidate);
    Meter meter{allowance, report};
    for (auto& f : candidate.functions) {
        if (f.is_extern) continue; // signature only — nothing to optimize
        if (!optimize_function(f, meter, report))
            break;
    }
    if (report.exhausted) {
        // Discard every partial change. The caller keeps the verified input
        // and can opt into a larger allowance without a state reset.
        OptimizeReport stopped;
        stopped.exhausted = true;
        stopped.meter = report.meter;
        stopped.work = report.work;
        return stopped;
    }
    verify(candidate);
    report.changed = report.folded || report.propagated || report.removed || report.branches ||
                      report.reused || report.reassociated;
    if (report.changed)
        low = std::move(candidate);
    return report;
}
} // namespace air4
