#include "optimize.hpp"
#include "facts.hpp"
#include <algorithm>
#include <charconv>
#include <map>
#include <optional>
#include <set>
#include <limits>
#include <tuple>

namespace air4 {
namespace {
bool literal(const Value& v) { return !v.text.starts_with('%'); }
bool pure(const string& op) {
    // `gptr` and `asm` stay out: gptr is a one-operand constant that
    // simplify() never folds anyway, and asm is an opaque barrier.
    // `addr` is in: pointer arithmetic reads no memory, traps on nothing and
    // returns the same pointer for the same base and offset, so two identical
    // address computations are one value and an unused one may disappear
    // (C6 — the emitter spells `p.x * p.x` with two `addr`s and two loads).
    // `select` is in for C13: it chooses between two already-computed values, so
    // it reads nothing, writes nothing and traps on nothing.
    return op == "add" || op == "sub" || op == "mul" || op == "eq" || op == "ult" || op == "slt" ||
           op == "and" || op == "or" || op == "xor" || op == "shl" || op == "sar" ||
           op == "shr" || op == "addr" || op == "select";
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
// Rewrites uses of `name` after instruction `after` in this block (including
// the terminator). `replaced` receives how many uses actually changed — a
// caller that keeps a definition alive must not claim progress when the
// rewrite found nothing to do.
bool replace_uses(Block& b, size_t after, const string& name, const Value& with,
                  Meter& meter, size_t* replaced = nullptr) {
    auto substitute = [&](Value& v) -> bool {
        if (!meter.charge())
            return false;
        if (v.text != name)
            return true;
        v = with;
        if (replaced)
            ++*replaced;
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
// C14: a call to a function whose whole body is one total, effect-free
// binding (or nothing at all) costs more than the body it wraps. `sq(xs[i])`
// stays `call @sq` once per iteration; hand-inlined, the same loop is a
// `mul` in place. The pass below replaces such a call with the callee's body
// at the call site — the callee itself stays in the module, so `pub`
// symbols keep their address and ABI, and nothing here removes a definition.
//
// It is size-safe by construction, which is what lets it run by default: the
// call binding leaves and at most one binding arrives, so a file can only
// stay the same size or shrink. A callee with a larger body would need the
// gate's permission to grow (see C13); the corpus advertised 545 call sites
// into empty bodies and 241 into one-binding bodies, and 703 into a
// four-block helper that this pass deliberately leaves alone.
struct Tiny {
    bool ok = false;
    bool returns_param = false; // `ret <param k>` — the call becomes its argument
    size_t param = 0;
    bool returns_local = false; // `ret <the one binding>` — the binding moves here
    bool returns_literal = false; // `ret <literal>` — the call becomes a constant
    string literal;
};
// The callee's body must be single-block, end in `ret`, hold at most one
// binding, and that binding must be total, deterministic and effect-free:
// a pure primitive or a conversion. A load, store, stack, addr-of-global,
// asm, trap or call in the body disqualifies the callee, so the copy can
// neither reorder an effect nor multiply a trap.
Tiny tiny(const Function& callee) {
    Tiny t;
    if (callee.is_extern || callee.variadic)
        return t;
    if (callee.blocks.size() != 1)
        return t;
    const Block& b = callee.blocks[0];
    if (!b.params.empty() || b.end.kind != Kind::Return)
        return t;
    if (callee.params.size() > 4 || b.bindings.size() > 1)
        return t;
    if (!b.bindings.empty()) {
        const Binding& only = b.bindings[0];
        if (only.op.starts_with('@') || only.op == "asm")
            return t;
        if (!pure(only.op) && !conversion_op(only.op))
            return t;
        if (!only.extras.empty() || b.end.value.text != only.name)
            return t;
        t.returns_local = true;
        t.ok = true;
        return t;
    }
    const string& value = b.end.value.text;
    if (value.starts_with('%')) {
        for (size_t i = 0; i < callee.params.size(); ++i)
            if (callee.params[i].name == value && callee.params[i].width == callee.result) {
                t.returns_param = true;
                t.param = i;
                t.ok = true;
                return t;
            }
        return t; // a name that is not a parameter is not a value we can copy
    }
    if (value.find('.') != string::npos)
        return t; // a decimal literal carries no width we could re-attach
    t.returns_literal = true;
    t.literal = value;
    t.ok = true;
    return t;
}
// Rewrites every use of `name` in the function — the definition it replaces
// is at the call site, so it dominated every use already. The meter bounds
// the scan; running out is a budget event, not a failure.
bool substitute_all(Function& f, const string& name, const Value& with, Meter& meter) {
    for (auto& b : f.blocks) {
        for (auto& inst : b.bindings)
            for (auto& arg : inst.args) {
                if (!meter.charge())
                    return false;
                if (arg.text == name)
                    arg = with;
            }
        if (!meter.charge())
            return false;
        if (b.end.value.text == name)
            b.end.value = with;
        for (auto& edge : b.end.edges)
            for (auto& arg : edge.args) {
                if (!meter.charge())
                    return false;
                if (arg.text == name)
                    arg = with;
            }
    }
    return true;
}
// A conversion's operand width is not part of the binding annotation and
// LAIR's printer has nowhere to put it: `sext 7 : i64` re-reads as i64 -> i64
// and fails verification (the same hole `conversion_operand_use` guards for
// the fold pass). A name carries its width through its own definition, so
// only a literal is unsafe.
bool conversion_reads(const Function& f, const string& name) {
    for (const auto& b : f.blocks)
        for (const auto& inst : b.bindings)
            if (conversion_op(inst.op))
                for (const auto& arg : inst.args)
                    if (arg.text == name)
                        return true;
    return false;
}
// Replaces `%r = call @tiny(args)` with the callee's body specialised to
// `args`. Every argument must already have its parameter's width: LAIR
// literals take the width from the operand position, so copying a narrower
// value into the body would produce a module the verifier rejects.
bool inline_calls(Function& f, const Module& module, Meter& meter, OptimizeReport& report) {
    std::map<string, unsigned> widths;
    for (const auto& p : f.params)
        widths[p.name] = p.width;
    for (const auto& b : f.blocks) {
        for (const auto& p : b.params)
            widths[p.name] = p.width;
        for (const auto& inst : b.bindings) {
            if (!inst.extras.empty())
                continue; // an asm binding's extras are not single values here
            widths[inst.name] = inst.result();
        }
    }
    size_t serial = 0;
    for (size_t bi = 0; bi < f.blocks.size(); ++bi) {
        auto& b = f.blocks[bi];
        size_t ii = 0;
        while (ii < b.bindings.size()) {
            if (!meter.charge())
                return false;
            if (!b.bindings[ii].op.starts_with('@')) {
                ++ii;
                continue;
            }
            const string callee_name = b.bindings[ii].op;
            const Function* callee = nullptr;
            for (const auto& g : module.functions)
                if (g.name == callee_name) {
                    callee = &g;
                    break;
                }
            if (!callee || callee == &f) {
                ++ii;
                continue;
            }
            const Tiny t = tiny(*callee);
            const vector<Value> args = b.bindings[ii].args;
            bool typed = t.ok && args.size() == callee->params.size() &&
                         b.bindings[ii].width == callee->result;
            for (size_t k = 0; typed && k < args.size(); ++k) {
                const unsigned want = callee->params[k].width;
                if (!args[k].text.starts_with('%')) {
                    const unsigned got = args[k].width ? args[k].width : want;
                    typed = got == want;
                } else {
                    auto it = widths.find(args[k].text);
                    typed = it != widths.end() && it->second == want;
                }
            }
            if (!typed) {
                ++ii;
                continue;
            }
            const string result_name = b.bindings[ii].name;
            Value with;
            std::optional<Binding> body;
            if (t.returns_local) {
                body = callee->blocks[0].bindings[0];
                string fresh = "%air4_inl_" + std::to_string(serial++);
                while (widths.count(fresh))
                    fresh = "%air4_inl_" + std::to_string(serial++);
                body->name = fresh;
                for (auto& arg : body->args) {
                    if (!arg.text.starts_with('%'))
                        continue;
                    for (size_t k = 0; k < callee->params.size(); ++k)
                        if (callee->params[k].name == arg.text) {
                            arg = args[k];
                            if (arg.width == 0 && !arg.text.starts_with('%'))
                                arg.width = callee->params[k].width;
                        }
                }
                with.text = fresh;
                with.at = body->at;
                with.width = body->result();
            } else if (t.returns_param) {
                with = args[t.param];
                if (with.width == 0 && !with.text.starts_with('%'))
                    with.width = callee->params[t.param].width;
            } else {
                with.text = t.literal;
                with.at = callee->blocks[0].end.value.at;
                with.width = callee->result;
            }
            // Neither a copied conversion nor a substituted literal may put a
            // literal where a conversion reads it — the printed module would
            // not read back. The call stays and the module is unchanged.
            if (body && conversion_op(body->op) && !args[0].text.starts_with('%')) {
                ++ii;
                continue;
            }
            if (!with.text.starts_with('%') && conversion_reads(f, result_name)) {
                ++ii;
                continue;
            }
            if (body) {
                widths[with.text] = body->result();
                b.bindings.insert(b.bindings.begin() + static_cast<long>(ii), std::move(*body));
                b.bindings.erase(b.bindings.begin() + static_cast<long>(ii) + 1);
            } else {
                b.bindings.erase(b.bindings.begin() + static_cast<long>(ii));
            }
            if (!substitute_all(f, result_name, with, meter))
                return false;
            ++report.inlined;
            ++ii;
        }
    }
    return true;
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
    if (inst.op == "select") {
        // C13: two alternatives that spell the same value make the condition
        // irrelevant, and a literal condition picks its side outright. Both are
        // substitutions of an existing value, not new arithmetic.
        const auto& condition = inst.args.at(0);
        const auto& when_true = inst.args.at(1);
        const auto& when_false = inst.args.at(2);
        if (!meter.charge(2))
            return {};
        if (when_true.text == when_false.text)
            return Candidate{when_true, false};
        if (literal(condition)) {
            Value chosen = bits(condition.text) ? when_true : when_false;
            if (literal(chosen) && !chosen.width)
                chosen.width = inst.width;
            return Candidate{std::move(chosen), false};
        }
        return {};
    }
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
        uint64_t result = 0;
        // Only the wrapping arithmetic needs the width mask. eq and ult
        // produce a bit, and a pointer-typed comparison lowers with the
        // pointer sentinel width, which mask() rejects by design.
        if (inst.op == "add")
            result = (a + b) & mask(width);
        else if (inst.op == "sub")
            result = (a - b) & mask(width);
        else if (inst.op == "mul")
            result = (a * b) & mask(width);
        else if (inst.op == "eq")
            result = a == b;
        else if (inst.op == "slt") {
            if (width < 1 || width > 64)
                return {};
            result = signed_value(a, width) < signed_value(b, width) ? 1 : 0;
        } else if (inst.op == "and")
            result = a & b;
        else if (inst.op == "or")
            result = a | b;
        else if (inst.op == "xor")
            result = a ^ b;
        else if (inst.op == "shl") {
            if (width < 1 || width > 64)
                return {};
            result = b >= width ? 0 : (a << b) & mask(width);
        } else if (inst.op == "shr") {
            if (width < 1 || width > 64)
                return {};
            result = b >= width ? 0 : (a & mask(width)) >> b;
        } else if (inst.op == "sar") {
            if (width < 1 || width > 64)
                return {};
            result = b >= width
                         ? (signed_value(a, width) < 0 ? mask(width) : 0)
                         : (uint64_t)(signed_value(a, width) >> b) & mask(width);
        } else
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
    } else if (inst.op == "and") {
        if (zero(left) || zero(right))
            return Candidate{constant(inst, 0), false};
        if (left.text == right.text)
            return Candidate{left, false};
        if (width >= 1 && width <= 64) {
            if (literal(right) && bits(right.text) == mask(width))
                return Candidate{left, false};
            if (literal(left) && bits(left.text) == mask(width))
                return Candidate{right, false};
        }
    } else if (inst.op == "or") {
        if (zero(right))
            return Candidate{left, false};
        if (zero(left))
            return Candidate{right, false};
        if (left.text == right.text)
            return Candidate{left, false};
    } else if (inst.op == "xor") {
        if (zero(right))
            return Candidate{left, false};
        if (zero(left))
            return Candidate{right, false};
        if (!literal(left) && !literal(right) && left.text == right.text)
            return Candidate{constant(inst, 0), false};
    } else if (inst.op == "shl" || inst.op == "sar" || inst.op == "shr") {
        if (zero(right))
            return Candidate{left, false};
        if (zero(left))
            return Candidate{constant(inst, 0), false};
    } else if ((inst.op == "eq" || inst.op == "ult" || inst.op == "slt") &&
               !literal(left) && !literal(right) && left.text == right.text) {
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
    string third; // C4: the addr scale; empty for every other operation
    unsigned width;
    auto operator<=>(const Expression&) const = default;
};
Expression expression_key(const Binding& inst) {
    string left = inst.args[0].text, right = inst.args[1].text;
    if ((inst.op == "add" || inst.op == "mul" || inst.op == "eq" ||
         inst.op == "and" || inst.op == "or" || inst.op == "xor") && right < left)
        std::swap(left, right);
    // A scaled address keeps its scale, so `addr p, i, 8` and `addr p, i, 4`
    // are different expressions and two identical ones still meet here.
    string third = inst.args.size() > 2 ? inst.args[2].text : string();
    return {inst.op, std::move(left), std::move(right), std::move(third), inst.width};
}
bool pure_expression(const Binding& inst) {
    return !inst.op.starts_with('@') && pure(inst.op) &&
           (inst.args.size() == 2 ||
            (inst.args.size() == 3 && (inst.op == "addr" || inst.op == "select")));
}
// C4: every indexed access pays a scaling multiply. `xs[i]` lowers to
// `mul i, 8` + `addr base, product`, so a loop with a runtime index spends one
// instruction per access on arithmetic the address itself can carry. The
// scaled form `addr base, i, 8` says the same thing in one operation and one
// address computation.
//
// This is a rewrite of operands, not a new value: the `addr` keeps its name and
// position, and the multiply loses one use — dead-result cleanup takes it when
// this was the last, while a multiply with another user simply stays (the
// address is no worse off for it). Only a 64-bit product folds: below 64 the
// multiply truncates, and the scaled form computes `index*scale` in the index's
// own width, so a narrow multiply would change the address of a large index.
// The scale is a literal element size, which is what makes the new form
// cheaper than the multiply it replaces.
bool scale_addresses(Function& f, Meter& meter, OptimizeReport& report) {
    // One SSA name has one definition in a function, so one map serves every
    // block: the e-graph merges the identical multiplies of an expression and
    // leaves its users in whichever blocks use them, so the product an access
    // scales by is often defined in a dominating block, not beside it.
    std::map<std::string, const Binding*> products;
    for (const auto& b : f.blocks) {
        if (!meter.charge())
            return false;
        for (const auto& inst : b.bindings)
            if (!inst.name.empty() && !products.contains(inst.name))
                products.emplace(inst.name, &inst);
    }
    for (auto& b : f.blocks) {
        for (auto& inst : b.bindings) {
            if (!meter.charge())
                return false;
            if (inst.op != "addr" || inst.args.size() != 2 || literal(inst.args[1]))
                continue;
            auto found = products.find(inst.args[1].text);
            if (found == products.end())
                continue;
            const Binding& prior = *found->second;
            if (prior.op != "mul" || prior.args.size() != 2 || prior.width < 64)
                continue;
            for (size_t side = 0; side < 2; ++side) {
                const auto& constant_side = prior.args[side];
                const auto& index = prior.args[1 - side];
                if (!literal(constant_side) || literal(index))
                    continue;
                if (!meter.charge(2))
                    return false;
                long long scale = 0;
                auto text = constant_side.text;
                auto [ptr, ec] =
                    std::from_chars(text.data(), text.data() + text.size(), scale);
                if (ec != std::errc{} || ptr != text.data() + text.size() || scale < 1 ||
                    scale > 4096)
                    break;
                Value scaled = inst.args[1]; // keeps the offset's location
                scaled.text = std::to_string(scale);
                scaled.width = 0;
                inst.args = {inst.args[0], index, std::move(scaled)};
                ++report.scaled;
                break;
            }
        }
    }
    return true;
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

// ── C11: depth reduction for wrapping add/mul chains ──────────────────────
// Lowering spells `a + b + c + d` left-deep, so the dependency depth of a flat
// sum grows with its term count even though the arithmetic is one sum. LAIR
// integer add/mul wrap modulo 2^width, so associativity and commutativity are
// exact and every tree shape computes the same bits; only the critical path
// changes.
//
// The per-block e-graph below cannot do this on its own: its associativity
// rules derive NEW enodes and unite them with existing classes, but extraction
// only substitutes name-for-name among existing bindings, params and literals.
// A balanced shape no binding spells is therefore unreachable — the recorded
// reason exp16/exp23 saw no movement. This pass materialises it.
//
// Narrow on purpose: one block, one opcode and width, every intermediate used
// exactly once (by the next link) and nowhere outside the block, at least four
// terms, and only when the balanced tree is strictly shallower. Leaves keep
// their left-to-right order, the root keeps its name and location, the
// intermediates are renamed in place, and the links the rewrite strands are
// ordinary unused pure results, so dead-result cleanup removes them.
bool chain_link(const Binding& inst) {
    return (inst.op == "add" || inst.op == "mul") && inst.args.size() == 2 &&
           !is_float_width(inst.width) && inst.width >= 1 && inst.width <= 64;
}

// Depth in bindings of the balanced tree over `n` terms: ceil(log2 n).
size_t balanced_depth(size_t n) {
    size_t depth = 0;
    while (n > 1) {
        n = (n + 1) / 2;
        ++depth;
    }
    return depth;
}

// Uses of `name` at or after `after` in this block, including the block's own
// terminator and edges. Returns false only when the meter fails.
bool count_uses(const Block& b, size_t after, const string& name, size_t& count,
                Meter& meter) {
    count = 0;
    for (size_t i = after; i < b.bindings.size(); ++i)
        for (const auto& arg : b.bindings[i].args) {
            if (!meter.charge())
                return false;
            if (arg.text == name)
                ++count;
        }
    if (b.end.value.text == name)
        ++count;
    for (const auto& edge : b.end.edges)
        for (const auto& arg : edge.args) {
            if (!meter.charge())
                return false;
            if (arg.text == name)
                ++count;
        }
    return true;
}

bool rebalance_chain(Function& f, size_t index, Meter& meter, OptimizeReport& report) {
    Block& b = f.blocks[index];
    if (b.bindings.size() < 4)
        return true;
    for (size_t root = 0; root < b.bindings.size(); ++root) {
        if (!meter.charge())
            return false;
        if (!chain_link(b.bindings[root]))
            continue;
        const Binding head = b.bindings[root];
        std::map<string, size_t> defs;
        for (size_t i = 0; i < root; ++i)
            defs.emplace(b.bindings[i].name, i);
        if (!defs.contains(head.args[0].text) && !defs.contains(head.args[1].text))
            continue; // nothing of this block to flatten
        vector<size_t> links;
        vector<Value> terms;
        bool complete = true;
        // Returns the dependency depth of `v` in bindings (0 for a leaf, which
        // is also pushed to `terms`) so the caller compares DEPTH, not the
        // number of links: a balanced tree of n terms is n-1 bindings but only
        // ceil(log2 n) deep, and comparing counts would rewrite it forever.
        auto walk = [&](auto&& self, const Value& v) -> size_t {
            if (!meter.charge()) {
                complete = false;
                return 0;
            }
            auto found = defs.find(v.text);
            if (found != defs.end()) {
                const Binding& inst = b.bindings[found->second];
                if (chain_link(inst) && inst.op == head.op && inst.width == head.width) {
                    size_t count = 0;
                    if (!count_uses(b, found->second + 1, inst.name, count, meter)) {
                        complete = false;
                        return 0;
                    }
                    if (count == 1 && !used_outside(f, index, inst.name, meter) &&
                        !meter.exhausted()) {
                        links.push_back(found->second);
                        const size_t left = self(self, inst.args[0]);
                        const size_t right = self(self, inst.args[1]);
                        return 1 + std::max(left, right);
                    }
                    if (meter.exhausted()) {
                        complete = false;
                        return 0;
                    }
                }
            }
            terms.push_back(v);
            return 0;
        };
        const size_t depth = 1 + std::max(walk(walk, head.args[0]), walk(walk, head.args[1]));
        if (meter.exhausted())
            return false;
        if (!complete || links.empty() || terms.size() < 4)
            continue;
        // Only when the balanced tree is strictly shallower than today's
        // shape: that keeps the rewrite a one-shot improvement, so re-running
        // the optimizer cannot churn between equally deep spellings.
        if (depth <= balanced_depth(terms.size()))
            continue;
        for (const auto& term : terms)
            if (term.width != 0 && term.text.starts_with('%'))
                return true; // a width-annotated use keeps its own spelling
        // The links being replaced are about to become dead, so their names are
        // the free pool for the tree's interior nodes; the root keeps its own.
        vector<string> spare;
        spare.reserve(links.size());
        for (size_t link : links)
            spare.push_back(b.bindings[link].name);
        vector<Binding> fresh;
        fresh.reserve(terms.size() - 1);
        size_t spare_next = 0;
        auto build = [&](auto&& self, size_t lo, size_t hi) -> Value {
            if (hi - lo == 1)
                return terms[lo];
            const size_t mid = lo + (hi - lo) / 2;
            Value left = self(self, lo, mid);
            Value right = self(self, mid, hi);
            const bool is_root = lo == 0 && hi == terms.size();
            Binding node{head.at, is_root ? head.name : spare.at(spare_next++), head.op,
                         {std::move(left), std::move(right)}, head.width, {}};
            const string name = node.name;
            fresh.push_back(std::move(node));
            Value out;
            out.at = head.at;
            out.text = name;
            return out;
        };
        build(build, 0, terms.size());
        if (fresh.size() != terms.size() - 1 || spare_next > spare.size())
            return true; // defensive: leave the chain alone rather than emit a hole
        vector<Binding> kept;
        kept.reserve(b.bindings.size() - links.size());
        for (size_t i = 0; i < b.bindings.size(); ++i) {
            if (i == root)
                for (auto& node : fresh)
                    kept.push_back(std::move(node));
            if (i == root || std::ranges::find(links, i) != links.end())
                continue;
            kept.push_back(b.bindings[i]);
        }
        b.bindings = std::move(kept);
        ++report.reassociated;
        return true; // one chain per block per round; the loop comes back
    }
    return true;
}

// ── C10: loop-invariant code motion ────────────────────────────────────────
// exp15's `k*k` sits in a loop body and is recomputed per iteration for a value
// that cannot change. Size-based gates cannot see this — the code has the same
// bindings before and after, only their BLOCK changes — so this pass is judged
// by placement (AIR/tests/optimize.cpp measures the block a binding lands in,
// not the count).
//
// Shape: a natural loop is a header `H` with a back edge from a block H
// dominates; the loop body is H plus everything that reaches a back-edge source
// without passing H. The pass needs a unique PREHEADER — the only predecessor
// of H from outside the loop — and appends the hoisted bindings there: it
// dominates H, hence every use inside the loop and every use after it.
//
// Only total, side-effect-free primitives move: `pure()` (add/sub/mul,
// comparisons, bitwise, shifts), all integer and all trapping-free, so
// speculating one on a path where the loop body runs zero times is harmless.
// Division and modulo trap, loads read memory, `gptr`/`asm`/calls are not pure,
// and conversions stay put because a folded constant cannot carry a
// conversion's input width (see conversion_operand_use) — each is its own
// question, not this pass's. Float arithmetic is outside `pure()` too, so no
// rounding question arises.
bool dominates(const vector<size_t>& idom, size_t a, size_t b) {
    for (;;) {
        if (a == b)
            return true;
        if (b == 0)
            return false;
        b = idom[b];
    }
}

bool hoist_invariants(Function& f, Meter& meter, OptimizeReport& report) {
    if (f.blocks.size() < 3)
        return true;
    Flow flow(f);
    if (!meter.charge(flow.order.size() + f.blocks.size() + 1))
        return false;
    // Immediate dominators from the tree: a child's idom is its tree parent.
    const vector<vector<size_t>> children = flow.dominator_tree();
    vector<size_t> idom(f.blocks.size(), 0);
    {
        vector<size_t> stack{0};
        while (!stack.empty()) {
            const size_t block = stack.back();
            stack.pop_back();
            if (!meter.charge())
                return false;
            for (size_t child : children[block]) {
                idom[child] = block;
                stack.push_back(child);
            }
        }
    }
    vector<bool> reachable(f.blocks.size(), false);
    for (size_t i : flow.order)
        reachable[i] = true;
    vector<size_t> header_of;   // reused per header
    for (size_t header = 1; header < f.blocks.size(); ++header) {
        if (!reachable[header] || !meter.charge())
            continue;
        vector<bool> inside(f.blocks.size(), false);
        vector<size_t> back;
        for (size_t pred : flow.predecessors[header]) {
            if (!meter.charge())
                return false;
            if (reachable[pred] && dominates(idom, header, pred))
                back.push_back(pred);
        }
        if (back.empty())
            continue;
        // Natural loop: the header plus everything that reaches a back-edge
        // source without passing through the header.
        inside[header] = true;
        vector<size_t> work = back;
        while (!work.empty()) {
            const size_t block = work.back();
            work.pop_back();
            if (!meter.charge())
                return false;
            if (inside[block])
                continue;
            inside[block] = true;
            for (size_t pred : flow.predecessors[block])
                if (reachable[pred] && !inside[pred])
                    work.push_back(pred);
        }
        // Unique preheader, or nothing moves.
        size_t preheader = f.blocks.size();
        size_t outside = 0;
        for (size_t pred : flow.predecessors[header]) {
            if (!meter.charge())
                return false;
            if (!reachable[pred] || inside[pred])
                continue;
            ++outside;
            preheader = pred;
        }
        if (outside != 1)
            continue;
        std::set<string> invariant;
        for (const auto& p : f.params)
            invariant.insert(p.name);
        for (size_t i = 0; i < f.blocks.size(); ++i)
            if (!inside[i]) {
                for (const auto& p : f.blocks[i].params)
                    invariant.insert(p.name);
                for (const auto& inst : f.blocks[i].bindings)
                    invariant.insert(inst.name);
            }
        // RPO order means a binding is visited after everything it reads, so a
        // value hoisted a moment ago is already in `invariant` for its users.
        vector<Binding> moved;
        std::set<string> moved_names;
        for (size_t index : flow.order) {
            if (!inside[index])
                continue;
            for (const auto& inst : f.blocks[index].bindings) {
                if (!meter.charge())
                    return false;
                if (inst.name.empty() || !pure(inst.op) || inst.args.size() != 2)
                    continue;
                bool all_invariant = true;
                for (const auto& arg : inst.args) {
                    if (literal(arg))
                        continue;
                    if (!invariant.contains(arg.text)) {
                        all_invariant = false;
                        break;
                    }
                }
                if (!all_invariant)
                    continue;
                invariant.insert(inst.name);
                moved_names.insert(inst.name);
                moved.push_back(inst);
                ++report.hoisted;
            }
        }
        if (moved.empty())
            continue;
        for (size_t i = 0; i < f.blocks.size(); ++i) {
            if (!inside[i])
                continue;
            auto& bindings = f.blocks[i].bindings;
            bindings.erase(std::remove_if(bindings.begin(), bindings.end(),
                                          [&](const Binding& inst) {
                                              return moved_names.contains(inst.name);
                                          }),
                           bindings.end());
        }
        auto& pre = f.blocks[preheader].bindings;
        pre.insert(pre.end(), moved.begin(), moved.end());
        return true; // one loop per call; the driver loop comes back
    }
    return true;
}

// ── C17: dual-accumulator reduction splitting ──────────────────────────────

std::optional<size_t> block_named(const Function& f, const std::string& label) {
    for (size_t i = 0; i < f.blocks.size(); ++i)
        if (f.blocks[i].label == label)
            return i;
    return std::nullopt;
}

// A renamed copy of a loop body: the counter becomes `ind_text`, the
// accumulator becomes `acc_text`, and every name the body defines is fresh, so
// the copy can sit beside the original. Order is preserved, so each copy's
// uses still follow their definitions.
vector<Binding> copy_loop_body(const Block& body, const std::string& ind,
                               const std::string& ind_text, const std::string& acc,
                               const std::string& acc_text, const std::string& suffix,
                               std::set<std::string>& used) {
    vector<Binding> out;
    out.reserve(body.bindings.size());
    std::map<std::string, std::string> rename;
    for (const auto& inst : body.bindings) {
        Binding copy = inst;
        if (!inst.name.empty()) {
            std::string fresh = inst.name + suffix;
            while (used.contains(fresh))
                fresh += 'x';
            used.insert(fresh);
            rename[inst.name] = fresh;
            copy.name = fresh;
        }
        for (auto& arg : copy.args) {
            if (literal(arg))
                continue;
            if (arg.text == ind) {
                arg.text = ind_text;
                continue;
            }
            if (arg.text == acc) {
                arg.text = acc_text;
                continue;
            }
            auto found = rename.find(arg.text);
            if (found != rename.end())
                arg.text = found->second;
        }
        out.push_back(std::move(copy));
    }
    return out;
}

// C17 — dual-accumulator reduction splitting (unroll by two, one accumulator
// per copy).
//
// A loop carried by exactly (acc, i), whose body folds one element into `acc`
// with a wrapping associative op and steps `i` by one, has a recurrence as
// long as its trip count: every element waits for the previous fold. Giving
// the even and odd elements their OWN accumulators halves that chain — the two
// folds are independent — and the two chains meet once, after the loop, in one
// combine. That latency, not the step count, is what this pass buys, which is
// why it is the one pass here that deliberately spends bindings: one body copy,
// one mid-loop test, one combine. The owner asked for exactly this trade in
// C17 ("the real thing: dual-accumulate").
//
// Accepted shape — every part checked, nothing assumed:
//   ^H(%acc, %i):                 exactly two parameters
//     %cond = slt|ult %i, X       the test reads the counter first
//     br %cond, ^B(), ^E(...)     one edge folds, the other leaves the loop
//   ^B():                         no parameters, single block, ends in a jump
//     ...                         only pure ops and loads: a store, call, asm,
//                                 atomic, stack or trap would run twice
//     %acc_next = add|mul %acc, %x   the fold is the only reader of %acc
//     %i_next = add %i, 1            step one
//     jump ^H(%acc_next, %i_next)
//   ^E(...):                      every argument is %acc or %i
//   and ^H has exactly one predecessor from outside the loop (the preheader).
//
// Output, with %accB started at the fold's identity (0 for add, 1 for mul):
//   ^H(%acc, %i, %accB): %cond = slt|ult %i, X
//     br %cond, ^B, ^combine(%acc, %accB, %i)
//   ^B:  <original element over %i>  %i_next becomes %i + 1 and names the
//        second element; %mid = slt|ult %i+1, X
//        br %mid, ^second, ^combine(%acc_next, %accB, %i+1)
//   ^second: <renamed copy over %i+1> %accB2 = fold %accB, %x'
//        %i2 = add %i, 2 ... jump ^H(%acc_next, %i2, %accB2)
//   ^combine(%a, %b, %f): %s = fold %a, %b ... jump ^E(<combined args>)
//
// Both exits carry (even folds, odd folds, counter) and the test is the
// original one, so no counter value can wrap past the exit the loop used to
// take; add and mul commute and associate modulo 2^width, so the split value
// equals the sequential one at every trip count, zero and one included.
bool split_reduction(Function& f, Meter& meter, OptimizeReport& report) {
    if (f.blocks.size() < 3)
        return true;
    Flow flow(f);
    if (!meter.charge(flow.order.size() + f.blocks.size() + 1))
        return false;
    std::set<std::string> used;
    for (const auto& p : f.params)
        used.insert(p.name);
    for (const auto& b : f.blocks) {
        for (const auto& p : b.params)
            used.insert(p.name);
        for (const auto& i : b.bindings)
            used.insert(i.name);
    }
    for (size_t header = 0; header < f.blocks.size(); ++header) {
        if (!meter.charge())
            return false;
        const Block& H = f.blocks[header];
        if (H.params.size() != 2 || H.end.kind != Kind::Branch || H.end.edges.size() != 2)
            continue;
        if (literal(H.end.value))
            continue;
        std::optional<size_t> cond_at;
        for (size_t i = 0; i < H.bindings.size(); ++i)
            if (H.bindings[i].name == H.end.value.text)
                cond_at = i;
        if (!cond_at)
            continue;
        const Binding cond = H.bindings[*cond_at];
        if ((cond.op != "slt" && cond.op != "ult") || cond.args.size() != 2 ||
            literal(cond.args[0]))
            continue;
        // The counter is whichever parameter the test reads first.
        std::optional<size_t> ind_idx;
        for (size_t p = 0; p < H.params.size(); ++p)
            if (H.params[p].name == cond.args[0].text)
                ind_idx = p;
        if (!ind_idx)
            continue;
        const size_t acc_idx = 1 - *ind_idx;
        const Param acc = H.params[acc_idx];
        const Param ind = H.params[*ind_idx];
        if (!literal(cond.args[1]) &&
            (cond.args[1].text == acc.name || cond.args[1].text == ind.name))
            continue;
        // One edge folds back into the header, the other leaves the loop.
        std::optional<size_t> body;
        size_t body_edge = 2;
        for (size_t e = 0; e < 2; ++e) {
            auto t = block_named(f, H.end.edges[e].label);
            if (!t || *t == header)
                continue;
            const Block& T = f.blocks[*t];
            if (T.params.empty() && T.end.kind == Kind::Jump && T.end.edges.size() == 1 &&
                T.end.edges[0].label == H.label) {
                body = *t;
                body_edge = e;
            }
        }
        if (!body || body_edge == 2)
            continue;
        const size_t exit_edge = 1 - body_edge;
        // Exactly one way into the loop from outside it.
        size_t outside = 0;
        for (size_t pred : flow.predecessors[header])
            if (pred != *body)
                ++outside;
        if (outside != 1)
            continue;
        const Block& B = f.blocks[*body];
        if (B.end.kind != Kind::Jump || B.end.edges.size() != 1 ||
            B.end.edges[0].args.size() != 2)
            continue;
        // The loop leaves through one block whose only way in is this header
        // (threading has usually merged the exit shell into the join that holds
        // the loop's results). That block either takes the values as arguments
        // or — since LAIR names are visible to dominated blocks — reads them by
        // name, which the combine has to replace; every other block must not
        // mention them at all, because a mention after the loop would adopt one
        // accumulator instead of the combined value.
        const std::string exit_label = H.end.edges[exit_edge].label;
        auto exit_at = block_named(f, exit_label);
        if (!exit_at || *exit_at == header || *exit_at == *body)
            continue;
        {
            const auto& preds = flow.predecessors[*exit_at];
            if (preds.size() != 1 || preds[0] != header)
                continue;
        }
        bool mention = false;
        for (size_t i = 0; i < f.blocks.size(); ++i) {
            if (i == header || i == *body || i == *exit_at)
                continue;
            const Block& other = f.blocks[i];
            for (const auto& inst : other.bindings)
                for (const auto& arg : inst.args)
                    if (arg.text == acc.name || arg.text == ind.name)
                        mention = true;
            for (const auto& edge : other.end.edges)
                for (const auto& arg : edge.args)
                    if (arg.text == acc.name || arg.text == ind.name)
                        mention = true;
            if (!literal(other.end.value) &&
                (other.end.value.text == acc.name || other.end.value.text == ind.name))
                mention = true;
        }
        if (mention)
            continue;
        const vector<Value> exit_args = H.end.edges[exit_edge].args;
        {
            bool exit_plain = true;
            for (const auto& arg : exit_args)
                if (arg.text != acc.name && arg.text != ind.name)
                    exit_plain = false;
            if (!exit_plain)
                continue;
        }
        const std::string acc_next = B.end.edges[0].args[acc_idx].text;
        const std::string ind_next = B.end.edges[0].args[*ind_idx].text;
        if (!acc_next.starts_with('%') || !ind_next.starts_with('%'))
            continue;
        std::optional<size_t> fold_at, step_at;
        bool body_safe = true;
        for (size_t i = 0; i < B.bindings.size(); ++i) {
            const Binding& inst = B.bindings[i];
            // Running the body twice must not double an effect.
            if (!pure(inst.op) && inst.op != "load")
                body_safe = false;
            if (inst.name == acc_next)
                fold_at = i;
            if (inst.name == ind_next)
                step_at = i;
        }
        if (!body_safe || !fold_at || !step_at)
            continue;
        const Binding fold = B.bindings[*fold_at];
        const Binding step = B.bindings[*step_at];
        if ((fold.op != "add" && fold.op != "mul") || fold.args.size() != 2)
            continue;
        // %acc is read by the fold and by nothing else in the body.
        size_t acc_uses = 0;
        for (const auto& inst : B.bindings)
            for (const auto& arg : inst.args)
                if (arg.text == acc.name)
                    ++acc_uses;
        if (acc_uses != 1 || (fold.args[0].text != acc.name && fold.args[1].text != acc.name))
            continue;
        if (step.op != "add" || step.args.size() != 2)
            continue;
        const Value* one = nullptr;
        if (step.args[0].text == ind.name && literal(step.args[1]))
            one = &step.args[1];
        else if (step.args[1].text == ind.name && literal(step.args[0]))
            one = &step.args[0];
        if (one == nullptr || bits(one->text) != 1)
            continue;
        auto mint = [&](std::string base) {
            while (used.contains(base))
                base += 'x';
            used.insert(base);
            return base;
        };
        const std::string comb_l = mint(H.label + ".combine");
        const std::string second_l = mint(H.label + ".second");
        const std::string accB = mint(acc.name + ".b");
        const std::string join = mint(ind.name + ".1");   // %i + 1
        const std::string step2 = mint(ind.name + ".2");  // %i + 2
        const std::string foldB = mint(acc.name + ".b2"); // the odd folds
        const std::string comb = mint(acc.name + ".sum"); // the split value
        // Value names must start with '%': H.label starts with '^', so the
        // test's name is minted from the counter instead.
        const std::string midc = mint(ind.name + ".mid");  // is a pair left?
        const std::string ca = mint(acc.name + ".a");
        const std::string cb = mint(acc.name + ".c");
        const std::string cf = mint(ind.name + ".f");
        const Location at = H.at;
        const vector<Binding> original = B.bindings;
        // 1. The header takes the second accumulator, appended so the existing
        //    edges keep their argument order.
        f.blocks[header].params.push_back(Param{accB, acc.width});
        // 2. The first copy is the original body: its fold already feeds the
        //    even accumulator. Its step binding is renamed to the second
        //    element's index, and the mid-loop test decides whether the pair
        //    runs or the loop leaves with what it has.
        {
            auto& bindings = f.blocks[*body].bindings;
            // The second element's index is the step's own value, so when the
            // step is read by nothing but the back edge this pass replaces
            // (the common case) it is renamed instead of duplicated: same
            // binding, new role. When the body also folds the step's value
            // (`s += i + 1` is one `add` doing both), a rename would leave
            // those reads naming a value that no longer exists, so the index
            // gets its own binding there.
            size_t step_uses = 0;
            for (const auto& inst : bindings)
                for (const auto& arg : inst.args)
                    if (arg.text == step.name)
                        ++step_uses;
            if (step_uses == 0) {
                bindings[*step_at].name = join;
            } else {
                Binding index = step;
                index.name = join;
                bindings.push_back(std::move(index));
            }
            Binding mid = cond;
            mid.name = midc;
            mid.args[0] = Value{.at = at, .text = join};
            bindings.push_back(std::move(mid));
            Block& Body = f.blocks[*body];
            Body.end.kind = Kind::Branch;
            Body.end.value = Value{.at = at, .text = midc};
            Body.end.edges = {Edge{.label = second_l, .args = {}},
                              Edge{.label = comb_l,
                                   .args = {Value{.at = at, .text = acc_next},
                                            Value{.at = at, .text = accB},
                                            Value{.at = at, .text = join}}}};
            Body.end.dest.clear();
            Body.end.params.clear();
            Body.end.first = Body.end.second = 0;
            f.blocks[header].end.edges[body_edge].label = Body.label;
            f.blocks[header].end.edges[body_edge].args.clear();
            f.blocks[header].end.edges[exit_edge].label = comb_l;
            f.blocks[header].end.edges[exit_edge].args = {Value{.at = at, .text = acc.name},
                                                          Value{.at = at, .text = accB},
                                                          Value{.at = at, .text = ind.name}};
        }
        // 3. The second copy is the same element work on %i + 1, folding into
        //    the odd accumulator, then the step of two.
        {
            Block second;
            second.at = at;
            second.label = second_l;
            Block source;
            source.at = at;
            source.label = B.label;
            source.bindings = original;
            second.bindings =
                copy_loop_body(source, ind.name, join, acc.name, accB, ".b2", used);
            for (auto& inst : second.bindings)
                if (inst.op == fold.op && inst.args.size() == 2 &&
                    (inst.args[0].text == accB || inst.args[1].text == accB)) {
                    inst.name = foldB;
                    break;
                }
            Binding advance;
            advance.at = at;
            advance.name = step2;
            advance.op = "add";
            advance.args = {Value{.at = at, .text = ind.name}, Value{.at = at, .text = "2"}};
            advance.width = ind.width;
            second.bindings.push_back(std::move(advance));
            // The header's argument order is whatever the loop wrote, with the
            // second accumulator appended: place the values by index, not by
            // the order this pass happens to think in.
            second.end.kind = Kind::Jump;
            vector<Value> back(3);
            back[acc_idx] = Value{.at = at, .text = acc_next};
            back[*ind_idx] = Value{.at = at, .text = step2};
            back[2] = Value{.at = at, .text = foldB};
            second.end.edges = {Edge{.label = H.label, .args = std::move(back)}};
            f.blocks.push_back(std::move(second));
        }
        // 4. The combine: reachable from either exit, and the only place the
        //    two chains meet.
        {
            Block combine;
            combine.at = at;
            combine.label = comb_l;
            combine.params = {Param{ca, acc.width}, Param{cb, acc.width}, Param{cf, ind.width}};
            Binding sum;
            sum.at = at;
            sum.name = comb;
            sum.op = fold.op;
            sum.args = {Value{.at = at, .text = ca}, Value{.at = at, .text = cb}};
            sum.width = acc.width;
            combine.bindings.push_back(std::move(sum));
            combine.end.kind = Kind::Jump;
            Edge leave;
            leave.label = exit_label;
            for (const auto& arg : exit_args)
                leave.args.push_back(Value{.at = at, .text = arg.text == acc.name ? comb : cf});
            combine.end.edges.push_back(std::move(leave));
            f.blocks.push_back(std::move(combine));
        }
        // 4b. The exit block reads the loop's results by name: point those
        //     reads at the combine (its parameters and its sum), which the
        //     combine now dominates because it is the exit's only predecessor.
        {
            Block& E = f.blocks[*exit_at];
            auto redirect = [&](Value& v) {
                if (v.text == acc.name)
                    v.text = comb;
                else if (v.text == ind.name)
                    v.text = cf;
            };
            for (auto& inst : E.bindings)
                for (auto& arg : inst.args)
                    redirect(arg);
            for (auto& edge : E.end.edges)
                for (auto& arg : edge.args)
                    redirect(arg);
            if (!literal(E.end.value))
                redirect(E.end.value);
        }
        // 5. The preheader hands in the identity of the fold.
        const std::string identity = fold.op == "mul" ? "1" : "0";
        for (size_t pred : flow.predecessors[header]) {
            if (pred == *body)
                continue;
            for (auto& edge : f.blocks[pred].end.edges)
                if (edge.label == f.blocks[header].label)
                    edge.args.push_back(Value{.at = at, .text = identity});
        }
        ++report.split;
        return true; // one loop per call; the driver loop comes back
    }
    return true;
}

// Run 18a: CFG threading. Lowering leaves blocks whose whole body is a
// jump (a forwarding shell) and blocks with a single predecessor reached
// only by an unconditional jump. Both are rewritten away: predecessor
// edges retarget the successor with the bypassed parameters replaced by
// the incoming edge arguments, or the single predecessor absorbs the
// block's bindings and terminator. Every deleted block had exactly one
// way in, and an operand some other block mentions by name stops the
// transform, because LAIR names are visible to dominated blocks and the
// definition would disappear from under them.
bool thread_jumps(Function& f, Meter& meter, OptimizeReport& report) {
    bool changed = true;
    while (changed) {
        changed = false;
        std::map<std::string, size_t> at;
        for (size_t i = 0; i < f.blocks.size(); ++i)
            if (!at.emplace(f.blocks[i].label, i).second)
                throw std::invalid_argument("duplicate block label in jump threading");
        const auto& entry = f.blocks[0].label;
        // True when some block other than `bi` names one of bi's parameters
        // (edges INTO bi carry values, they do not mention the parameters).
        auto params_leak = [&](size_t bi) {
            const auto& b = f.blocks[bi];
            if (b.params.empty())
                return false;
            for (size_t j = 0; j < f.blocks.size(); ++j) {
                if (j == bi)
                    continue;
                const auto& o = f.blocks[j];
                auto seen = [&](std::string_view t) {
                    for (const auto& p : b.params)
                        if (p.name == t)
                            return true;
                    return false;
                };
                for (const auto& in : o.bindings)
                    for (const auto& a : in.args)
                        if (seen(a.text))
                            return true;
                if (seen(o.end.value.text))
                    return true;
                for (const auto& e : o.end.edges) {
                    if (e.label == b.label)
                        continue; // the edge into b, rewritten below
                    for (const auto& a : e.args)
                        if (seen(a.text))
                            return true;
                }
            }
            return false;
        };
        // (1) Bypass an empty block that only jumps.
        for (size_t i = 0; i < f.blocks.size() && !changed; ++i) {
            const auto& b = f.blocks[i];
            if (b.label == entry || !b.bindings.empty() || b.end.kind != Kind::Jump ||
                b.end.edges.size() != 1)
                continue;
            const auto& jump = b.end.edges[0];
            if (jump.label == b.label || !at.count(jump.label))
                continue; // self loop or missing successor
            if (!meter.charge(1))
                return false;
            if (params_leak(i))
                continue;
            for (auto& p : f.blocks)
                for (auto& pe : p.end.edges)
                    if (pe.label == b.label) {
                        std::vector<Value> args;
                        args.reserve(jump.args.size());
                        for (const auto& a : jump.args) {
                            Value v = a;
                            for (size_t k = 0; k < b.params.size() && k < pe.args.size(); ++k)
                                if (a.text == b.params[k].name)
                                    v = pe.args[k];
                            args.push_back(std::move(v));
                        }
                        pe.label = jump.label;
                        pe.args = std::move(args);
                        ++report.threaded;
                    }
            f.blocks.erase(f.blocks.begin() + static_cast<ptrdiff_t>(i));
            changed = true;
        }
        if (changed)
            continue;
        // (2) Splice a block into its only predecessor when that predecessor
        // reaches it by an unconditional jump.
        for (size_t i = 1; i < f.blocks.size() && !changed; ++i) {
            const auto& b = f.blocks[i];
            size_t pred = f.blocks.size();
            bool single = true;
            for (size_t j = 0; j < f.blocks.size(); ++j) {
                for (const auto& e : f.blocks[j].end.edges)
                    if (e.label == b.label) {
                        if (pred != f.blocks.size() || j == i) {
                            single = false;
                            break;
                        }
                        pred = j;
                    }
                if (!single)
                    break;
            }
            if (!single || pred == f.blocks.size())
                continue;
            const auto& p = f.blocks[pred];
            if (p.end.kind != Kind::Jump || p.end.edges.size() != 1 ||
                p.end.edges[0].label != b.label)
                continue; // a branch target would run the bindings on both arms
            if (b.end.kind == Kind::Jump && b.end.edges.size() == 1 &&
                b.end.edges[0].label == b.label)
                continue; // self tail: the loop would follow the splice
            if (!meter.charge(1))
                return false;
            if (params_leak(i))
                continue;
            // The incoming edge arguments stand in for the parameters.
            const auto in = f.blocks[pred].end.edges[0];
            const auto params = f.blocks[i].params; // copied: the move below empties them
            // A conversion operand keeps its width in the binding's name
            // only — a bare edge literal would not survive the text round
            // trip (the same invariant resolve() and conversion_operand_use
            // hold for direct substitution). Keep the block unspliced.
            bool conv_param_use = false;
            for (const auto& inst : f.blocks[i].bindings) {
                if (!conversion_op(inst.op))
                    continue;
                for (const auto& a : inst.args)
                    for (const auto& pk : params)
                        if (a.text == pk.name)
                            conv_param_use = true;
            }
            if (conv_param_use)
                continue;
            auto replace_param = [&](Value v) {
                for (size_t k = 0; k < params.size() && k < in.args.size(); ++k)
                    if (v.text == params[k].name)
                        return in.args[k];
                return v;
            };
            auto moved = std::move(f.blocks[i]); // erase invalidates the reference to b
            for (auto& inst : moved.bindings)
                for (auto& a : inst.args)
                    a = replace_param(a);
            moved.end.value = replace_param(moved.end.value);
            for (auto& e : moved.end.edges)
                for (auto& a : e.args)
                    a = replace_param(a);
            auto& target = f.blocks[pred];
            for (auto& inst : moved.bindings)
                target.bindings.push_back(std::move(inst));
            target.end = std::move(moved.end);
            f.blocks.erase(f.blocks.begin() + static_cast<ptrdiff_t>(i));
            ++report.threaded;
            changed = true;
        }
    }
    return true;
}
// Byte span of a width code: integer widths are bit counts, the floats are
// fixed-size, and a pointer is one machine word (8 bytes on this target).
// Any other code is an unknown width and must never be proven disjoint.
size_t byte_span(unsigned width) {
    if (width >= 1 && width <= 64)
        return (width + 7) / 8;
    if (width == kF32Width)
        return 4;
    if (width == kF64Width)
        return 8;
    if (width == kPtrWidth)
        return 8;
    return 0;
}
// Do the byte ranges [a, a + as) and [b, b + bs) touch? A zero span means
// the width is unknown, so the answer is conservatively "yes".
bool ranges_overlap(long long a, size_t as, long long b, size_t bs) {
    if (as == 0 || bs == 0)
        return true;
    auto end = [](long long at, size_t span) -> long long {
        long long e = at + static_cast<long long>(span);
        return e < at ? std::numeric_limits<long long>::max() : e;
    };
    return a < end(b, bs) && b < end(a, as);
}
// Run 18b: same-block memory redundancy. A load that repeats an earlier
// load from the same address reuses its result, and a load that follows a
// store to that address takes the stored value. Addresses are compared
// only when they resolve to the same stack slot and the same constant
// offset, and a plain store invalidates exactly the facts on that slot
// whose byte range it overlaps — evidence at a disjoint offset of the
// same slot survives (run 24a). A store to an unresolved address, a call,
// or any operation with unknown effect clears the state, so a match always
// means nothing could have changed the memory in between. A store also
// proves the address valid, so skipping the reload cannot skip a trap the
// load would have raised. A load whose result is used outside this block
// keeps its binding; only the uses after the load in this block are
// rewritten.
bool forward_memory(Function& f, size_t index, Meter& meter, OptimizeReport& report) {
    auto& b = f.blocks[index];
    std::map<std::string, size_t> defs; // name -> index of its stack/addr binding
    // A canonical address for same-block forwarding. `slot` marks an address
    // derived straight from a `stack` allocation: distinct slots are distinct
    // storage, which is what lets a store to one slot keep the evidence for
    // another (run 24a). Every other base — a parameter, a `gptr`, a loaded
    // pointer — is opaque: two different names may address the same bytes, so
    // a store through one of them clears the evidence instead of narrowing it.
    // `dyn` records the first non-literal offset; SSA makes a name its
    // identity, so `a[i]` read twice has one key.
    struct Key {
        bool slot = false;
        std::string base;
        long long off = 0;
        std::string dyn;
        long long scale = 1; // C4: the element size `dyn` is scaled by
        auto operator<=>(const Key&) const = default;
    };
    std::map<Key, std::pair<Value, unsigned>> stored;    // address -> stored value
    std::map<Key, std::pair<std::string, unsigned>> loaded; // address -> earlier load
    std::map<std::string, bool> gone;                   // erased load results
    auto resolve = [&](const Value& start) -> std::optional<Key> {
        Value cur = start;
        Key key;
        for (int depth = 0; depth < 8; ++depth) {
            if (literal(cur))
                return std::nullopt;
            auto it = defs.find(cur.text);
            if (it == defs.end() || it->second >= b.bindings.size()) {
                key.base = cur.text; // opaque base, identity is the name
                return key;
            }
            const auto& d = b.bindings[it->second];
            if (d.op == "stack") {
                key.slot = true;
                key.base = cur.text;
                return key;
            }
            if (d.op != "addr" || (d.args.size() != 2 && d.args.size() != 3))
                return std::nullopt;
            if (d.args.size() == 3) {
                // C4's scaled address: base + index*scale. One scaled term per
                // key, exactly like one dynamic offset — `a[i]` and `a[j]` stay
                // apart, `a[i]` and `a[i]` meet.
                if (!key.dyn.empty())
                    return std::nullopt;
                long long scale = 0;
                auto text = d.args[2].text;
                auto [ptr, ec] = std::from_chars(text.data(), text.data() + text.size(), scale);
                if (ec != std::errc{} || ptr != text.data() + text.size() || scale < 1)
                    return std::nullopt;
                key.dyn = d.args[1].text;
                key.scale = scale;
                cur = d.args[0];
                continue;
            }
            if (literal(d.args[1])) {
                long long step = 0;
                auto text = d.args[1].text;
                auto [ptr, ec] = std::from_chars(text.data(), text.data() + text.size(), step);
                if (ec != std::errc{} || ptr != text.data() + text.size())
                    return std::nullopt;
                key.off += step;
            } else if (key.dyn.empty()) {
                key.dyn = d.args[1].text;
            } else {
                return std::nullopt; // two dynamic offsets: not canonical
            }
            cur = d.args[0];
        }
        return std::nullopt;
    };
    for (size_t i = 0; i < b.bindings.size();) {
        if (!meter.charge())
            return false;
        auto& inst = b.bindings[i];
        if (inst.op == "stack" || inst.op == "addr") {
            defs[inst.name] = i;
            ++i;
            continue;
        }
        if (inst.op == "vstore") {
            // A volatile write is observable: it never records forwarding
            // state and invalidates everything a later plain load could
            // have forwarded from.
            stored.clear();
            loaded.clear();
            ++i;
            continue;
        }
        if (inst.op == "store" && inst.args.size() >= 2) {
            auto k = resolve(inst.args[0]);
            if (!k || !k->slot) {
                // A store through an opaque base may write anything, so it
                // clears the evidence (this is exactly what the old resolver
                // did for every non-stack base, by failing to resolve it).
                stored.clear();
                loaded.clear();
            } else {
                // Same slot, overlapping bytes: the store kills the fact.
                // Same slot with a disjoint range keeps its evidence — the
                // store wrote elsewhere in the slot (run 24a). Another slot is
                // different storage and stays.
                auto span = byte_span(inst.width);
                auto kills = [&](const Key& fact, unsigned fact_width) {
                    if (fact.slot != k->slot || fact.base != k->base)
                        return false;
                    if (fact.dyn != k->dyn || fact.scale != k->scale)
                        return true; // dynamic offsets cannot be compared
                    return ranges_overlap(k->off, span, fact.off, byte_span(fact_width));
                };
                for (auto it = stored.begin(); it != stored.end();)
                    it = kills(it->first, it->second.second) ? stored.erase(it)
                                                            : std::next(it);
                for (auto it = loaded.begin(); it != loaded.end();)
                    it = kills(it->first, it->second.second) ? loaded.erase(it)
                                                            : std::next(it);
                stored.emplace(*k, std::pair{inst.args[1], inst.width});
            }
            ++i;
            continue;
        }
        if (inst.op == "load" && inst.args.size() >= 1) {
            auto k = resolve(inst.args[0]);
            if (k) {
                auto s = stored.find(*k);
                if (s != stored.end() && s->second.second == inst.width &&
                    !(literal(s->second.first) && conversion_operand_use(b, i + 1, inst.name))) {
                    if (!meter.charge(3))
                        return false;
                    size_t replaced = 0;
                    if (!replace_uses(b, i + 1, inst.name, s->second.first, meter, &replaced))
                        return false;
                    bool outside = used_outside(f, index, inst.name, meter);
                    if (meter.exhausted())
                        return false;
                    if (replaced == 0 && outside) {
                        // Every in-block use was already rewritten on an
                        // earlier round; the load stays only for its outside
                        // uses. Claiming progress here would spin the round
                        // loop until the meter died with the work discarded.
                        ++i;
                        continue;
                    }
                    if (replaced > 0)
                        report.forwarded++;
                    if (outside) {
                        ++i; // keep the load for its outside uses
                        continue;
                    }
                    report.removed++;
                    gone[inst.name] = true;
                    b.bindings.erase(b.bindings.begin() + static_cast<ptrdiff_t>(i));
                    for (auto& [n, j] : defs)
                        if (j > i)
                            --j;
                    continue;
                }
                auto l = loaded.find(*k);
                if (l != loaded.end() && l->second.second == inst.width &&
                    !gone[l->second.first]) {
                    if (!meter.charge(3))
                        return false;
                    Value reuse = inst.args[0];
                    reuse.text = l->second.first;
                    reuse.width = 0;
                    size_t replaced = 0;
                    if (!replace_uses(b, i + 1, inst.name, reuse, meter, &replaced))
                        return false;
                    bool outside = used_outside(f, index, inst.name, meter);
                    if (meter.exhausted())
                        return false;
                    if (replaced == 0 && outside) {
                        // Same no-progress guard as the store-forwarded
                        // path: the rewrite found nothing left to do.
                        ++i;
                        continue;
                    }
                    if (replaced > 0)
                        report.forwarded++;
                    if (outside) {
                        ++i;
                        continue;
                    }
                    report.removed++;
                    gone[inst.name] = true;
                    b.bindings.erase(b.bindings.begin() + static_cast<ptrdiff_t>(i));
                    for (auto& [n, j] : defs)
                        if (j > i)
                            --j;
                    continue;
                }
                loaded.emplace(*k, std::pair{inst.name, inst.width});
                ++i;
                continue;
            }
            ++i;
            continue;
        }
        bool known = pure(inst.op) || conversion_op(inst.op);
        if (!known) {
            stored.clear();
            loaded.clear();
        }
        ++i;
    }
    return true;
}
// C15: `add(mul(a,k), mul(b,k))` is `mul(add(a,b),k)`, and the same with
// `sub`. Wrapping add and mul form a ring mod 2^width, so distribution is an
// identity there — no overflow contract is needed (the same argument C11
// used for reassociation). Two muls and an add become one mul and one add:
// the block shrinks by a binding, and the machine does one multiply less.
//
// The e-graph is the obvious home for the equation and cannot hold it:
// `eg_extract` only renames existing bindings among themselves, it never
// re-associates a binding's own operator, and a derived node with no member
// in the block is invisible to it. The rewrite therefore lives where the
// names are, next to the constant ladder in clean_block.
//
// Both muls must have exactly one use (this add) and none outside the block,
// or erasing one would change another reader. The LATER mul becomes the
// addend sum, not the earlier one: an addend of the earlier mul may only be
// defined between the two, so rewriting the earlier one could reference a
// value that does not dominate it yet.
std::optional<size_t> def_before(const Block& b, size_t at, const string& name) {
    for (size_t k = at; k-- > 0;)
        if (b.bindings[k].name == name)
            return k;
    return std::nullopt;
}
bool one_use_here(const Function& f, const Block& b, size_t index, size_t at,
                  const string& name, Meter& meter) {
    for (size_t k = 0; k < b.bindings.size(); ++k) {
        if (k == at)
            continue; // the add itself is the use we expect
        for (const auto& arg : b.bindings[k].args) {
            if (!meter.charge())
                return false;
            if (arg.text == name)
                return false;
        }
    }
    for (const auto& edge : b.end.edges)
        for (const auto& arg : edge.args) {
            if (!meter.charge())
                return false;
            if (arg.text == name)
                return false;
        }
    if (b.end.value.text == name)
        return false;
    return !used_outside(f, index, name, meter);
}
bool factor_terms(const Function& f, Block& b, size_t index, size_t at, Meter& meter) {
    const Binding add = b.bindings[at];
    if ((add.op != "add" && add.op != "sub") || add.args.size() != 2)
        return false;
    if (add.width == 0 || is_float_width(add.width))
        return false;
    for (const auto& arg : add.args)
        if (!arg.text.starts_with('%'))
            return false;
    auto d0 = def_before(b, at, add.args[0].text);
    auto d1 = def_before(b, at, add.args[1].text);
    if (!d0 || !d1 || *d0 == *d1)
        return false;
    for (size_t d : {*d0, *d1}) {
        const Binding& mul = b.bindings[d];
        if (mul.op != "mul" || mul.args.size() != 2 || mul.width != add.width)
            return false;
    }
    // The shared multiplicand: either operand position on either side.
    size_t f0 = 2, f1 = 2;
    for (size_t i = 0; i < 2 && f0 == 2; ++i)
        for (size_t j = 0; j < 2; ++j)
            if (b.bindings[*d0].args[i].text == b.bindings[*d1].args[j].text) {
                f0 = i;
                f1 = j;
                break;
            }
    if (f0 == 2)
        return false;
    for (size_t d : {*d0, *d1})
        if (!one_use_here(f, b, index, at, b.bindings[d].name, meter))
            return false;
    if (meter.exhausted())
        return false;
    const Value factor = b.bindings[*d0].args[f0];
    const Value left = b.bindings[*d0].args[f0 == 0 ? 1 : 0];
    const Value right = b.bindings[*d1].args[f1 == 0 ? 1 : 0];
    // The later mul's operands are both available at the later position, so
    // that is where the sum goes; the add becomes the product and the
    // earlier mul disappears.
    const size_t late = std::max(*d0, *d1), early = std::min(*d0, *d1);
    Binding sum;
    sum.at = b.bindings[late].at;
    sum.name = b.bindings[late].name;
    sum.op = add.op;
    sum.args = {left, right};
    sum.width = add.width;
    Binding product;
    product.at = add.at;
    product.name = add.name;
    product.op = "mul";
    Value name;
    name.at = sum.at;
    name.text = sum.name;
    product.args = {name, factor};
    product.width = add.width;
    b.bindings[late] = sum;
    b.bindings[at] = product;
    b.bindings.erase(b.bindings.begin() + static_cast<ptrdiff_t>(early));
    return true;
}
bool clean_block(Function& f, size_t index, const Facts& facts, Meter& meter,
                 OptimizeReport& report) {
    auto& b = f.blocks[index];
    if (!meter.limit.no_mem && !forward_memory(f, index, meter, report))
        return false;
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
            if (!meter.limit.no_factor && factor_terms(f, b, index, i, meter)) {
                // The rewrite erased a binding, so the walk restarts.
                ++report.distributed;
                again = true;
                break;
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
            if (!candidate && (inst.op == "eq" || inst.op == "ult" || inst.op == "slt")) {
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
// ── Per-block e-graph stage ────────────────────────────────────────────────
// Equality saturation over a block's pure bindings, run as a BACKUP to
// clean_block's source-order pass. The round loop already iterates, but
// each rule direction lives in a different early return: cancelling a
// variable through `sub(add(x,y), z)` needs reassociation, then a fold,
// then an identity — clean_block finds that only if its single visit
// happens to land in the right order. The graph keeps every derived form
// instead: saturation merges equality classes, and extraction is
// representative substitution — every member of a class is rewritten to
// its earliest-defined member (a literal ranks first), and the next
// clean_block pass deletes whatever that strands.
//
// Soundness: LAIR integer arithmetic wraps (mask(width)), so associativity,
// commutativity and the identities are modular-arithmetic exact; floats
// are excluded exactly as simplify() excludes them. Congruence over
// canonical argument classes gives CSE for free.
//
// Budget: EG_NODES nodes and EG_ITERS rounds are LOCAL to one block — a
// cap abandons this block's stage with clean_block's result intact, never
// a partial rewrite. Only the shared work meter (charged per node and per
// pass) can fail the run, as it can for every other pass.

constexpr size_t EG_NODES = 4096;
constexpr int EG_ITERS = 30;

struct EGMem {
    string text;
    int def; // binding index; -1 = param/cross-block name; -2 = literal
    Location at;
};
struct EGNode {
    string op;
    unsigned width;
    int args[2];
    int cls;
};
struct EG {
    vector<int> parent;                 // union-find over classes
    vector<vector<EGMem>> mem;          // members of each root class
    vector<vector<size_t>> cnodes;      // enodes whose result class is root
    vector<EGNode> nodes;
    std::map<string, int> where;        // value text -> class id (find on use)
    std::map<std::tuple<string, unsigned, int, int>, size_t> bykey;
    bool capped = false;
};

int eg_find(EG& g, int c) {
    while (g.parent[c] != c) {
        g.parent[c] = g.parent[g.parent[c]]; // path halving
        c = g.parent[c];
    }
    return c;
}

bool eg_unite(EG& g, int a, int b) {
    a = eg_find(g, a);
    b = eg_find(g, b);
    if (a == b)
        return false;
    if (g.mem[a].size() < g.mem[b].size())
        std::swap(a, b);
    g.parent[b] = a;
    g.mem[a].insert(g.mem[a].end(), g.mem[b].begin(), g.mem[b].end());
    g.mem[b].clear();
    g.cnodes[a].insert(g.cnodes[a].end(), g.cnodes[b].begin(), g.cnodes[b].end());
    g.cnodes[b].clear();
    return true;
}

// The class of a value text, created on first sight. Literals rank -2 so a
// class containing one prefers it as the representative.
int eg_value(EG& g, const string& text, int def, const Location& at) {
    auto found = g.where.find(text);
    if (found != g.where.end())
        return eg_find(g, found->second);
    int c = (int)g.parent.size();
    g.parent.push_back(c);
    g.mem.push_back({EGMem{text, def, at}});
    g.cnodes.push_back({});
    g.where[text] = c;
    return c;
}

// The literal a class contains, or null. Two different literals in one
// class would be a contradiction; that is checked before extraction.
const string* eg_lit(EG& g, int c) {
    for (const auto& m : g.mem[eg_find(g, c)])
        if (m.def == -2)
            return &m.text;
    return nullptr;
}

// Wrapping constant fold for the pure ops. Widths outside 1..64 (pointer
// or unannotated) are left alone rather than masked.
std::optional<string> eg_fold(const string& op, unsigned width, const string& l,
                              const string& r) {
    if (is_float_width(width))
        return std::nullopt;
    uint64_t a = 0, b = 0;
    try {
        a = bits(l);
        b = bits(r);
    } catch (const std::logic_error&) {
        return std::nullopt; // non-decimal literal: leave it alone
    }
    if (op == "eq")
        return a == b ? string("1") : string("0");
    if (op == "ult")
        return a < b ? string("1") : string("0");
    if (op == "slt") {
        if (width == 0 || width > 64)
            return std::nullopt;
        return signed_value(a, width) < signed_value(b, width) ? string("1") : string("0");
    }
    if (op == "and")
        return std::to_string(a & b);
    if (op == "or")
        return std::to_string(a | b);
    if (op == "xor")
        return std::to_string(a ^ b);
    if (width == 0 || width > 64)
        return std::nullopt;
    if (op == "add")
        return std::to_string((a + b) & mask(width));
    if (op == "sub")
        return std::to_string((a - b) & mask(width));
    if (op == "mul")
        return std::to_string((a * b) & mask(width));
    if (op == "shl")
        return std::to_string(b >= width ? 0 : (a << b) & mask(width));
    if (op == "shr")
        return std::to_string(b >= width ? 0 : (a & mask(width)) >> b);
    if (op == "sar")
        return std::to_string(b >= width ? (signed_value(a, width) < 0 ? mask(width) : 0)
                                         : (uint64_t)(signed_value(a, width) >> b) & mask(width));
    return std::nullopt;
}

// Insert an enode for (op, width, arg classes); returns the class, or -1
// when the block's node cap is hit (the caller abandons the stage).
int eg_node(EG& g, const string& op, unsigned width, int a, int b, bool comm) {
    if (g.nodes.size() >= EG_NODES) {
        g.capped = true;
        return -1;
    }
    if (comm && b < a)
        std::swap(a, b);
    auto key = std::make_tuple(op, width, a, b);
    auto found = g.bykey.find(key);
    if (found != g.bykey.end())
        return eg_find(g, (int)g.nodes[found->second].cls);
    int c = (int)g.parent.size();
    g.parent.push_back(c);
    g.mem.push_back({});
    g.cnodes.push_back({(size_t)g.nodes.size()});
    g.nodes.push_back(EGNode{op, width, {a, b}, c});
    g.bykey[key] = g.nodes.size() - 1;
    return c;
}

// Re-canonicalise every enode after merges and fold duplicates together:
// this is what keeps congruence incremental (egg's rebuild).
bool eg_rebuild(EG& g, Meter& meter) {
    bool again = true;
    while (again) {
        again = false;
        if (!meter.charge(g.nodes.size() + 1))
            return false;
        g.bykey.clear();
        for (size_t n = 0; n < g.nodes.size(); ++n) {
            EGNode& nd = g.nodes[n];
            int a = eg_find(g, nd.args[0]);
            int b = eg_find(g, nd.args[1]);
            nd.args[0] = a;
            nd.args[1] = b;
            bool comm = nd.op == "add" || nd.op == "mul" || nd.op == "eq" ||
                    nd.op == "and" || nd.op == "or" || nd.op == "xor";
            if (comm && b < a)
                std::swap(a, b);
            auto key = std::make_tuple(nd.op, nd.width, a, b);
            auto found = g.bykey.find(key);
            if (found != g.bykey.end()) {
                if (eg_unite(g, nd.cls, (int)g.nodes[found->second].cls))
                    again = true; // roots moved; re-key every node
            } else {
                g.bykey[key] = n;
            }
        }
    }
    return true;
}

// One saturation pass: fire every rule at every enode. Rules only MERGE
// classes (or add the enode a rule derives); nothing is ever deleted, so
// the outcome does not depend on the order rules are tried in.
bool eg_pass(EG& g, Meter& meter) {
    bool merged = false;
    const size_t limit = g.nodes.size(); // derived nodes wait for the next pass
    for (size_t n = 0; n < limit; ++n) {
        if (g.capped)
            break;
        if (!meter.charge())
            return false;
        const EGNode nd = g.nodes[n]; // copy: a rule may push_back
        const int c = eg_find(g, nd.cls);
        const int a = eg_find(g, nd.args[0]);
        const int b = eg_find(g, nd.args[1]);
        const string* la = eg_lit(g, a);
        const string* lb = eg_lit(g, b);
        auto fold_both = [&]() -> bool {
            if (!la || !lb)
                return false;
            auto f = eg_fold(nd.op, nd.width, *la, *lb);
            if (!f)
                return false;
            if (eg_unite(g, c, eg_value(g, *f, -2, Location{})))
                merged = true;
            return true;
        };
        // Right-associate a nested chain on the LEFT argument:
        //   outer(nested(p,q), r) == derive(p, inner(q,r))
        // for the five (outer, nested) pairs below. For the commutative
        // outer ops the nested term may sit on either side.
        auto associate = [&](const char* nested_op, const char* inner_op,
                             const char* derive_op, bool outer_comm,
                             bool inner_comm) -> bool {
            for (int side = 0; side < (outer_comm ? 2 : 1); ++side) {
                const int nest_cls = side == 0 ? a : b;
                const int r = side == 0 ? b : a;
                for (size_t k : g.cnodes[eg_find(g, nest_cls)]) {
                    if (g.capped)
                        return false;
                    const EGNode& sub = g.nodes[k];
                    if (sub.op != nested_op)
                        continue;
                    if (!meter.charge(2))
                        return false;
                    int inner = eg_node(g, inner_op, nd.width, sub.args[1], r, inner_comm);
                    if (inner < 0)
                        return false;
                    int derive = eg_node(g, derive_op, nd.width, sub.args[0], inner, outer_comm);
                    if (derive < 0)
                        return false;
                    if (eg_unite(g, c, derive))
                        merged = true;
                    return true; // one derivation per visit; more next pass
                }
            }
            return false;
        };
        if (nd.op == "add") {
            if (fold_both())
                continue;
            if (lb && *lb == "0") {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if (la && *la == "0") {
                if (eg_unite(g, c, b))
                    merged = true;
                continue;
            }
            if (associate("add", "add", "add", true, true)) continue;
            if (associate("sub", "sub", "sub", true, false)) continue;
        } else if (nd.op == "sub") {
            if (fold_both())
                continue;
            if (lb && *lb == "0") {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if (a == b) {
                if (eg_unite(g, c, eg_value(g, "0", -2, Location{})))
                    merged = true;
                continue;
            }
            if (associate("add", "sub", "add", false, false)) continue;
            if (associate("sub", "add", "sub", false, true)) continue;
        } else if (nd.op == "mul") {
            if (fold_both())
                continue;
            if (lb && *lb == "1") {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if (la && *la == "1") {
                if (eg_unite(g, c, b))
                    merged = true;
                continue;
            }
            if ((lb && *lb == "0") || (la && *la == "0")) {
                if (eg_unite(g, c, eg_value(g, "0", -2, Location{})))
                    merged = true;
                continue;
            }
            if (associate("mul", "mul", "mul", true, true)) continue;
        } else if (nd.op == "eq") {
            if (fold_both())
                continue;
            if (a == b) {
                if (eg_unite(g, c, eg_value(g, "1", -2, Location{})))
                    merged = true;
                continue;
            }
        } else if (nd.op == "ult") {
            if (fold_both())
                continue;
            if (a == b) {
                if (eg_unite(g, c, eg_value(g, "0", -2, Location{})))
                    merged = true;
                continue;
            }
        } else if (nd.op == "slt") {
            if (fold_both())
                continue;
            if (a == b) {
                if (eg_unite(g, c, eg_value(g, "0", -2, Location{})))
                    merged = true;
                continue;
            }
        } else if (nd.op == "and") {
            if (fold_both())
                continue;
            if (a == b) {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if ((lb && *lb == "0") || (la && *la == "0")) {
                if (eg_unite(g, c, eg_value(g, "0", -2, Location{})))
                    merged = true;
                continue;
            }
        } else if (nd.op == "or") {
            if (fold_both())
                continue;
            if (a == b) {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if (lb && *lb == "0") {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if (la && *la == "0") {
                if (eg_unite(g, c, b))
                    merged = true;
                continue;
            }
        } else if (nd.op == "xor") {
            if (fold_both())
                continue;
            if (a == b) {
                if (eg_unite(g, c, eg_value(g, "0", -2, Location{})))
                    merged = true;
                continue;
            }
            if (lb && *lb == "0") {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if (la && *la == "0") {
                if (eg_unite(g, c, b))
                    merged = true;
                continue;
            }
        } else if (nd.op == "shl" || nd.op == "sar" || nd.op == "shr") {
            if (fold_both())
                continue;
            if (lb && *lb == "0") {
                if (eg_unite(g, c, a))
                    merged = true;
                continue;
            }
            if (la && *la == "0") {
                if (eg_unite(g, c, eg_value(g, "0", -2, Location{})))
                    merged = true;
                continue;
            }
        }
    }
    return merged;
}

bool eg_saturate(EG& g, Meter& meter) {
    for (int iter = 0; iter < EG_ITERS; ++iter) {
        if (g.capped)
            return true;
        if (!meter.charge(g.nodes.size() + 1))
            return false;
        bool merged = eg_pass(g, meter);
        if (g.capped)
            return true;
        if (!eg_rebuild(g, meter))
            return false;
        if (!merged)
            break;
    }
    return true;
}

// Two different literals in one class would make the rules unsound
// together; abandon instead of extracting (theoretically unreachable —
// every rule agrees with the constant fold — but cheap insurance).
bool eg_contradiction(EG& g) {
    for (size_t i = 0; i < g.parent.size(); ++i) {
        if (eg_find(g, (int)i) != (int)i)
            continue;
        const string* first = nullptr;
        for (const auto& m : g.mem[i]) {
            if (m.def != -2)
                continue;
            if (!first)
                first = &m.text;
            else if (*first != m.text)
                return true;
        }
    }
    return false;
}

// A use that carries a width annotation keeps its binding, like
// conversion_operand_use does in clean_block: the substituted value would
// not carry the width the reader needs.
bool width_annotated_use(const Block& b, size_t after, const string& name) {
    for (size_t i = after; i < b.bindings.size(); ++i)
        for (const auto& arg : b.bindings[i].args)
            if (arg.text == name && arg.width != 0)
                return true;
    if (b.end.value.text == name && b.end.value.width != 0)
        return true;
    return false;
}

// Representative substitution: rewrite every member of a class to its
// earliest-defined member (literals rank first). The representative is
// never later than the member it replaces, so it dominates every use that
// moves; a param or cross-block name dominates the whole block. Members
// feeding a conversion or carrying an annotated width keep their binding,
// and only THIS block's uses move — a member used elsewhere keeps its
// binding for the other blocks.
bool eg_extract(EG& g, Block& b, Meter& meter, OptimizeReport& report) {
    for (size_t root = 0; root < g.parent.size(); ++root) {
        if (eg_find(g, (int)root) != (int)root)
            continue;
        auto& members = g.mem[root];
        if (members.size() < 2)
            continue;
        const EGMem* rep = &members[0];
        for (const auto& m : members)
            if (m.def < rep->def || (m.def == rep->def && m.text < rep->text))
                rep = &m;
        for (const auto& m : members) {
            if (&m == rep || m.def < 0)
                continue; // literals and params are never rewritten
            if (m.def >= (int)b.bindings.size())
                continue;
            if (conversion_operand_use(b, (size_t)m.def + 1, m.text))
                continue;
            if (width_annotated_use(b, (size_t)m.def + 1, m.text))
                continue;
            Value with;
            with.at = m.at;
            with.text = rep->text;
            with.width = 0;
            size_t replaced = 0;
            if (!replace_uses(b, (size_t)m.def + 1, m.text, with, meter, &replaced))
                return false;
            if (replaced)
                report.egraph++;
        }
    }
    return true;
}

// Run the e-graph stage on one block. Returns false only when the shared
// work meter fails; a cap or a contradiction abandons the stage with
// clean_block's result untouched.
bool egraph_block(Function& f, size_t index, Meter& meter, OptimizeReport& report) {
    Block& b = f.blocks[index];
    EG g;
    for (const auto& p : b.params) // block params dominate every use here
        (void)eg_value(g, p.name, -1, b.at);
    for (size_t i = 0; i < b.bindings.size(); ++i) {
        const auto& inst = b.bindings[i];
        if (!meter.charge())
            return false;
        if (inst.name.empty())
            continue;
        if (!pure(inst.op) || inst.args.size() != 2 || is_float_width(inst.width)) {
            // Opaque: the result is a leaf so later rules can still see it.
            (void)eg_value(g, inst.name, (int)i, inst.at);
            continue;
        }
        int ca = eg_value(g, inst.args[0].text, literal(inst.args[0]) ? -2 : -1,
                          inst.args[0].at);
        int cb = eg_value(g, inst.args[1].text, literal(inst.args[1]) ? -2 : -1,
                          inst.args[1].at);
        bool comm = inst.op == "add" || inst.op == "mul" || inst.op == "eq" ||
                    inst.op == "and" || inst.op == "or" || inst.op == "xor";
        int rc = eg_node(g, inst.op, inst.width, ca, cb, comm);
        if (rc < 0)
            return true; // node cap: abandon with no changes
        int root = eg_find(g, rc);
        g.mem[root].push_back(EGMem{inst.name, (int)i, inst.at});
        g.where[inst.name] = root;
    }
    if (!eg_saturate(g, meter))
        return false;
    if (g.capped || eg_contradiction(g))
        return true; // abandon with no changes
    return eg_extract(g, b, meter, report);
}

// C13: a branch whose two edges both go to ONE join block is a value choice
// wearing a control-flow costume — `br c, ^j(a), ^j(b)`. The lab's kernels
// hand-rolled branchless arithmetic for exactly this shape (the T17/T23/T24
// contortions) because the IR could not say "pick one of two values". With
// `select` it is one binding: the branch becomes a jump, and the join that no
// longer has two entries is threaded away by the existing block pass.
//
// Nothing is evaluated twice. An edge argument is already a computed value or a
// literal, so choosing eagerly costs what the branch would have paid on either
// path, minus the branch. Only positions whose two arguments differ need a
// select, and two edges that agree everywhere are a plain jump — that is the
// branch pass's job, not this one's.
// Every conversion costs one binding per position the two edges disagree on, in
// exchange for removing a branch. tests/opt forbids a file's optimized binding
// count to exceed its plain lowering, so this trade is opt-in (`convert_select`)
// and measured rather than silently taken: with it on, 98 of 662 sources end 1-3
// bindings above their recorded baseline while LAIR branches and AIR joins fall.
bool if_convert(Function& f, Meter& meter, OptimizeReport& report) {
    std::map<std::string, size_t> by_label;
    for (size_t i = 0; i < f.blocks.size(); ++i)
        by_label.emplace(f.blocks[i].label, i);
    std::map<std::string, size_t> entries; // label -> number of incoming edges
    for (const auto& b : f.blocks)
        for (const auto& edge : b.end.edges)
            ++entries[edge.label];
    // A fresh binding name must not collide with anything the function uses.
    std::set<std::string> used;
    for (const auto& p : f.params)
        used.insert(p.name);
    for (const auto& b : f.blocks) {
        for (const auto& p : b.params)
            used.insert(p.name);
        for (const auto& inst : b.bindings) {
            used.insert(inst.name);
            for (const auto& extra : inst.extras)
                used.insert(extra);
        }
    }
    size_t serial = 0;
    for (auto& b : f.blocks) {
        if (!meter.charge())
            return false;
        if (b.end.kind != Kind::Branch || b.end.edges.size() != 2)
            continue;
        Edge& taken = b.end.edges[0]; // followed when the condition is nonzero
        Edge& not_taken = b.end.edges[1];
        if (taken.label != not_taken.label) {
            // The other shape of the same choice: the arms return. A branch
            // whose two targets hold no bindings and each end in `ret` is the
            // function's tail spelling of `if c then a else b`, which the
            // helper ladders spell as a two-arm branch around the final value
            // (the signed divide's sign fixup). Both targets must be entered
            // only from here, or they stay reachable and keep their own rets.
            auto arm_returns = [&](const Edge& edge, const Value*& out) {
                auto at = by_label.find(edge.label);
                if (at == by_label.end())
                    return false;
                const Block& arm = f.blocks[at->second];
                // Block parameters are scoped to their block (they are the
                // join's incoming values), so an arm that takes any could not
                // be read from the branching block at all.
                if (!arm.params.empty() || !arm.bindings.empty() || arm.end.kind != Kind::Return)
                    return false;
                if (entries[arm.label] != 1)
                    return false;
                out = &arm.end.value;
                return true;
            };
            const Value* when_true = nullptr;
            const Value* when_false = nullptr;
            if (!arm_returns(taken, when_true) || !arm_returns(not_taken, when_false) ||
                when_true->text == when_false->text)
                continue;
            if (!meter.charge(2))
                return false;
            std::string name;
            do {
                name = "%sel_" + std::to_string(serial++);
            } while (used.contains(name));
            used.insert(name);
            Binding choice;
            choice.at = b.end.at;
            choice.name = name;
            choice.op = "select";
            choice.args = {b.end.value, *when_true, *when_false};
            choice.width = f.result;
            b.bindings.push_back(std::move(choice));
            b.end = End{b.end.at};
            b.end.kind = Kind::Return;
            b.end.value = Value{b.end.at, name, 0};
            ++report.selected;
            continue;
        }
        if (taken.args.size() != not_taken.args.size())
            continue;
        auto destination = by_label.find(taken.label);
        if (destination == by_label.end())
            continue;
        const auto& params = f.blocks[destination->second].params;
        if (params.size() != taken.args.size())
            continue;
        bool differs = false;
        for (size_t i = 0; i < taken.args.size(); ++i)
            differs = differs || taken.args[i].text != not_taken.args[i].text;
        if (!differs)
            continue; // one value either way: a jump, for the branch pass
        for (size_t i = 0; i < taken.args.size(); ++i) {
            if (taken.args[i].text == not_taken.args[i].text)
                continue;
            if (!meter.charge(2))
                return false;
            std::string name;
            do {
                name = "%sel_" + std::to_string(serial++);
            } while (used.contains(name));
            used.insert(name);
            Binding choice;
            choice.at = b.end.at;
            choice.name = name;
            choice.op = "select";
            choice.args = {b.end.value, taken.args[i], not_taken.args[i]};
            choice.width = params[i].width;
            b.bindings.push_back(std::move(choice));
            Value use{b.end.at, name, 0};
            taken.args[i] = use;
            not_taken.args[i] = use;
            ++report.selected;
        }
        b.end.kind = Kind::Jump;
        b.end.edges.pop_back();
        b.end.value = {};
    }
    return true;
}

bool optimize_function(Function& f, const Module& module, Meter& meter,
                       OptimizeReport& report) {
    if (meter.exhausted())
        return false;
    // Round structure: jump threading exposes single predecessors and
    // removes forwarding shells, the fold pass consumes what that reveals,
    // and a folded branch can strand another orphan — repeat while
    // anything moves. Every stage is monotone (it only deletes blocks and
    // bindings or turns a branch into a jump), so the loop stops when a
    // round reports no progress; the meter still bounds the work.
    bool progress = true;
    while (progress) {
        progress = false;
        // Set by any stage that rewrites values, folds or blocks this round.
        // C11's rebalancing runs only when this stays false: the constant and
        // cancellation ladders must settle first, or the balanced shape can
        // hide a `(x + k) - k` cancellation and leave MORE bindings behind
        // (measured: legacy/tests/air3/prog/cl01_escaping_closure.pie 199->201).
        bool moved = false;
        // C14: inlining first, so every later stage works on the body instead
        // of calling into it. It is monotone (a call site that is rewritten
        // never comes back) and size-safe, so it needs no growth trade-off.
        if (!meter.limit.no_inline) {
            const size_t before_inline = report.inlined;
            if (!inline_calls(f, module, meter, report))
                return false;
            if (report.inlined != before_inline) {
                progress = true;
                moved = true;
            }
        }
        // C10: loop-invariant motion runs first, so the fold pass below sees
        // one copy of a hoisted value instead of one per iteration.
        if (!meter.limit.no_hoist) {
            const size_t before_hoist = report.hoisted;
            if (!hoist_invariants(f, meter, report))
                return false;
            if (report.hoisted != before_hoist) {
                progress = true;
                moved = true;
            }
        }
        if (!meter.limit.no_thread) {
            const size_t before = report.threaded;
            if (!thread_jumps(f, meter, report))
                return false;
            if (report.threaded != before) {
                progress = true;
                moved = true;
            }
        }
        size_t remaining = meter.limit.work - report.work;
        Facts facts(f, remaining, !meter.limit.no_trap);
        if (!meter.charge(facts.work()))
            return false;
        if (facts.exhausted()) {
            report.exhausted = true;
            report.meter = "work";
            meter.limit.work = 0;
            return false;
        }
        const size_t before =
            report.folded + report.propagated + report.removed + report.branches +
            report.reused + report.reassociated + report.forwarded + report.scaled;
        for (size_t i = 0; i < f.blocks.size(); ++i)
            if (!clean_block(f, i, facts, meter, report))
                return false;
        if (report.folded + report.propagated + report.removed + report.branches +
                report.reused + report.reassociated + report.forwarded + report.scaled !=
            before) {
            progress = true;
            moved = true;
        }
        // C13: a branch that only picks a join's arguments becomes a select.
        // It runs after the fold ladders, so the values it chooses between are
        // settled, and before the e-graph, which from then on sees the join's
        // parameter as one value instead of two paths.
        if (meter.limit.convert_select) {
            const size_t before_select = report.selected;
            if (!if_convert(f, meter, report))
                return false;
            if (report.selected != before_select) {
                progress = true;
                moved = true;
            }
        }
        // C4: fold the scaling multiply into the address. It runs after the
        // fold and reuse ladders, so the multiply it absorbs is the settled one
        // (and one the e-graph may have merged into a dominating block).
        if (!meter.limit.no_scale) {
            const size_t before_scale = report.scaled;
            if (!scale_addresses(f, meter, report))
                return false;
            if (report.scaled != before_scale) {
                progress = true;
                moved = true;
            }
        }
        // The e-graph stage backs up clean_block's source-order pass: it
        // only moves uses (representative substitution), so any change it
        // reports is real progress the next clean_block pass can consume.
        if (!meter.limit.no_egraph) {
            const size_t before_eg = report.egraph;
            for (size_t i = 0; i < f.blocks.size(); ++i)
                if (!egraph_block(f, i, meter, report))
                    return false;
            if (report.egraph != before_eg) {
                progress = true;
                moved = true;
            }
        }
        // A folded branch drops the untaken edge. When that arm loses its
        // last predecessor the block is dead code, but verify's
        // unreachable-block rule still rejects its references to the
        // former dominator's values — delete the orphan instead of
        // failing verification.
        {
            Flow flow(f);
            vector<bool> reachable(f.blocks.size());
            for (auto i : flow.order)
                reachable[i] = true;
            if (std::ranges::find(reachable, false) != reachable.end()) {
                vector<Block> kept;
                kept.reserve(f.blocks.size());
                for (size_t i = 0; i < f.blocks.size(); ++i) {
                    // A trap block with no entry is a guard the facts
                    // proved unnecessary; it leaves with the round's
                    // orphans and is counted for the report.
                    if (!reachable[i] && f.blocks[i].end.kind == Kind::Trap)
                        ++report.traps;
                    if (reachable[i])
                        kept.push_back(std::move(f.blocks[i]));
                }
                f.blocks = std::move(kept);
                progress = true;
                moved = true;
            }
        }
        // C17: a canonical reduction loop gets a second accumulator over an
        // unrolled pair, which halves the recurrence per element at the cost of
        // one body copy. Last, like C11, so it rewrites the shape the fold
        // ladders have settled rather than one they are still collapsing.
        if (!moved && meter.limit.split_reductions) {
            const size_t before_split = report.split;
            for (size_t i = 0; i < f.blocks.size(); ++i)
                if (!split_reduction(f, meter, report))
                    return false;
            if (report.split != before_split)
                progress = true;
        }
        // C11: materialise the balanced shape of a wrapping add/mul chain that
        // is deeper than ceil(log2 terms). Last, and only on a round where
        // nothing else moved, so it rewrites the settled shape instead of a
        // shape the fold ladders were still collapsing.
        if (!moved) {
            const size_t before_chain = report.reassociated;
            for (size_t i = 0; i < f.blocks.size(); ++i)
                if (!rebalance_chain(f, i, meter, report))
                    return false;
            if (report.reassociated != before_chain)
                progress = true;
        }
    }
    return true;
}
} // namespace
// The size column the corpus gate measures: binding rows, which is what an
// unroll copies and what a fold removes.
size_t binding_rows(const Function& f) {
    size_t rows = 0;
    for (const auto& b : f.blocks)
        rows += b.bindings.size();
    return rows;
}
size_t binding_rows(const Module& m) {
    size_t rows = 0;
    for (const auto& f : m.functions)
        rows += binding_rows(f);
    return rows;
}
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
    // C17 is the one pass here that spends size, and it may not spend it on
    // credit: a module is first optimized exactly as it was before the split
    // existed, and only the rows that pass removed are then available for body
    // copies. The budget is per module because the corpus gate measures size
    // per module: a loop may spend a saving its neighbour made, and no module
    // can end above the rows it was lowered with. `split_growth` is the
    // latency-bound profile and skips the accounting on purpose.
    const size_t lowered_rows = binding_rows(candidate);
    size_t slack = 0;
    const bool budgeted = allowance.split_reductions && !allowance.split_growth;
    meter.limit.split_reductions = allowance.split_reductions && !budgeted;
    for (auto& f : candidate.functions) {
        if (f.is_extern) continue; // signature only — nothing to optimize
        if (!optimize_function(f, low, meter, report))
            break;
    }
    if (budgeted && !report.exhausted) {
        slack = lowered_rows > binding_rows(candidate) ? lowered_rows - binding_rows(candidate) : 0;
        meter.limit.split_reductions = true;
        for (auto& f : candidate.functions) {
            if (f.is_extern) continue;
            Function rolled = f;
            const size_t rows = binding_rows(rolled);
            const OptimizeReport before = report;
            if (!optimize_function(f, low, meter, report))
                break;
            const size_t spent = binding_rows(f) > rows ? binding_rows(f) - rows : 0;
            if (spent > slack) {
                // The copy does not fit in what the module saved: keep this
                // function's rolled loop, and the counters that went with it.
                f = std::move(rolled);
                const size_t work = report.work;
                const bool exhausted = report.exhausted;
                const string probe = report.meter;
                report = before;
                report.work = work;
                report.exhausted = exhausted;
                report.meter = probe;
            } else {
                slack -= spent;
            }
        }
        meter.limit.split_reductions = allowance.split_reductions;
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
                      report.reused || report.reassociated || report.forwarded ||
                      report.threaded || report.traps || report.egraph || report.hoisted ||
                      report.scaled || report.selected || report.inlined ||
                      report.distributed;
    if (report.changed)
        low = std::move(candidate);
    return report;
}
} // namespace air4
