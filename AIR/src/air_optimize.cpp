#include "optimize.hpp"
#include <algorithm>
#include <charconv>
#include <map>
#include <optional>
#include <limits>

namespace air4 {
namespace {
bool literal(const Value& value) { return !value.text.starts_with('%'); }
bool conversion(const string& op) {
    return op == "trunc" || op == "zext" || op == "sext" || op == "fpext" ||
           op == "fptrunc" || op == "sitofp" || op == "uitofp" || op == "fptosi" ||
           op == "fptoui" || op == "bitcast";
}
bool primitive(const string& op) {
    return op == "add" || op == "sub" || op == "mul" || op == "eq" || op == "ult";
}
uint64_t bits(const Value& value) {
    uint64_t result = 0;
    auto end = value.text.data() + value.text.size();
    auto [next, error] = std::from_chars(value.text.data(), end, result);
    if (error != std::errc{} || next != end)
        throw std::logic_error("AIR optimizer saw a malformed literal");
    return result;
}
uint64_t mask(unsigned width) {
    if (width == 64)
        return ~uint64_t{0};
    if (width == 0 || width > 64)
        throw std::logic_error("AIR optimizer saw an unannotated width");
    return (uint64_t{1} << width) - 1;
}
Value constant(const Binding& binding, uint64_t number) {
    return {binding.at, std::to_string(number), binding.result()};
}
struct Meter {
    OptimizeBudget limit;
    OptimizeReport& report;
    size_t live_space = 0;
    bool charge(size_t amount = 1) {
        if (amount > limit.work || report.work > limit.work - amount) {
            report.exhausted = true;
            report.meter = "work";
            return false;
        }
        report.work += amount;
        return true;
    }
    bool reserve(size_t amount) {
        if (amount > limit.space || live_space > limit.space - amount) {
            report.exhausted = true;
            report.meter = "space";
            return false;
        }
        live_space += amount;
        return true;
    }
    void release(size_t amount) { live_space -= amount; }
};
struct Reservation {
    Meter& meter;
    size_t amount;
    bool held;
    Reservation(Meter& meter, size_t amount) : meter(meter), amount(amount), held(meter.reserve(amount)) {}
    ~Reservation() {
        if (held)
            meter.release(amount);
    }
    explicit operator bool() const { return held; }
};
struct DynamicReservation {
    Meter& meter;
    size_t amount = 0;
    explicit DynamicReservation(Meter& meter) : meter(meter) {}
    ~DynamicReservation() { meter.release(amount); }
    bool add(size_t extra = 1) {
        if (!meter.reserve(extra))
            return false;
        amount += extra;
        return true;
    }
};
struct Expression {
    string op;
    string left, right;
    unsigned width;
    auto operator<=>(const Expression&) const = default;
};
Expression key(const Binding& binding) {
    string left = binding.args[0].text;
    string right = binding.args[1].text;
    if ((binding.op == "add" || binding.op == "mul" || binding.op == "eq") && right < left)
        std::swap(left, right);
    return {binding.op, std::move(left), std::move(right), binding.width};
}
using Values = std::map<string, Value>;
using Expressions = std::map<Expression, string>;
struct Scope {
    Values values;
    Expressions expressions;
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
bool remember(Scope& scope, const string& name, Value value, DynamicReservation& growth) {
    if (auto found = scope.values.find(name); found != scope.values.end()) {
        found->second = std::move(value);
        return true;
    }
    Estimate cost;
    cost.item(name);
    cost.item(value.text);
    if (!growth.add(cost.space))
        return false;
    scope.values.emplace(name, std::move(value));
    return true;
}
size_t scope_size(const Scope& scope) {
    Estimate estimate;
    for (const auto& [name, value] : scope.values) {
        estimate.item(name);
        estimate.item(value.text);
    }
    for (const auto& [expression, name] : scope.expressions) {
        estimate.item(expression.op);
        estimate.item(expression.left);
        estimate.item(expression.right);
        estimate.item(name);
    }
    return estimate.space;
}

void resolve(Value& value, const Scope& scope, Meter& meter, bool conversion_input = false) {
    if (!meter.charge())
        return;
    if (literal(value))
        return;
    // A conversion's input width is not recoverable from a bare LAIR
    // literal (the binding annotation is the RESULT type), so conversion
    // operands keep their bindings — no substitution at all.
    if (conversion_input)
        return;
    if (auto found = scope.values.find(value.text); found != scope.values.end())
        value = found->second;
}
std::optional<std::pair<Value, bool>> simplify(const Binding& binding, Meter& meter) {
    if (!primitive(binding.op) || binding.args.size() != 2)
        return {};
    // bits()/mask() are integer-only; an IEEE operand is not a bit pattern
    // to fold here, so float arithmetic stays untouched.
    if (is_float_width(binding.width))
        return {};
    const auto& left = binding.args[0];
    const auto& right = binding.args[1];
    if (literal(left) && literal(right)) {
        if (!meter.charge(2))
            return {};
        auto a = bits(left), b = bits(right);
        uint64_t result = 0;
        if (binding.op == "add")
            result = (a + b) & mask(binding.width);
        else if (binding.op == "sub")
            result = (a - b) & mask(binding.width);
        else if (binding.op == "mul")
            result = (a * b) & mask(binding.width);
        else if (binding.op == "eq")
            result = a == b;
        else
            result = a < b;
        return std::pair{constant(binding, result), true};
    }
    auto zero = [](const Value& value) { return literal(value) && bits(value) == 0; };
    auto one = [](const Value& value) { return literal(value) && bits(value) == 1; };
    if (binding.op == "add") {
        if (zero(right))
            return std::pair{left, false};
        if (zero(left))
            return std::pair{right, false};
    } else if (binding.op == "sub") {
        if (zero(right))
            return std::pair{left, false};
        if (!literal(left) && !literal(right) && left.text == right.text)
            return std::pair{constant(binding, 0), false};
    } else if (binding.op == "mul") {
        if (zero(left) || zero(right))
            return std::pair{constant(binding, 0), false};
        if (one(right))
            return std::pair{left, false};
        if (one(left))
            return std::pair{right, false};
    } else if (!literal(left) && !literal(right) && left.text == right.text)
        return std::pair{constant(binding, binding.op == "eq" ? 1 : 0), false};
    return {};
}

bool reassociate(const vector<Binding>& previous, Binding& current, Meter& meter) {
    if ((current.op != "add" && current.op != "mul" && current.op != "sub") ||
        current.args.size() != 2)
        return false;
    if (is_float_width(current.width))
        return false; // bits()/mask() are integer-only
    size_t outer_first = current.op == "sub" ? 1 : 0;
    for (size_t outer_literal = outer_first; outer_literal < 2; ++outer_literal) {
        const auto& outer = current.args[outer_literal];
        const auto& nested = current.args[1 - outer_literal];
        if (!literal(outer) || literal(nested))
            continue;
        auto definition = previous.size();
        while (definition) {
            --definition;
            if (!meter.charge())
                return false;
            if (previous[definition].name == nested.text)
                break;
        }
        if (definition == previous.size())
            continue;
        const auto& earlier = previous[definition];
        if (earlier.op != current.op || earlier.width != current.width ||
            earlier.args.size() != 2)
            continue;
        size_t inner_first = current.op == "sub" ? 1 : 0;
        for (size_t inner_literal = inner_first; inner_literal < 2; ++inner_literal) {
            const auto& inner = earlier.args[inner_literal];
            const auto& base = earlier.args[1 - inner_literal];
            if (!literal(inner) || literal(base))
                continue;
            if (!meter.charge(2))
                return false;
            auto a = bits(inner), b = bits(outer);
            auto combined = (current.op == "mul" ? a * b : a + b) & mask(current.width);
            current.args[1 - outer_literal] = base;
            current.args[outer_literal] = constant(current, combined);
            return true;
        }
    }
    return false;
}

// A binding whose reachable uses feed a conversion input must keep its
// def: the use cannot take a substituted value, so erasing the def would
// leave an undefined name. Structured AIR reaches every use through the
// join/if children of this block's end.
bool conv_use_reachable(const Function& f, size_t block_index, const string& name,
                        int depth, Meter& meter) {
    if (depth > 64)
        return true; // conservative: keep the def
    const auto& b = f.blocks.at(block_index);
    for (const auto& inst : b.bindings) {
        if (!meter.charge())
            return true;
        if (conversion(inst.op))
            for (const auto& arg : inst.args)
                if (arg.text == name)
                    return true;
    }
    const auto& e = b.end;
    if (e.kind == Kind::Join || e.kind == Kind::If)
        return conv_use_reachable(f, e.first, name, depth + 1, meter) ||
               conv_use_reachable(f, e.second, name, depth + 1, meter);
    return false;
}

bool transform(Function& function, size_t block_index, Scope scope, Meter& meter,
               OptimizeReport& report) {
    if (!meter.charge())
        return false;
    auto& block = function.blocks.at(block_index);
    DynamicReservation scope_growth(meter);
    auto binding_scratch = block.bindings.size();
    if (!meter.reserve(binding_scratch))
        return false;
    vector<Binding> kept;
    kept.reserve(binding_scratch);
    for (auto& binding : block.bindings) {
        if (!meter.charge())
            return false;
        bool conv_input = conversion(binding.op);
        for (auto& argument : binding.args) {
            resolve(argument, scope, meter, conv_input);
            if (meter.report.exhausted)
                return false;
        }
        if (reassociate(kept, binding, meter))
            ++report.reassociated;
        if (meter.report.exhausted)
            return false;
        bool erase_ok = !conv_use_reachable(function, block_index, binding.name, 0, meter);
        if (meter.report.exhausted)
            return false;
        if (auto replacement = erase_ok ? simplify(binding, meter)
                                        : std::optional<std::pair<Value, bool>>{}) {
            if (!remember(scope, binding.name, replacement->first, scope_growth))
                return false;
            ++report.propagated;
            ++report.removed;
            if (replacement->second)
                ++report.folded;
            continue;
        }
        if (meter.report.exhausted)
            return false;
        if (primitive(binding.op) && binding.args.size() == 2) {
            if (!meter.charge(2))
                return false;
            auto expression = key(binding);
            if (auto found = erase_ok && scope.expressions.find(expression) != scope.expressions.end()
                    ? scope.expressions.find(expression)
                    : scope.expressions.end();
                found != scope.expressions.end()) {
                if (!remember(scope, binding.name,
                              {binding.at, found->second, binding.result()}, scope_growth))
                    return false;
                ++report.reused;
                ++report.removed;
                continue;
            }
            Estimate expression_cost;
            expression_cost.item(expression.op);
            expression_cost.item(expression.left);
            expression_cost.item(expression.right);
            expression_cost.item(binding.name);
            if (!scope_growth.add(expression_cost.space))
                return false;
            scope.expressions.emplace(std::move(expression), binding.name);
        }
        // Calls are intentionally retained and never enter the expression
        // table: an unused call may trap or diverge.
        kept.push_back(std::move(binding));
    }
    block.bindings = std::move(kept);
    meter.release(binding_scratch);
    resolve(block.end.value, scope, meter);
    if (meter.report.exhausted)
        return false;
    for (auto& edge : block.end.edges)
        for (auto& argument : edge.args) {
            resolve(argument, scope, meter);
            if (meter.report.exhausted)
                return false;
        }

    const auto& end = block.end;
    if (end.kind == Kind::If) {
        auto amount = scope_size(scope);
        {
            Reservation reservation(meter, amount);
            if (!reservation)
                return false;
            Scope yes = scope;
            if (!transform(function, end.first, std::move(yes), meter, report))
                return false;
        }
        Reservation reservation(meter, amount);
        if (!reservation)
            return false;
        Scope no = scope;
        return transform(function, end.second, std::move(no), meter, report);
    }
    if (end.kind == Kind::Join) {
        auto amount = scope_size(scope);
        {
            Reservation reservation(meter, amount);
            if (!reservation)
                return false;
            Scope continuation = scope;
            for (const auto& parameter : end.params) {
                continuation.values.erase(parameter.name);
                for (auto it = continuation.expressions.begin(); it != continuation.expressions.end();) {
                    if (it->second == parameter.name)
                        it = continuation.expressions.erase(it);
                    else
                        ++it;
                }
            }
            if (!transform(function, end.first, std::move(continuation), meter, report))
                return false;
        }
        // The continuation and initial body are siblings: definitions made
        // in either child must not leak into the other.
        Reservation reservation(meter, amount);
        if (!reservation)
            return false;
        Scope initial = scope;
        return transform(function, end.second, std::move(initial), meter, report);
    }
    return true;
}
bool used_in_subtree(const Function& function, size_t block_index, const string& name, Meter& meter) {
    const auto& block = function.blocks[block_index];
    auto matches = [&](const Value& value) {
        if (!meter.charge())
            return true;
        return value.text == name;
    };
    for (const auto& binding : block.bindings)
        for (const auto& argument : binding.args)
            if (matches(argument))
                return true;
    if (meter.report.exhausted)
        return true;
    if (matches(block.end.value))
        return true;
    for (const auto& edge : block.end.edges)
        for (const auto& argument : edge.args)
            if (matches(argument))
                return true;
    if (meter.report.exhausted)
        return true;
    if (block.end.kind == Kind::If || block.end.kind == Kind::Join) {
        if (used_in_subtree(function, block.end.first, name, meter))
            return true;
        if (meter.report.exhausted ||
            used_in_subtree(function, block.end.second, name, meter))
            return true;
    }
    return false;
}
bool remove_dead(Function& function, size_t block_index, Meter& meter, OptimizeReport& report) {
    auto& block = function.blocks[block_index];
    if (block.end.kind == Kind::If || block.end.kind == Kind::Join) {
        if (!remove_dead(function, block.end.first, meter, report) ||
            !remove_dead(function, block.end.second, meter, report))
            return false;
    }
    // SSA definitions can only feed later bindings or nested descendants.
    // Visit in reverse so deleting the tail of an unused pure chain can make
    // its predecessor dead during this same sweep.
    for (size_t i = block.bindings.size(); i > 0;) {
        --i;
        auto& binding = block.bindings[i];
        if (!meter.charge())
            return false;
        if (!primitive(binding.op))
            continue;
        bool used = used_in_subtree(function, block_index, binding.name, meter);
        if (meter.report.exhausted)
            return false;
        if (used)
            continue;
        block.bindings.erase(block.bindings.begin() + static_cast<ptrdiff_t>(i));
        ++report.removed;
    }
    return true;
}
Estimate size_of(const Module& module) {
    // Include every copied IR record, vector element and string payload. This
    // estimate is also metered as work before the candidate copy is made.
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
} // namespace

OptimizeReport optimize_air(Module& air, OptimizeBudget allowance) {
    if (air.low)
        throw std::invalid_argument("AIR optimization requires AIR input");
    OptimizeReport report;
    auto estimate = size_of(air);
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
    // Account for the input representation and its candidate copy before
    // allocating. These are abstract units: one per IR/string element plus
    // the string payload bytes.
    report.work = estimate.work;
    Module candidate = air;
    verify(candidate);
    allowance.space -= estimate.space * 2;
    Meter meter{allowance, report};
    for (auto& function : candidate.functions) {
        if (function.is_extern) continue; // signature only — nothing to transform
        if (function.blocks.empty())
            throw std::logic_error("verified AIR function has no body");
        if (!transform(function, 0, {}, meter, report) ||
            !remove_dead(function, 0, meter, report))
            break;
    }
    if (report.exhausted) {
        OptimizeReport stopped;
        stopped.exhausted = true;
        stopped.meter = report.meter;
        stopped.work = report.work;
        return stopped;
    }
    verify(candidate);
    report.changed = report.folded || report.propagated || report.removed || report.reused ||
                     report.reassociated;
    if (report.changed)
        air = std::move(candidate);
    return report;
}
} // namespace air4
