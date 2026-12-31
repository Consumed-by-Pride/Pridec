#include "optimize.hpp"
#include <algorithm>
#include <bit>
#include <charconv>
#include <map>
#include <optional>
#include <limits>
#include <set>

namespace air4 {
namespace {
bool literal(const Value& value) { return !value.text.starts_with('%'); }
bool conversion(const string& op) {
    return op == "trunc" || op == "zext" || op == "sext" || op == "fpext" ||
           op == "fptrunc" || op == "sitofp" || op == "uitofp" || op == "fptosi" ||
           op == "fptoui" || op == "bitcast";
}
bool primitive(const string& op) {
    return op == "add" || op == "sub" || op == "mul" || op == "eq" || op == "ult" || op == "slt" ||
           op == "and" || op == "or" || op == "xor" || op == "shl" || op == "sar" || op == "shr";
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
    if ((binding.op == "add" || binding.op == "mul" || binding.op == "eq" ||
         binding.op == "and" || binding.op == "or" || binding.op == "xor") && right < left)
        std::swap(left, right);
    return {binding.op, std::move(left), std::move(right), binding.width};
}
using Values = std::map<string, Value>;
using Expressions = std::map<Expression, string>;
struct Scope {
    Values values;
    Expressions expressions;
    // Devirtualization facts, copied with the scope so each join/if child
    // sees exactly its parent region's facts:
    std::map<string, string> targets;                  // fnptr result -> "@callee"
    std::map<string, std::pair<string, int64_t>> addrs; // addr result -> (slot, offset)
    std::map<std::pair<string, int64_t>, string> cells; // (slot, offset) -> stored value
    std::set<string> slots;                            // results of stack()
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
    for (const auto& [name, callee] : scope.targets) {
        estimate.item(name);
        estimate.item(callee);
    }
    for (const auto& [name, key] : scope.addrs) {
        estimate.item(name);
        estimate.item(key.first);
    }
    for (const auto& [key, value] : scope.cells) {
        estimate.item(key.first);
        estimate.item(value);
    }
    for (const auto& slot : scope.slots)
        estimate.item(slot);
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
// The signed value of a bit pattern at the given width: sign-extend from
// bit width-1. Callers gate the width to 1..64.
int64_t signed_value(uint64_t value, unsigned width) {
    if (width >= 64)
        return static_cast<int64_t>(value);
    value &= mask(width);
    if (value & (uint64_t{1} << (width - 1)))
        return static_cast<int64_t>(value) - (static_cast<int64_t>(1) << width);
    return static_cast<int64_t>(value);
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
        else if (binding.op == "slt") {
            if (binding.width < 1 || binding.width > 64)
                return {};
            result = signed_value(a, binding.width) < signed_value(b, binding.width) ? 1 : 0;
        } else if (binding.op == "and")
            result = a & b;
        else if (binding.op == "or")
            result = a | b;
        else if (binding.op == "xor")
            result = a ^ b;
        else if (binding.op == "shl") {
            if (binding.width < 1 || binding.width > 64)
                return {};
            result = b >= binding.width ? 0 : (a << b) & mask(binding.width);
        } else if (binding.op == "shr") {
            if (binding.width < 1 || binding.width > 64)
                return {};
            result = b >= binding.width ? 0 : (a & mask(binding.width)) >> b;
        } else if (binding.op == "sar") {
            if (binding.width < 1 || binding.width > 64)
                return {};
            result = b >= binding.width
                         ? (signed_value(a, binding.width) < 0 ? mask(binding.width) : 0)
                         : (uint64_t)(signed_value(a, binding.width) >> b) & mask(binding.width);
        } else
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
    } else if (binding.op == "and") {
        if (zero(left) || zero(right))
            return std::pair{constant(binding, 0), false};
        if (left.text == right.text)
            return std::pair{left, false};
        if (binding.width >= 1 && binding.width <= 64) {
            if (literal(right) && bits(right) == mask(binding.width))
                return std::pair{left, false};
            if (literal(left) && bits(left) == mask(binding.width))
                return std::pair{right, false};
        }
    } else if (binding.op == "or") {
        if (zero(right))
            return std::pair{left, false};
        if (zero(left))
            return std::pair{right, false};
        if (left.text == right.text)
            return std::pair{left, false};
    } else if (binding.op == "xor") {
        if (zero(right))
            return std::pair{left, false};
        if (zero(left))
            return std::pair{right, false};
        if (!literal(left) && !literal(right) && left.text == right.text)
            return std::pair{constant(binding, 0), false};
    } else if (binding.op == "shl" || binding.op == "sar" || binding.op == "shr") {
        if (zero(right))
            return std::pair{left, false};
        if (zero(left))
            return std::pair{constant(binding, 0), false};
    } else if ((binding.op == "eq" || binding.op == "ult" || binding.op == "slt") &&
               !literal(left) && !literal(right) && left.text == right.text)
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
        // C0 fix: a failed scan lands on 0, not on size, so an index check
        // alone never fires and every miss wrongly matched previous[0] —
        // reassociating against an unrelated definition (the exp18 loop
        // deletion: `add(%n, 2^63)` became `add(%i_1, 0)` -> `%i_1`).
        if (definition >= previous.size() || previous[definition].name != nested.text)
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

// Every %-name a conversion consumes in this block and its Join/If
// subtree, snapshotted once when transform enters the block. transform
// makes each erase/simplify/CSE decision while later conversions still
// hold their ORIGINAL arguments and the subtree is untouched (children
// are transformed only after this block finishes), so the snapshot is
// exactly what the old per-binding subtree walk would have seen — on
// fs03 that walk cost 134M conversion() checks, ~60% of optimize-air.
// A path past depth 64 (or a failed charge) marks the snapshot
// incomplete and the caller keeps every def, matching the old walk's
// depth>64 -> "used" conservatism.
void collect_conv_operands(const Function& f, size_t block_index,
                           std::set<string>& out, int depth, bool& complete,
                           Meter& meter) {
    if (depth > 64) {
        complete = false;
        return;
    }
    const auto& b = f.blocks.at(block_index);
    for (const auto& inst : b.bindings) {
        if (!meter.charge()) {
            complete = false;
            return;
        }
        if (conversion(inst.op))
            for (const auto& arg : inst.args)
                if (arg.text.starts_with('%'))
                    out.insert(arg.text);
    }
    const auto& e = b.end;
    if (e.kind == Kind::Join || e.kind == Kind::If) {
        collect_conv_operands(f, e.first, out, depth + 1, complete, meter);
        if (!complete)
            return;
        collect_conv_operands(f, e.second, out, depth + 1, complete, meter);
    }
}

// Multiplication by a literal power of two is a left shift: x * 2^k and
// x << k have the same bit pattern modulo 2^width. The shift is written in
// place, before the generic simplification, so later passes see the shift.
// A literal of 1 is left to simplify (it is the identity), and 2^width masks
// to zero, which simplify folds.
bool compact(Function& function, Meter& meter);

bool strength_reduce(Binding& binding, Meter& meter) {
    if (binding.op != "mul" || binding.args.size() != 2 || binding.width < 2 ||
        binding.width > 64 || is_float_width(binding.width))
        return false;
    for (size_t side = 0; side < 2; ++side) {
        const Value factor = binding.args[side];
        const Value base = binding.args[1 - side];
        if (!literal(factor) || literal(base))
            continue;
        uint64_t number = bits(factor) & mask(binding.width);
        if (number == 0 || (number & (number - 1)) != 0)
            continue;
        const unsigned shift = static_cast<unsigned>(std::countr_zero(number));
        if (shift == 0 || shift >= binding.width)
            continue;
        if (!meter.charge())
            return false;
        binding.args = {base, constant(binding, shift)};
        binding.op = "shl";
        return true;
    }
    return false;
}

// Speculating a binding is sound only when it cannot trap, read memory or
// depend on control: integer arithmetic, comparisons and bit operations.
bool speculable(const Binding& binding) {
    static const std::set<string> ops{"add", "sub", "mul", "eq", "ult", "slt",
                                      "and", "or",  "xor", "shl", "sar", "shr"};
    return ops.count(binding.op) != 0 && binding.args.size() == 2 &&
           binding.extras.empty() && binding.width >= 1 && binding.width <= 64;
}

// If-conversion in AIR (a size trade, so it is gated by convert_select like the
// LAIR conversion): `if c { <pure>; ⟨a | ^exit⟩ } else { <pure>; ⟨b | ^exit⟩ }`
// becomes the two arms' pure bindings hoisted above the branch and one cut,
// `⟨select(c, a, b) | ^exit⟩`. Both alternatives are computed either way, so
// only a few speculable bindings are hoisted, and only when both arms are
// leaves that cut to this function's own exit with the function's result.
bool if_select(Function& function, OptimizeReport& report, Meter& meter) {
    constexpr size_t kMaxSpeculated = 4;
    std::map<string, size_t> defs;
    for (const auto& p : function.params)
        ++defs[p.name];
    for (const auto& b : function.blocks) {
        for (const auto& p : b.params)
            ++defs[p.name];
        for (const auto& inst : b.bindings) {
            ++defs[inst.name];
            for (const auto& extra : inst.extras)
                ++defs[extra];
        }
    }
    size_t serial = 0;
    for (size_t i = 0; i < function.blocks.size(); ++i) {
        if (function.blocks[i].end.kind != Kind::If)
            continue;
        if (!meter.charge())
            return false;
        const size_t yes = function.blocks[i].end.first;
        const size_t no = function.blocks[i].end.second;
        if (yes == no || yes >= function.blocks.size() || no >= function.blocks.size() ||
            yes == i || no == i)
            continue;
        auto arm_ok = [&](const Block& arm) {
            if (!arm.params.empty() || arm.end.kind != Kind::Cut || arm.end.dest != function.exit)
                return false;
            for (const auto& inst : arm.bindings)
                if (!speculable(inst) || defs[inst.name] != 1)
                    return false;
            return true;
        };
        const Block& arm_yes = function.blocks[yes];
        const Block& arm_no = function.blocks[no];
        if (!arm_ok(arm_yes) || !arm_ok(arm_no))
            continue;
        if (arm_yes.bindings.size() + arm_no.bindings.size() > kMaxSpeculated)
            continue;
        if (!meter.charge(2))
            return false;
        string name;
        do {
            name = "%air4_sel_" + std::to_string(serial++);
        } while (defs.count(name) != 0);
        defs[name] = 1;
        Block& block = function.blocks[i];
        Binding choice;
        choice.at = block.end.at;
        choice.name = name;
        choice.op = "select";
        choice.args = {block.end.value, arm_yes.end.value, arm_no.end.value};
        choice.width = function.result;
        block.bindings.insert(block.bindings.end(), arm_yes.bindings.begin(), arm_yes.bindings.end());
        block.bindings.insert(block.bindings.end(), arm_no.bindings.begin(), arm_no.bindings.end());
        block.bindings.push_back(std::move(choice));
        block.end.kind = Kind::Cut;
        block.end.value = Value{block.end.at, name, function.result};
        block.end.dest = function.exit;
        block.end.first = 0;
        block.end.second = 0;
        block.end.edges.clear();
        block.end.params.clear();
        ++report.ifselects;
    }
    return compact(function, meter);
}

bool transform(Function& function, size_t block_index, Scope scope, Meter& meter,
               OptimizeReport& report) {
    if (!meter.charge())
        return false;
    auto& block = function.blocks.at(block_index);
    std::set<string> conv_operands;
    bool conv_complete = true;
    collect_conv_operands(function, block_index, conv_operands, 0, conv_complete,
                          meter);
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
        if (meter.limit.shift_powers && strength_reduce(binding, meter))
            ++report.strength;
        if (meter.report.exhausted)
            return false;
        bool erase_ok = conv_complete && !conv_operands.count(binding.name);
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
                // The remembered value is another local: it carries its own
                // binding's type, and AIR prints no annotation on a reference
                // (P021), so the width stays zero.
                if (!remember(scope, binding.name,
                              {binding.at, found->second, 0}, scope_growth))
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

// ── Devirtualization ────────────────────────────────────────────────
// The emitter builds a local vtable in fresh `stack()` slots and dispatches
// with `calli(%fn, %env, args) : T`. When the code pointer provably comes
// out of such a local aggregate and nothing could have rewritten it, the
// indirect call is exactly one direct call, and the IR says so:
//
//     calli(%fn, %env, args) : T   →   call @F(%env, args) : T
//
// Facts are (local slot, byte offset) → stored value. Only addresses rooted
// at this function's own `stack()` results key a fact: distinct stack slots
// never alias, so no alias analysis is needed. A store through an untracked
// address, a volatile store, or a free clears every fact; a call clears the
// facts of exactly the slots whose addresses were passed to it (plus, for a
// pointer argument we cannot resolve, the facts of slots that already
// escaped) — the conservative rules that keep the rewrite sound without
// escape analysis. Join continuations are re-entered by jumps, so they
// start from the parent facts minus everything stored in their own or the
// initial body's subtree.

// Per-function callee signatures for the fold's arity/result pre-check.
using Signatures = std::map<string, std::pair<size_t, unsigned>>;

string resolve_name(const Scope& scope, string text, int depth = 0) {
    if (depth > 32)
        return text;
    if (auto found = scope.values.find(text); found != scope.values.end())
        return resolve_name(scope, found->second.text, depth + 1);
    return text;
}
// The local-slot key of an address value: follow value substitutions (load
// forwarding) then `addr` records. False means the address may alias
// anything, so it never keys a fact.
bool key_of(const std::set<string>& slots, const Values& values,
            const std::map<string, std::pair<string, int64_t>>& addrs, const string& text,
            string& slot, int64_t& offset, int depth = 0) {
    if (depth > 16)
        return false;
    if (auto found = values.find(text); found != values.end())
        return key_of(slots, values, addrs, found->second.text, slot, offset, depth + 1);
    if (auto found = addrs.find(text); found != addrs.end()) {
        slot = found->second.first;
        offset = found->second.second;
        return true;
    }
    if (slots.contains(text)) {
        slot = text;
        offset = 0;
        return true;
    }
    return false;
}
bool key_of(const Scope& scope, const string& text, string& slot, int64_t& offset, int depth = 0) {
    return key_of(scope.slots, scope.values, scope.addrs, text, slot, offset, depth);
}
bool offset_of(const Value& value, int64_t& out) {
    if (!literal(value))
        return false;
    const char* first = value.text.data();
    const char* last = first + value.text.size();
    auto [ptr, ec] = std::from_chars(first, last, out);
    return ec == std::errc{} && ptr == last;
}
// A pointer argument whose value we can name (a literal, a known code
// pointer) cannot be a local slot's address under an alias; anything else
// might be, so it kills the facts of slots that already escaped.
bool known_pointer(const Scope& scope, const string& text) {
    string resolved = resolve_name(scope, text);
    if (!resolved.starts_with('%'))
        return true;
    return scope.targets.contains(resolved);
}
void kill_base(std::map<std::pair<string, int64_t>, string>& cells, const string& slot) {
    for (auto it = cells.begin(); it != cells.end();)
        it = it->first.first == slot ? cells.erase(it) : std::next(it);
}
// Kill events of a subtree, collected before a join continuation is walked:
// which cells its jump sites can overwrite, with the address view and the
// escape set evolving in execution order.
struct KillState {
    bool all = false;
    std::set<std::pair<string, int64_t>> keys;
    std::set<string> bases;
    Values values;                                      // seeded, plus local load forwards
    std::map<string, std::pair<string, int64_t>> addrs; // seeded, plus local addr defs
    std::set<string> slots;                             // seeded
};
void collect_kills(const Scope& scope, const Function& function, size_t block_index,
                   KillState& state, std::set<string>& escaped, int depth = 0) {
    if (depth > 64) {
        state.all = true;
        return;
    }
    const Block& block = function.blocks[block_index];
    for (const Binding& binding : block.bindings) {
        const string& op = binding.op;
        if (op == "addr" && binding.args.size() == 2) {
            string slot;
            int64_t base = 0;
            int64_t width = 0;
            if (offset_of(binding.args[1], width) &&
                key_of(state.slots, state.values, state.addrs, binding.args[0].text, slot, base))
                state.addrs[binding.name] = {std::move(slot), base + width};
        } else if (op == "load" && binding.args.size() == 1) {
            string slot;
            int64_t offset = 0;
            if (key_of(state.slots, state.values, state.addrs, binding.args[0].text, slot, offset)) {
                if (auto found = scope.cells.find({slot, offset}); found != scope.cells.end())
                    state.values[binding.name] = Value{binding.at, found->second, binding.width};
            }
        } else if (op == "store" && binding.args.size() == 2) {
            string slot;
            int64_t offset = 0;
            if (key_of(state.slots, state.values, state.addrs, binding.args[0].text, slot, offset)) {
                state.keys.emplace(slot, offset);
                string stored = resolve_name(scope, binding.args[1].text);
                if (state.slots.contains(stored))
                    escaped.insert(stored);
            } else {
                state.all = true;
            }
            if (!literal(binding.args[1]) && state.slots.contains(binding.args[1].text))
                escaped.insert(binding.args[1].text);
        } else if (op == "vstore" || op == "free") {
            state.all = true;
        } else if (op == "call" || op == "calli" || op == "asm") {
            // An asm binding is an opaque memory and control barrier: it
            // may read or write anything its template reaches, so every
            // forwarded fact dies and every slot operand escapes.
            if (op == "asm")
                state.all = true;
            for (const Value& argument : binding.args) {
                if (literal(argument))
                    continue;
                string slot;
                int64_t offset = 0;
                if (key_of(state.slots, state.values, state.addrs, argument.text, slot, offset)) {
                    escaped.insert(slot);
                    state.bases.insert(std::move(slot));
                } else if (!known_pointer(scope, argument.text)) {
                    for (const string& base : escaped)
                        state.bases.insert(base);
                }
            }
        }
    }
    const End& end = block.end;
    // A value flowing into a join, cut, branch or return carries a slot's
    // address out of direct visibility.
    auto leak = [&](const Value& value) {
        if (!literal(value) && state.slots.contains(value.text))
            escaped.insert(value.text);
    };
    leak(end.value);
    for (const Edge& edge : end.edges)
        for (const Value& argument : edge.args)
            leak(argument);
    if (end.kind == Kind::Join || end.kind == Kind::If) {
        collect_kills(scope, function, end.first, state, escaped, depth + 1);
        collect_kills(scope, function, end.second, state, escaped, depth + 1);
    }
}
// Walk one block's bindings, recording facts and folding proven `calli`s.
// `escaped` is a monotone per-function set: an address that left direct
// visibility once keeps killing its slot's facts everywhere after.
bool devirt(OptimizeReport& report, const Signatures& signatures, Function& function,
            size_t block_index, Scope scope, std::set<string>& escaped, Meter& meter,
            int depth = 0) {
    if (depth > 64)
        return true;
    Block& block = function.blocks[block_index];
    for (Binding& binding : block.bindings) {
        if (!meter.charge())
            return false;
        const string& op = binding.op;
        if (op == "fnptr" && !binding.args.empty()) {
            scope.targets[binding.name] = binding.args[0].text;
        } else if (op == "stack") {
            scope.slots.insert(binding.name);
        } else if (op == "addr" && binding.args.size() == 2) {
            string slot;
            int64_t base = 0, offset = 0;
            if (offset_of(binding.args[1], offset) &&
                key_of(scope, binding.args[0].text, slot, base))
                scope.addrs[binding.name] = {std::move(slot), base + offset};
        } else if (op == "load" && binding.args.size() == 1) {
            string slot;
            int64_t offset = 0;
            if (key_of(scope, binding.args[0].text, slot, offset)) {
                if (auto found = scope.cells.find({slot, offset}); found != scope.cells.end()) {
                    scope.values[binding.name] = Value{binding.at, found->second, binding.width};
                    ++report.forwarded;
                }
            }
        } else if (op == "store" && binding.args.size() == 2) {
            string slot;
            int64_t offset = 0;
            if (key_of(scope, binding.args[0].text, slot, offset)) {
                scope.cells[{std::move(slot), offset}] = binding.args[1].text;
                string stored = resolve_name(scope, binding.args[1].text);
                if (scope.slots.contains(stored))
                    escaped.insert(stored);
            } else {
                scope.cells.clear();
            }
            if (!literal(binding.args[1]) && scope.slots.contains(binding.args[1].text))
                escaped.insert(binding.args[1].text);
        } else if (op == "vstore" || op == "free") {
            scope.cells.clear();
        } else if (op == "call" || op == "calli" || op == "asm") {
            // asm invalidates every forwarded cell before the escape walk
            // below; the calli fold only fires for an actual `calli`.
            if (op == "asm")
                scope.cells.clear();
            if (op == "calli" && binding.args.size() >= 2) {
                // Prove the target: the code pointer resolves to one
                // function whose signature accepts exactly these arguments.
                string target = resolve_name(scope, binding.args[0].text);
                if (target.starts_with('%')) {
                    if (auto found = scope.targets.find(target); found != scope.targets.end())
                        target = found->second;
                }
                if (target.starts_with('@')) {
                    // Function names carry their `@` in the IR.
                    auto signature = signatures.find(target);
                    if (signature != signatures.end() &&
                        signature->second.first == binding.args.size() - 1 &&
                        signature->second.second == binding.width) {
                        if (!meter.reserve(1))
                            return false;
                        binding.op = target;
                        binding.args.erase(binding.args.begin());
                        ++report.folded;
                    }
                }
            }
            // The callee may write through any slot address it was handed.
            for (const Value& argument : binding.args) {
                if (literal(argument))
                    continue;
                string slot;
                int64_t offset = 0;
                if (key_of(scope, argument.text, slot, offset)) {
                    escaped.insert(slot);
                    kill_base(scope.cells, slot);
                } else if (!known_pointer(scope, argument.text)) {
                    for (const string& base : escaped)
                        kill_base(scope.cells, base);
                }
            }
        }
    }
    const End& end = block.end;
    auto leak = [&](const Value& value) {
        if (!literal(value) && scope.slots.contains(value.text))
            escaped.insert(value.text);
    };
    leak(end.value);
    for (const Edge& edge : end.edges)
        for (const Value& argument : edge.args)
            leak(argument);
    if (end.kind == Kind::Join) {
        Scope continuation = scope;
        for (const auto& parameter : end.params) {
            continuation.values.erase(parameter.name);
            for (auto it = continuation.expressions.begin(); it != continuation.expressions.end();) {
                if (it->second == parameter.name)
                    it = continuation.expressions.erase(it);
                else
                    ++it;
            }
            continuation.targets.erase(parameter.name);
            continuation.addrs.erase(parameter.name);
            continuation.slots.erase(parameter.name);
            for (auto it = continuation.cells.begin(); it != continuation.cells.end();) {
                it = it->first.first == parameter.name ? continuation.cells.erase(it) : std::next(it);
            }
        }
        // The initial body runs first and the continuation is re-entered by
        // jumps from either body, so the continuation keeps only facts that
        // neither subtree can overwrite.
        auto amount = scope_size(scope);
        {
            Reservation reservation(meter, amount);
            if (!reservation)
                return false;
            KillState initial_kills;
            initial_kills.values = scope.values;
            initial_kills.addrs = scope.addrs;
            initial_kills.slots = scope.slots;
            collect_kills(scope, function, end.second, initial_kills, escaped, depth + 1);
            if (initial_kills.all)
                continuation.cells.clear();
            else {
                for (const auto& key : initial_kills.keys)
                    continuation.cells.erase(key);
                for (const auto& base : initial_kills.bases)
                    kill_base(continuation.cells, base);
            }
            Scope initial = scope;
            if (!devirt(report, signatures, function, end.second, std::move(initial), escaped,
                        meter, depth + 1))
                return false;
        }
        Reservation reservation(meter, amount);
        if (!reservation)
            return false;
        KillState continuation_kills;
        continuation_kills.values = scope.values;
        continuation_kills.addrs = scope.addrs;
        continuation_kills.slots = scope.slots;
        collect_kills(scope, function, end.first, continuation_kills, escaped, depth + 1);
        if (continuation_kills.all)
            continuation.cells.clear();
        else {
            for (const auto& key : continuation_kills.keys)
                continuation.cells.erase(key);
            for (const auto& base : continuation_kills.bases)
                kill_base(continuation.cells, base);
        }
        return devirt(report, signatures, function, end.first, std::move(continuation), escaped,
                      meter, depth + 1);
    }
    if (end.kind == Kind::If) {
        auto amount = scope_size(scope);
        {
            Reservation reservation(meter, amount);
            if (!reservation)
                return false;
            Scope yes = scope;
            if (!devirt(report, signatures, function, end.first, std::move(yes), escaped, meter,
                        depth + 1))
                return false;
        }
        Reservation reservation(meter, amount);
        if (!reservation)
            return false;
        Scope no = scope;
        return devirt(report, signatures, function, end.second, std::move(no), escaped, meter,
                      depth + 1);
    }
    return true;
}
// Does any conversion in the subtree rooted at `block_index` read `name` as
// its operand? Such a use cannot take a bare literal: LAIR recovers a
// literal's width from the operand context, and a conversion's context is
// its result type, not the source's (the same rule resolve()'s
// conversion_input flag follows for direct substitution).
bool converted_in_subtree(const Function& function, size_t block_index,
                          const string& name, Meter& meter) {
    const auto& block = function.blocks[block_index];
    for (const auto& binding : block.bindings) {
        if (!conversion(binding.op))
            continue;
        for (const auto& argument : binding.args) {
            if (!meter.charge())
                return false;
            if (argument.text == name)
                return true;
        }
    }
    if (meter.report.exhausted)
        return false;
    if (block.end.kind == Kind::If || block.end.kind == Kind::Join) {
        if (converted_in_subtree(function, block.end.first, name, meter))
            return true;
        if (meter.report.exhausted)
            return false;
        if (converted_in_subtree(function, block.end.second, name, meter))
            return true;
    }
    return false;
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
        if (!primitive(binding.op) && binding.op != "load" && binding.op != "addr" &&
            binding.op != "fnptr" && binding.op != "gptr")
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
// ---- pure-node late scheduling --------------------------------------------
// Run 24b: a pure binding sinks to the latest position inside its block
// that keeps it legal. It never passes a binding that uses its result,
// never passes another pure primitive (their relative order is the
// tie-break that keeps the result stable), and never crosses an ordered
// binding — `air.md:51` names load, store, addr, stack and call, whose
// effects ride the state chain in binding order — so no state op moves.
// What it may pass is a conversion: a stateless reinterpretation of a
// value that is already there. SSA names are unique (verify rejects
// duplicates) and every operand definition sits above the original
// position, so crossing cannot capture a different definition or leave
// the value undefined; control transfers are block ends, not bindings,
// and stay fixed. The scan runs bottom-up so each binding settles after
// the uses below it, and repeats while anything sinks. `misplaced_pure`
// counts what a run would still move: positive on input, zero on the
// output of this pass — the gate's failing-when-disabled number.
bool crossable(const Binding& b) { return conversion(b.op); }
size_t sink_boundary(const vector<Binding>& list, size_t i) {
    for (size_t j = i + 1; j < list.size(); ++j) {
        for (const auto& arg : list[j].args)
            if (arg.text == list[i].name)
                return j; // a use must stay above its definition
        if (primitive(list[j].op))
            return j; // primitives keep their relative order
        if (!crossable(list[j]))
            return j; // ordered state or an unknown op blocks
    }
    return list.size();
}
bool late_schedule(Function& function, Meter& meter, OptimizeReport& report) {
    for (auto& block : function.blocks) {
        auto& list = block.bindings;
        bool moved = true;
        while (moved) {
            moved = false;
            for (size_t i = list.size(); i-- > 0;) {
                if (!meter.charge())
                    return false;
                if (!primitive(list[i].op))
                    continue;
                size_t j = sink_boundary(list, i);
                if (j - 1 == i)
                    continue;
                Binding moving = std::move(list[i]);
                list.erase(list.begin() + static_cast<ptrdiff_t>(i));
                list.insert(list.begin() + static_cast<ptrdiff_t>(j - 1),
                            std::move(moving));
                ++report.scheduled;
                moved = true;
            }
        }
    }
    return true;
}
// ---- continuation-tree cut elimination -------------------------------------
// A join owns a continuation body K and a continuation-escape body C; C runs
// first, and verify's scoping puts every transfer to `^j` inside that one
// construct, with the join's bindings and everything above them available at
// K and at every site alike. That lexical fact, not a dominator tree, is what
// these three rewrites rest on: a join no site outside K ever enters is dead,
// a join whose K holds no site for itself has exactly one entry — its single
// site in C — and inlining K there moves code instead of copying it, so no
// rewrite can grow the program or outlive a binding. Loop headers keep a site
// in K (the back edge), multi-entry joins keep their body, and a parameter is
// folded only when every site agrees on its value and that value is visible
// above the continuation.

// Names visible at a block: the bindings on the path from the root plus the
// parameters bound at a continuation root. Frames point at their parent, so a
// visibility question walks the path and never copies it.
struct NameFrame {
    const NameFrame* parent = nullptr;
    vector<string> names;
};
bool visible(const NameFrame* frame, const string& name) {
    for (; frame; frame = frame->parent)
        for (const auto& candidate : frame->names)
            if (candidate == name)
                return true;
    return false;
}
// Every block in the subtree rooted at `i` whose transfer targets `dest`.
// Scanned fresh at each join: its children have already rewritten their own
// subtrees, so the counts are exactly the ones the rewrite will act on.
void collect_sites(const Function& function, size_t i, const string& dest,
                   vector<size_t>& sites, Meter& meter) {
    if (!meter.charge())
        return;
    const auto& block = function.blocks[i];
    const auto& end = block.end;
    if (end.kind == Kind::Cut) {
        if (end.dest == dest)
            sites.push_back(i);
    } else if (end.kind == Kind::Jump) {
        for (const auto& edge : end.edges)
            if (edge.label == dest) {
                sites.push_back(i);
                break;
            }
    }
    if (end.kind == Kind::If || end.kind == Kind::Join) {
        collect_sites(function, end.first, dest, sites, meter);
        if (!meter.report.exhausted)
            collect_sites(function, end.second, dest, sites, meter);
    }
}
// Replace every read of `name` in the subtree with `value`: binding
// arguments, the cut/return/if value and jump arguments. Declarations are
// untouched — names are unique, so a read never collides with a binder.
void substitute(Function& function, size_t i, const string& name, const Value& value,
                Meter& meter) {
    if (!meter.charge())
        return;
    auto& block = function.blocks[i];
    for (auto& binding : block.bindings)
        for (auto& argument : binding.args)
            if (argument.text == name)
                argument = value;
    auto& end = block.end;
    if (end.value.text == name)
        end.value = value;
    for (auto& edge : end.edges)
        for (auto& argument : edge.args)
            if (argument.text == name)
                argument = value;
    if (end.kind == Kind::If || end.kind == Kind::Join) {
        substitute(function, end.first, name, value, meter);
        if (!meter.report.exhausted)
            substitute(function, end.second, name, value, meter);
    }
}
// What site `site` passes for the parameter at `p`, or null when the shape is
// not the verified one (a cut only ever meets a unary join).
const Value* site_argument(const End& site, size_t p, size_t arity) {
    if (site.kind == Kind::Cut)
        return arity == 1 ? &site.value : nullptr;
    if (site.kind == Kind::Jump && !site.edges.empty() && p < site.edges[0].args.size())
        return &site.edges[0].args[p];
    return nullptr;
}
// A join that stays (its continuation is entered from more than one place, or
// from its own back edge): drop parameters K never reads and stand the sites'
// agreed-upon value in for the ones it does. Every site counts — a back edge
// inside K passes the parameter too, so agreement has to hold there as well,
// and each site's argument list has to lose the parameter with it.
bool fold_params(Function& function, OptimizeReport& report, Meter& meter, size_t i,
                 const vector<size_t>& inside, const vector<size_t>& outside,
                 const NameFrame& frame) {
    auto& join = function.blocks[i].end;
    const Params& params = join.params;
    if (params.empty() || outside.empty())
        return true;
    vector<size_t> sites;
    sites.reserve(inside.size() + outside.size());
    sites.insert(sites.end(), outside.begin(), outside.end());
    sites.insert(sites.end(), inside.begin(), inside.end());
    for (size_t s : sites) { // only the verified shape is rewritten
        const auto& site = function.blocks[s].end;
        if (site.kind == Kind::Cut ? params.size() != 1
                                   : site.edges.empty() ||
                                         site.edges[0].args.size() != params.size())
            return true;
    }
    vector<char> drop(params.size(), 0), replaced(params.size(), 0);
    vector<Value> replacement(params.size());
    for (size_t p = 0; p < params.size(); ++p) {
        if (!meter.charge())
            return false;
        bool used = used_in_subtree(function, join.first, params[p].name, meter);
        if (meter.report.exhausted)
            return false;
        if (!used) {
            drop[p] = 1; // nothing in K reads it
            continue;
        }
        const Value* first = site_argument(function.blocks[sites[0]].end, p, params.size());
        if (first && literal(*first) &&
            converted_in_subtree(function, join.first, params[p].name, meter)) {
            if (meter.report.exhausted)
                return false;
            continue; // keep the parameter: a conversion reads it
        }
        if (!first)
            continue;
        bool uniform = true;
        for (size_t s : sites) {
            const Value* argument = site_argument(function.blocks[s].end, p, params.size());
            if (!argument || argument->text != first->text || argument->width != first->width) {
                uniform = false;
                break;
            }
        }
        // The entry site sits in C and cannot name anything defined inside K,
        // so an agreed-upon value is visible above the continuation — which is
        // exactly where substituting it into K keeps it in scope.
        if (!uniform || (!literal(*first) && !visible(&frame, first->text)))
            continue;
        drop[p] = 1;
        replaced[p] = 1;
        replacement[p] = *first;
    }
    size_t dropped = 0;
    for (char d : drop)
        dropped += d != 0;
    if (!dropped)
        return true;
    for (size_t p = 0; p < params.size(); ++p)
        if (drop[p] && replaced[p]) {
            substitute(function, join.first, params[p].name, replacement[p], meter);
            if (meter.report.exhausted)
                return false;
        }
    // Sites first: they still index the original parameter list.
    vector<size_t> keep;
    for (size_t p = 0; p < params.size(); ++p)
        if (!drop[p])
            keep.push_back(p);
    for (size_t s : sites) {
        auto& site = function.blocks[s].end;
        if (site.kind == Kind::Cut) {
            // The join lost its only parameter and a cut carries exactly one
            // value: the surviving transfer is a plain jump.
            End jump;
            jump.at = site.at;
            jump.kind = Kind::Jump;
            jump.edges.push_back(Edge{site.dest, {}});
            site = jump;
        } else {
            vector<Value> arguments;
            arguments.reserve(keep.size());
            for (size_t p : keep)
                arguments.push_back(site.edges[0].args[p]);
            site.edges[0].args = std::move(arguments);
        }
    }
    Params reduced;
    reduced.reserve(keep.size());
    for (size_t p : keep)
        reduced.push_back(params[p]);
    join.params = std::move(reduced);
    report.joinparams += dropped;
    return true;
}
// Post-order over the continuation tree: children first, then the join they
// hang under. A block is orphaned only by its parent's decision, which runs
// after the block's own, so every index the walk holds is live when used.
bool cut_blocks(Function& function, OptimizeReport& report, Meter& meter, size_t i,
                const NameFrame* parent, const Params& bound) {
    Reservation space(meter, bound.size() + function.blocks[i].bindings.size());
    if (!space)
        return false;
    NameFrame frame;
    frame.parent = parent;
    for (const auto& parameter : bound)
        frame.names.push_back(parameter.name);
    for (const auto& binding : function.blocks[i].bindings)
        frame.names.push_back(binding.name);
    auto& block = function.blocks[i];
    auto& end = block.end;
    if (end.kind == Kind::If || end.kind == Kind::Join) {
        if (!cut_blocks(function, report, meter, end.first, &frame,
                        end.kind == Kind::Join ? end.params : Params{}))
            return false;
        if (!cut_blocks(function, report, meter, end.second, &frame, {}))
            return false;
    }
    if (end.kind != Kind::Join)
        return true;
    vector<size_t> sites_in, sites_out;
    collect_sites(function, end.first, end.dest, sites_in, meter);
    if (!meter.report.exhausted)
        collect_sites(function, end.second, end.dest, sites_out, meter);
    if (meter.report.exhausted)
        return false;
    if (sites_out.empty()) {
        // Dead: K is reachable only through transfers that do not exist. The
        // escape body takes the join's place; K's whole subtree goes with it.
        auto& escape = function.blocks[end.second];
        block.bindings.insert(block.bindings.end(), escape.bindings.begin(),
                              escape.bindings.end());
        end = escape.end;
        ++report.deadjoins;
        return true;
    }
    if (sites_out.size() == 1 && sites_in.empty()) {
        // β: one entry, from the single site in C. The continuation's
        // bindings follow the site's own, its transfer replaces the site's,
        // and the escape body then collapses into the join's block — in that
        // order, so a site that is the escape body itself survives the move.
        const End& site_end = function.blocks[sites_out[0]].end;
        vector<Value> arguments;
        if (site_end.kind == Kind::Cut) {
            if (end.params.size() != 1)
                return true;
            arguments.push_back(site_end.value);
        } else {
            if (site_end.edges.empty() || site_end.edges[0].args.size() != end.params.size())
                return true;
            arguments = site_end.edges[0].args;
        }
        for (size_t p = 0; p < end.params.size(); ++p) {
            if (literal(arguments[p]) &&
                converted_in_subtree(function, end.first, end.params[p].name, meter)) {
                if (meter.report.exhausted)
                    return false;
                return true; // keep the join: a conversion reads the parameter
            }
        }
        for (size_t p = 0; p < end.params.size(); ++p) {
            substitute(function, end.first, end.params[p].name, arguments[p], meter);
            if (meter.report.exhausted)
                return false;
        }
        auto& site_block = function.blocks[sites_out[0]];
        auto& continuation = function.blocks[end.first];
        site_block.bindings.insert(site_block.bindings.end(), continuation.bindings.begin(),
                                   continuation.bindings.end());
        site_block.end = continuation.end;
        auto& escape = function.blocks[end.second];
        block.bindings.insert(block.bindings.end(), escape.bindings.begin(),
                              escape.bindings.end());
        end = escape.end;
        ++report.beta;
        return true;
    }
    return fold_params(function, report, meter, i, sites_in, sites_out, frame);
}
// Drop the blocks a rewrite orphaned: keep only what block 0 still reaches,
// in source order, and relink the child indices. Without this the printer and
// the lowering already skip unreferenced blocks (both walk from 0), but the
// in-memory module would keep counting them.
bool compact(Function& function, Meter& meter) {
    const size_t count = function.blocks.size();
    vector<char> reachable(count, 0);
    vector<size_t> pending{0};
    reachable[0] = 1;
    size_t live = 1;
    while (!pending.empty()) {
        if (!meter.charge())
            return false;
        size_t i = pending.back();
        pending.pop_back();
        const auto& end = function.blocks[i].end;
        if (end.kind == Kind::If || end.kind == Kind::Join)
            for (size_t child : {end.first, end.second})
                if (!reachable[child]) {
                    reachable[child] = 1;
                    ++live;
                    pending.push_back(child);
                }
    }
    if (live == count)
        return true;
    vector<size_t> remap(count, count);
    vector<Block> kept;
    kept.reserve(live);
    for (size_t i = 0; i < count; ++i)
        if (reachable[i]) {
            remap[i] = kept.size();
            kept.push_back(std::move(function.blocks[i]));
        }
    for (auto& block : kept)
        if (block.end.kind == Kind::If || block.end.kind == Kind::Join) {
            block.end.first = remap[block.end.first];
            block.end.second = remap[block.end.second];
        }
    function.blocks = std::move(kept);
    return true;
}
// Run the three rewrites over one function, then compact what they orphaned.
bool cut_elim(Function& function, OptimizeReport& report, Meter& meter) {
    if (function.blocks.empty())
        return true;
    if (!cut_blocks(function, report, meter, 0, nullptr, function.params))
        return false;
    return compact(function, meter);
}
// An `if` whose condition has folded to a literal takes one arm: the arm's
// bindings and its end take the block's place — the splice a dead join
// performs — and the discarded arm leaves with compact. Nested literals
// surface as the loop returns to the block, so the pass runs to a fixpoint.
// Nothing outside a body jumps into it (verify's scoping), which is what
// makes the discarded subtree safe to drop.
bool reduce_constant_ifs(Function& function, OptimizeReport& report, Meter& meter) {
    if (function.blocks.empty())
        return true;
    size_t traps_before = 0;
    for (const auto& block : function.blocks)
        if (block.end.kind == Kind::Trap)
            ++traps_before;
    vector<char> dead(function.blocks.size(), 0);
    // The discarded arm and everything under it lose their only entry; the
    // taken arm's block is absorbed, though its children live on in the end
    // that replaced it. Both stop the fixpoint from re-reducing corpses.
    auto discard = [&](auto&& self, size_t i) -> void {
        if (dead[i])
            return;
        dead[i] = 1;
        const auto& end = function.blocks[i].end;
        if (end.kind == Kind::If || end.kind == Kind::Join) {
            self(self, end.first);
            self(self, end.second);
        }
    };
    bool changed = true;
    while (changed) {
        changed = false;
        for (size_t i = 0; i < function.blocks.size(); ++i) {
            if (dead[i])
                continue;
            auto& block = function.blocks[i];
            auto& end = block.end;
            if (end.kind != Kind::If || end.value.text.starts_with('%'))
                continue;
            // A decimal literal only selects an arm when it is a bit.
            if (end.value.text != "0" && end.value.text != "1")
                continue;
            if (!meter.charge())
                return false;
            size_t taken = end.value.text == "1" ? end.first : end.second;
            size_t dropped = end.value.text == "1" ? end.second : end.first;
            auto& arm = function.blocks[taken];
            block.bindings.insert(block.bindings.end(), arm.bindings.begin(),
                                  arm.bindings.end());
            end = arm.end;
            dead[taken] = 1;
            discard(discard, dropped);
            ++report.branches;
            changed = true;
        }
    }
    if (!compact(function, meter))
        return false;
    size_t traps_after = 0;
    for (const auto& block : function.blocks)
        if (block.end.kind == Kind::Trap)
            ++traps_after;
    report.traps += traps_before - traps_after;
    return true;
}
// ---- structured tree rewrites --------------------------------------------
// Alpha-equivalence of two subtrees: bindings, ends and join destinations
// matched under a renaming. A name defined above the arms is shared and
// must spell alike; an arm-local name maps bijectively. `meter` may be null
// for the ops counter, which only reads.
struct Alpha {
    const Function& function;
    Meter* meter;
    std::map<string, string> names;  // arm-A name -> arm-B name
    std::map<string, string> labels; // arm-A ^k -> arm-B ^k
    Alpha(const Function& f, Meter* m = nullptr) : function(f), meter(m) {}
    bool charge() const {
        return !meter || meter->charge();
    }
    bool mapped_to(const string& b) const {
        for (const auto& [a, v] : names)
            if (v == b)
                return true;
        for (const auto& [a, v] : labels)
            if (v == b)
                return true;
        return false;
    }
    bool value(const Value& a, const Value& b) {
        if (a.width != b.width)
            return false;
        bool an = !a.text.empty() && (a.text[0] == '%' || a.text[0] == '^');
        bool bn = !b.text.empty() && (b.text[0] == '%' || b.text[0] == '^');
        if (an != bn)
            return false;
        if (!an)
            return a.text == b.text;
        if (auto it = names.find(a.text); it != names.end())
            return it->second == b.text;
        if (auto it = labels.find(a.text); it != labels.end())
            return it->second == b.text;
        return a.text == b.text && !mapped_to(b.text);
    }
    bool define(const string& a, const string& b) {
        if (auto it = names.find(a); it != names.end())
            return it->second == b;
        if (mapped_to(b))
            return false;
        names[a] = b;
        return true;
    }
    bool destination(const string& a, const string& b) {
        if (a == b)
            return true;
        if (auto it = labels.find(a); it != labels.end())
            return it->second == b;
        if (a.rfind('^', 0) == 0 && b.rfind('^', 0) == 0 &&
            a != function.exit && b != function.exit && !mapped_to(b)) {
            labels[a] = b;
            return true;
        }
        return false;
    }
    bool edge(const Edge& a, const Edge& b) {
        if (!destination(a.label, b.label) || a.args.size() != b.args.size())
            return false;
        for (size_t i = 0; i < a.args.size(); ++i)
            if (!value(a.args[i], b.args[i]))
                return false;
        return true;
    }
    bool end(const End& a, const End& b) {
        if (a.kind != b.kind || !charge())
            return false;
        switch (a.kind) {
        case Kind::If:
            return value(a.value, b.value) && subtree(a.first, b.first) &&
                   subtree(a.second, b.second);
        case Kind::Join:
            if (a.params.size() != b.params.size() ||
                !destination(a.dest, b.dest))
                return false;
            for (size_t i = 0; i < a.params.size(); ++i)
                if (a.params[i].width != b.params[i].width ||
                    !define(a.params[i].name, b.params[i].name))
                    return false;
            return subtree(a.first, b.first) && subtree(a.second, b.second);
        case Kind::Jump:
        case Kind::Branch:
            if (a.edges.size() != b.edges.size())
                return false;
            if (a.kind == Kind::Branch && !value(a.value, b.value))
                return false;
            for (size_t i = 0; i < a.edges.size(); ++i)
                if (!edge(a.edges[i], b.edges[i]))
                    return false;
            return true;
        case Kind::Cut:
            return value(a.value, b.value) && destination(a.dest, b.dest);
        case Kind::Trap:
        case Kind::Return:
            return value(a.value, b.value);
        }
        return false;
    }
    bool subtree(size_t a, size_t b) {
        if (a == b)
            return true; // shared node
        if (!charge())
            return false;
        const auto& ba = function.blocks[a];
        const auto& bb = function.blocks[b];
        if (ba.params.size() != bb.params.size() ||
            ba.bindings.size() != bb.bindings.size())
            return false;
        for (size_t i = 0; i < ba.params.size(); ++i)
            if (ba.params[i].width != bb.params[i].width ||
                !define(ba.params[i].name, bb.params[i].name))
                return false;
        for (size_t i = 0; i < ba.bindings.size(); ++i) {
            const auto& x = ba.bindings[i];
            const auto& y = bb.bindings[i];
            if (x.op != y.op || x.width != y.width || x.args.size() != y.args.size())
                return false;
            for (size_t j = 0; j < x.args.size(); ++j)
                if (!value(x.args[j], y.args[j]))
                    return false;
            if (!define(x.name, y.name))
                return false;
        }
        return end(ba.end, bb.end);
    }
};
// An `if` whose arms are equal up to renaming selects nothing: the first
// arm takes the block's place and the second leaves with compact. The
// splice mirrors the dead-join collapse — nothing outside a body jumps
// into it, which is what makes the discarded subtree safe to drop.
bool merge_arms(Function& function, OptimizeReport& report, Meter& meter) {
    if (function.blocks.empty())
        return true;
    bool changed = true;
    while (changed) {
        changed = false;
        for (size_t i = 0; i < function.blocks.size(); ++i) {
            auto& block = function.blocks[i];
            auto& end = block.end;
            if (end.kind != Kind::If || end.first == end.second)
                continue;
            if (!meter.charge())
                return false;
            const auto& arm = function.blocks[end.first];
            if (!arm.params.empty()) // an if passes no edge arguments
                continue;
            Alpha alpha{function, &meter};
            if (!alpha.subtree(end.first, end.second))
                continue;
            block.bindings.insert(block.bindings.end(), arm.bindings.begin(),
                                  arm.bindings.end());
            end = arm.end;
            ++report.merged;
            changed = true;
        }
        if (!compact(function, meter))
            return false;
    }
    return true;
}
// Replace every use of `from` with `to` inside one subtree.
bool rename_uses(Function& function, size_t index, const string& from,
                 const string& to, Meter& meter) {
    if (!meter.charge())
        return false;
    auto& block = function.blocks[index];
    auto fix = [&](Value& value) {
        if (value.text == from)
            value.text = to;
    };
    for (auto& binding : block.bindings)
        for (auto& argument : binding.args)
            fix(argument);
    fix(block.end.value);
    for (auto& edge : block.end.edges)
        for (auto& argument : edge.args)
            fix(argument);
    if (block.end.kind == Kind::If || block.end.kind == Kind::Join)
        return rename_uses(function, block.end.first, from, to, meter) &&
               rename_uses(function, block.end.second, from, to, meter);
    return true;
}
// Both arms do nothing but test the same condition: the test moves above
// the `if` — its definition runs unconditionally, which is free for a pure
// primitive — and the arms keep the original branch. The duplicate
// definition leaves, and any use of it in the second arm's subtree now
// names the survivor. Only the one-binding form ships: with more arm
// bindings the duplicated work would outweigh the dropped definition.
bool factor_tests(Function& function, OptimizeReport& report, Meter& meter) {
    if (function.blocks.empty())
        return true;
    bool changed = true;
    while (changed) {
        changed = false;
        for (size_t i = 0; i < function.blocks.size(); ++i) {
            auto& block = function.blocks[i];
            auto& end = block.end;
            if (end.kind != Kind::If || end.first == end.second)
                continue;
            auto& yes = function.blocks[end.first];
            auto& no = function.blocks[end.second];
            if (yes.bindings.size() != 1 || no.bindings.size() != 1 ||
                yes.end.kind != Kind::If || no.end.kind != Kind::If)
                continue;
            if (!meter.charge())
                return false;
            const Binding& test_yes = yes.bindings[0];
            const Binding& test_no = no.bindings[0];
            if (!primitive(test_yes.op) || test_yes.op != test_no.op ||
                test_yes.width != test_no.width ||
                test_yes.args.size() != test_no.args.size())
                continue;
            bool same_args = true;
            for (size_t a = 0; a < test_yes.args.size(); ++a)
                if (test_yes.args[a].text != test_no.args[a].text)
                    same_args = false;
            if (!same_args || yes.end.value.text != test_yes.name ||
                no.end.value.text != test_no.name)
                continue;
            // The second arm's subtree stops naming its own definition.
            if (!rename_uses(function, end.second, test_no.name, test_yes.name,
                             meter))
                return false;
            Binding moved = test_yes;
            block.bindings.push_back(moved);
            yes.end.value = end.value; // both arms keep the original branch
            no.end.value = end.value;
            yes.bindings.clear();
            no.bindings.clear();
            end.value.text = moved.name;
            ++report.factored;
            changed = true;
        }
    }
    return true;
}
// Merge, factor and dead-code removal expose each other's shapes: a
// splice orphans a condition whose erasure aligns two arms, and late
// scheduling's reordering can align binding lists. Alternate to a
// fixpoint — each application strictly drops a block or a binding, so
// the loop terminates on its own.
bool tree_rewrite(Function& function, OptimizeReport& report, Meter& meter) {
    if (function.blocks.empty())
        return true;
    size_t before = report.merged + report.factored + report.removed;
    while (true) {
        if (!merge_arms(function, report, meter))
            return false;
        if (!factor_tests(function, report, meter))
            return false;
        if (!remove_dead(function, 0, meter, report))
            return false;
        if (report.merged + report.factored + report.removed == before)
            return true;
        before = report.merged + report.factored + report.removed;
    }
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

size_t misplaced_pure(const Module& air) {
    size_t count = 0;
    for (const auto& function : air.functions) {
        if (function.is_extern)
            continue;
        for (const auto& block : function.blocks)
            for (size_t i = 0; i < block.bindings.size(); ++i)
                if (primitive(block.bindings[i].op) &&
                    sink_boundary(block.bindings, i) - 1 > i)
                    ++count;
    }
    return count;
}

size_t mergeable(const Module& air) {
    size_t count = 0;
    for (const auto& function : air.functions) {
        if (function.is_extern)
            continue;
        for (const auto& block : function.blocks) {
            if (block.end.kind != Kind::If || block.end.first == block.end.second)
                continue;
            Alpha alpha{function, nullptr};
            if (alpha.subtree(block.end.first, block.end.second))
                ++count;
        }
    }
    return count;
}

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
    Signatures signatures;
    for (const auto& function : candidate.functions)
        signatures[function.name] = {function.params.size(), function.result};
    for (auto& function : candidate.functions) {
        if (function.is_extern) continue; // signature only — nothing to transform
        if (function.blocks.empty())
            throw std::logic_error("verified AIR function has no body");
        std::set<string> escaped;
        if ((allowance.convert_select && !if_select(function, report, meter)) ||
            !transform(function, 0, {}, meter, report) ||
            (!allowance.no_cut && !cut_elim(function, report, meter)) ||
            (!allowance.no_trap && !reduce_constant_ifs(function, report, meter)) ||
            !devirt(report, signatures, function, 0, {}, escaped, meter) ||
            !remove_dead(function, 0, meter, report) ||
            (!allowance.no_sched && !late_schedule(function, meter, report)) ||
            (!allowance.no_tree && !tree_rewrite(function, report, meter)))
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
                     report.reassociated || report.forwarded || report.beta ||
                     report.joinparams || report.deadjoins || report.scheduled ||
                     report.branches || report.traps || report.merged ||
                     report.factored || report.strength || report.ifselects;
    if (report.changed)
        air = std::move(candidate);
    return report;
}
} // namespace air4
