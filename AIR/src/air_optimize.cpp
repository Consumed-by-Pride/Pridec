#include "optimize.hpp"
#include <algorithm>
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
        } else if (op == "call" || op == "calli") {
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
        } else if (op == "call" || op == "calli") {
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
            binding.op != "fnptr")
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
    Signatures signatures;
    for (const auto& function : candidate.functions)
        signatures[function.name] = {function.params.size(), function.result};
    for (auto& function : candidate.functions) {
        if (function.is_extern) continue; // signature only — nothing to transform
        if (function.blocks.empty())
            throw std::logic_error("verified AIR function has no body");
        std::set<string> escaped;
        if (!transform(function, 0, {}, meter, report) ||
            !devirt(report, signatures, function, 0, {}, escaped, meter) ||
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
                     report.reassociated || report.forwarded;
    if (report.changed)
        air = std::move(candidate);
    return report;
}
} // namespace air4
