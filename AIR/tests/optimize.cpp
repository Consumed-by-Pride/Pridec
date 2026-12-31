#include "optimize.hpp"
#include "syntax/witness.hpp"
#include <algorithm>
#include <array>
#include <fstream>
#include <iostream>
#include <map>
#include <random>
#include <regex>
namespace {
using namespace air4;
Module lower(const std::string& source) {
    auto m = read(source);
    verify(m);
    if (!m.low)
        lower(m);
    verify(m);
    return m;
}
// Independent oracle copied from the behavioral test: no optimizer code is
// shared with this evaluator. Step exhaustion is a harness failure, not trap.
struct Oracle {
    const Module& module;
    size_t fuel = 200000;
    uint64_t next_slot = 1; // per-observation stack() ids
    std::map<uint64_t, uint64_t> memory; // per-observation store/load cells
    uint64_t run(const Function& f, const vector<uint64_t>& input, unsigned depth) {
        if (depth > 64)
            throw std::runtime_error("recursion budget");
        std::map<std::string, uint64_t> vars;
        auto bind = [&](const Params& p, const vector<uint64_t>& v) {
            for (size_t i = 0; i < p.size(); ++i)
                vars[p[i].name] = v.at(i);
        };
        bind(f.params, input);
        auto get = [&](const Value& v) {
            return v.text.starts_with('%') ? vars.at(v.text) : std::stoull(v.text);
        };
        auto args = [&](const vector<Value>& a) {
            vector<uint64_t> out;
            for (auto& v : a)
                out.push_back(get(v));
            return out;
        };
        auto signed_value = [](uint64_t v, unsigned w) -> int64_t {
            if (w == 0 || w >= 64)
                return static_cast<int64_t>(v);
            v &= (uint64_t{1} << w) - 1;
            if (v & (uint64_t{1} << (w - 1)))
                return static_cast<int64_t>(v) - (static_cast<int64_t>(1) << w);
            return static_cast<int64_t>(v);
        };
        auto compute = [&](const Binding& b) {
            auto a = args(b.args);
            if (b.op.starts_with('@'))
                for (auto& callee : module.functions)
                    if (callee.name == b.op)
                        return run(callee, a, depth + 1);
            if (b.op == "eq")
                return uint64_t(a[0] == a[1]);
            if (b.op == "ult")
                return uint64_t(a[0] < a[1]);
            if (b.op == "slt")
                return uint64_t(signed_value(a[0], b.width) < signed_value(a[1], b.width));
            if (b.op == "and")
                return a[0] & a[1];
            if (b.op == "or")
                return a[0] | a[1];
            if (b.op == "xor")
                return a[0] ^ a[1];
            if (b.op == "shl" || b.op == "sar" || b.op == "shr") {
                uint64_t m = b.width >= 64 ? ~uint64_t{0} : ((uint64_t{1} << b.width) - 1);
                uint64_t n = a[1] & m;
                if (b.op == "shl")
                    return n >= b.width ? 0 : (a[0] << n) & m;
                if (b.op == "shr")
                    return n >= b.width ? 0 : (a[0] & m) >> n;
                return n >= b.width ? (signed_value(a[0], b.width) < 0 ? m : 0)
                                    : (uint64_t)(signed_value(a[0], b.width) >> n) & m;
            }
            uint64_t w = b.args[0].text.starts_with('%') ? b.width : b.width;
            uint64_t mask = w == 64 ? ~uint64_t{0} : ((uint64_t{1} << w) - 1);
            if (b.op == "add")
                return (a[0] + a[1]) & mask;
            if (b.op == "sub")
                return (a[0] - a[1]) & mask;
            if (b.op == "mul")
                return (a[0] * a[1]) & mask;
            if (b.op == "trunc")
                return a[0] & mask;
            if (b.op == "zext" || b.op == "sext")
                return a[0]; // values stay pre-masked in vars
            if (b.op == "stack")
                return next_slot++;
            if (b.op == "store") {
                memory[a[0]] = a[1];
                return a[1];
            }
            if (b.op == "load") {
                auto found = memory.find(a[0]);
                return found == memory.end() ? 0 : found->second;
            }
            if (b.op == "select")
                return a[0] ? a[1] : a[2]; // C13: the condition is i1
            if (b.op == "addr") {
                // C4: `addr base, index, scale` is `base + index*scale`, so it
                // lands on the same cell key as the byte-offset form the
                // multiply would have produced.
                uint64_t off = a.size() > 2 ? a[1] * a[2] : a[1];
                return (a[0] << 16) ^ (off & 0xFFFF);
            }
            throw std::runtime_error("unknown primitive: " + b.op);
        };
        std::map<std::string, std::pair<size_t, const Params*>> targets;
        if (module.low)
            for (size_t i = 0; i < f.blocks.size(); ++i)
                targets[f.blocks[i].label] = {i, &f.blocks[i].params};
        size_t pc = 0;
        auto jump = [&](const std::string& label, const vector<uint64_t>& a) {
            auto t = targets.at(label);
            pc = t.first;
            bind(*t.second, a);
        };
        while (fuel--) {
            auto& b = f.blocks.at(pc);
            for (auto& inst : b.bindings)
                vars[inst.name] = compute(inst);
            auto& e = b.end;
            if (e.kind == Kind::Branch) {
                auto& edge = e.edges.at(get(e.value) ? 0 : 1);
                jump(edge.label, args(edge.args));
            } else if (e.kind == Kind::Jump) {
                jump(e.edges.at(0).label, args(e.edges.at(0).args));
            } else if (e.kind == Kind::If)
                pc = get(e.value) ? e.first : e.second;
            else if (e.kind == Kind::Join) {
                targets[e.dest] = {e.first, &e.params};
                pc = e.second;
            } else if (e.kind == Kind::Cut) {
                if (e.dest == f.exit)
                    return get(e.value);
                jump(e.dest, {get(e.value)}); // cut-to-join transfer
            }
            else if (e.kind == Kind::Return)
                return get(e.value);
            else if (e.kind == Kind::Trap)
                throw std::out_of_range("trap");
        }
        throw std::runtime_error("step budget");
    }
};
std::optional<uint64_t> result(const Module& m, const std::vector<uint64_t>& args,
                               const std::string& name = "@f") {
    Oracle o{m};
    for (const auto& f : m.functions)
        if (f.name == name)
            try {
                return o.run(f, args, 0);
            } catch (const std::out_of_range&) {
                return {};
            }
    throw std::runtime_error("missing function " + name);
}
std::string module_text(const std::string& body, bool low = true) {
    if (low)
        return "lair 4.0;module @m{fn @f(%x:i8)->i8{^entry:" + body + "}}";
    return "air 4.0;module @m{def @f(%x:i8)->i8 as ^r{" + body + "}}";
}
std::string function_text(const std::string& f, bool low = true) {
    if (low)
        return "lair 4.0;module @m{" + f + "}";
    return "air 4.0;module @m{" + f + "}";
}
size_t cases = 0, checks = 0;

// Dependency depth in bindings, measured on the optimized module itself: no
// optimizer internals are consulted, so a pass that "reports" rebalancing
// without doing it cannot pass.
size_t max_depth(const Module& m, const std::string& fn) {
    std::map<std::string, size_t> depth;
    size_t worst = 0;
    for (const auto& f : m.functions) {
        if (f.name != fn)
            continue;
        for (const auto& block : f.blocks)
            for (const auto& inst : block.bindings) {
                size_t d = 1;
                for (const auto& arg : inst.args) {
                    auto found = depth.find(arg.text);
                    if (found != depth.end())
                        d = std::max(d, found->second + 1);
                }
                depth[inst.name] = d;
                worst = std::max(worst, d);
            }
    }
    return worst;
}

// Which blocks hold a binding for `op`, in program order. Placement is the
// metric for loop-invariant motion: the count is identical either way.
std::vector<std::string> op_blocks(const Module& m, const std::string& fn,
                                   const std::string& op) {
    std::vector<std::string> labels;
    for (const auto& f : m.functions) {
        if (f.name != fn)
            continue;
        for (const auto& b : f.blocks)
            for (const auto& inst : b.bindings)
                if (inst.op == op)
                    labels.push_back(b.label);
    }
    return labels;
}

// How many bindings in one function name `op`. Load reuse is invisible to the
// size gate (a dropped binding is already charged inside the budget), so C6
// observes the count directly instead of inferring it.
size_t count_op(const Module& m, const std::string& fn, const std::string& op) {
    size_t n = 0;
    for (const auto& f : m.functions)
        if (f.name == fn)
            for (const auto& b : f.blocks)
                for (const auto& inst : b.bindings)
                    n += inst.op == op ? 1 : 0;
    return n;
}

// How many blocks one function has. Branch-to-select conversion is a control
// flow win before it is a binding win: the join it leaves behind has one
// predecessor and the block pass threads it away.
size_t count_blocks(const Module& m, const std::string& fn) {
    for (const auto& f : m.functions)
        if (f.name == fn)
            return f.blocks.size();
    return 0;
}

// How many blocks in one function end in a given transfer. A branch is a
// terminator, not a binding, so `count_op` cannot see it.
size_t count_ends(const Module& m, const std::string& fn, Kind kind) {
    size_t n = 0;
    for (const auto& f : m.functions)
        if (f.name == fn)
            for (const auto& b : f.blocks)
                n += b.end.kind == kind ? 1 : 0;
    return n;
}

// How many bindings in one function name `op` with exactly `arity` operands.
// C4's scaled address is the same opcode with one more operand, so the arity is
// what tells the two forms apart.
size_t count_arity(const Module& m, const std::string& fn, const std::string& op, size_t arity) {
    size_t n = 0;
    for (const auto& f : m.functions)
        if (f.name == fn)
            for (const auto& b : f.blocks)
                for (const auto& inst : b.bindings)
                    n += inst.op == op && inst.args.size() == arity ? 1 : 0;
    return n;
}

// A literal whose bit pattern stays in range for `width`.
std::string val_operand(unsigned width) {
    static std::mt19937_64 pick(0x11A1B2);
    if (width >= 64)
        return std::to_string(pick());
    return std::to_string(pick() % (uint64_t{1} << width));
}

// invariant() observes an i8 program at all 256 inputs; this one observes any
// width at random full-range inputs and optionally pins the result depth.
void invariant_width(const std::string& source, unsigned width, size_t expect_depth = 0) {
    auto baseline = lower(source);
    auto optimized = baseline;
    auto report = optimize(optimized, {10000000, 1000000});
    auto again = write(optimized);
    auto round = read(again);
    verify(round);
    if (write(round) != again)
        throw std::runtime_error("unstable optimized print: " + again);
    if (expect_depth && max_depth(optimized, "@f") > expect_depth)
        throw std::runtime_error("depth " + std::to_string(max_depth(optimized, "@f")) +
                                 " exceeds " + std::to_string(expect_depth) + "\n" + again);
    std::mt19937_64 random(0x1CE1CE + width);
    for (size_t k = 0; k < 64; ++k) {
        std::vector<uint64_t> args;
        for (size_t i = 0; i < 2; ++i) {
            uint64_t v = random();
            if (width < 64)
                v %= (uint64_t{1} << width);
            args.push_back(v);
        }
        if (result(baseline, args) != result(optimized, args))
            throw std::runtime_error("optimizer changed a result at width " +
                                     std::to_string(width) + "\n" + again);
        ++checks;
    }
    if (report.work > 10000000)
        throw std::runtime_error("default budget exhausted at width " +
                                 std::to_string(width));
    ++cases;
}

void invariant(const std::string& source) {
    auto optimized = lower(source);
    auto baseline = optimized;
    auto report = optimize(optimized, {10000000, 1000000});
    auto again = write(optimized);
    auto round = read(again);
    verify(round);
    if (write(round) != again)
        throw std::runtime_error("unstable optimized print: " + again);
    for (uint64_t x = 0; x < 256; ++x) {
        auto a = result(baseline, {x});
        auto b = result(optimized, {x});
        if (a != b)
            throw std::runtime_error("optimizer changed result at " + std::to_string(x) + ": " +
                                     source + "\n" + again);
        ++checks;
    }
    if (report.work > 10000000 ||
        report.changed != (report.folded || report.propagated || report.removed ||
                           report.branches || report.reused || report.reassociated ||
                           report.forwarded || report.threaded || report.beta ||
                           report.joinparams || report.deadjoins || report.traps ||
                           report.merged || report.factored || report.egraph ||
                           report.hoisted || report.scaled || report.selected ||
                           report.inlined || report.distributed))
        throw std::runtime_error("bad optimize report: work=" + std::to_string(report.work) +
                                 " changed=" + std::to_string(report.changed) +
                                 " folded=" + std::to_string(report.folded) +
                                 " propagated=" + std::to_string(report.propagated) +
                                 " removed=" + std::to_string(report.removed) +
                                 " branches=" + std::to_string(report.branches) +
                                 " reused=" + std::to_string(report.reused) +
                                 " reassoc=" + std::to_string(report.reassociated) +
                                 " forwarded=" + std::to_string(report.forwarded) +
                                 " threaded=" + std::to_string(report.threaded) +
                                 " beta=" + std::to_string(report.beta) +
                                 " joinparams=" + std::to_string(report.joinparams) +
                                 " deadjoins=" + std::to_string(report.deadjoins) +
                                 " traps=" + std::to_string(report.traps) +
                                 " merged=" + std::to_string(report.merged) +
                                 " factored=" + std::to_string(report.factored) +
                                 " egraph=" + std::to_string(report.egraph) +
                                 " hoisted=" + std::to_string(report.hoisted) +
                                 " scaled=" + std::to_string(report.scaled) +
                                 " selected=" + std::to_string(report.selected) +
                                 " inlined=" + std::to_string(report.inlined) +
                                 " distributed=" + std::to_string(report.distributed) +
                                 " src=" + source);
    ++cases;
}
} // namespace
int main() {
    try {
        // AIR stays structured through its first optimization pass. Constant
        // propagation and commutative CSE are observed against the independent
        // AIR evaluator before any lowering takes place.
        for (const auto& body : {
                 "let %a = add(200:i8, 100:i8); let %b = mul(%a, 3:i8); <%b | ^r>",
                 "let %a = add(%x, 0:i8); let %b = add(%x, 1:i8); "
                 "let %c = add(%a, 1:i8); let %d = add(%x, 1:i8); "
                 "let %e = mul(%c, %d); <%e | ^r>",
                 "let %c = eq(%x, 0:i8); if %c {let %a = add(0:i8, 4:i8); "
                 "<%a | ^r>} else {let %b = mul(1:i8, 5:i8); <%b | ^r>}",
                 "let %one = add(0:i8, 1:i8); join ^k(%v:i8) {<%v | ^r>} "
                 "in {<%one | ^k>}"}) {
            auto source = function_text(std::string("def @f(%x:i8)->i8 as ^r{") + body + "}", false);
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize_air(optimized);
            verify(optimized);
            if (!report.changed || report.exhausted)
                throw std::runtime_error("AIR optimization did not complete");
            for (uint64_t x = 0; x < 256; ++x) {
                std::optional<uint64_t> ro, rp;
                try { ro = result(original, {x}); }
                catch (const std::exception& e) {
                    throw std::runtime_error(std::string("ORIGINAL threw: ") + e.what() + "\n" + write(original)); }
                try { rp = result(optimized, {x}); }
                catch (const std::exception& e) {
                    throw std::runtime_error(std::string("OPTIMIZED threw: ") + e.what() + "\n" + write(optimized)); }
                if (ro != rp)
                    throw std::runtime_error("AIR optimization changed an observation");
                ++checks;
            }
            auto low = optimized;
            lower(low);
            verify(low);
            ++cases;
        }
        // Deterministic generated AIR expression DAGs exercise combinations
        // beyond the hand-written fold/CSE/reassociation cases above.
        {
            std::mt19937_64 random(0xA14F04);
            const std::array<std::string, 3> operations = {"add", "sub", "mul"};
            for (size_t sample = 0; sample < 48; ++sample) {
                std::string body;
                for (size_t i = 0; i < 10; ++i) {
                    auto operand = [&]() {
                        auto choice = random() % (i + 2);
                        if (choice == 0)
                            return std::string("%x");
                        if (choice <= i)
                            return "%v" + std::to_string(choice - 1);
                        return std::to_string(random() & 255) + ":i8";
                    };
                    body += "let %v" + std::to_string(i) + "=" +
                            operations[random() % operations.size()] + "(" + operand() + "," +
                            operand() + ");";
                }
                body += "<%v9|^r>";
                auto source = function_text("def @f(%x:i8)->i8 as ^r{" + body + "}", false);
                auto original = read(source);
                verify(original);
                auto optimized = original;
                auto report = optimize_air(optimized);
                if (report.exhausted)
                    throw std::runtime_error("generated AIR optimization exhausted default budget");
                verify(optimized);
                for (uint64_t x = 0; x < 256; ++x) {
                    if (result(original, {x}) != result(optimized, {x}))
                        throw std::runtime_error("generated AIR optimization changed result");
                    ++checks;
                }
                ++cases;
            }
        }
        {
            auto source = function_text(
                "def @f(%x:i8,%c:i1)->i8 as ^r{let %outer=add(%x,1:i8); "
                "if %c{<%outer|^r>} else {<%outer|^r>}}", false);
            auto original = read(source);
            verify(original);
            auto optimized = original;
            optimize_air(optimized);
            verify(optimized);
            auto text = write(optimized);
            if (text.find("%outer") == std::string::npos)
                throw std::runtime_error("AIR optimizer removed a binding captured by child scopes");
            for (uint64_t x = 0; x < 256; ++x)
                for (uint64_t c = 0; c < 2; ++c) {
                    if (result(original, {x, c}) != result(optimized, {x, c}))
                        throw std::runtime_error("AIR child-scope optimization changed a result");
                    ++checks;
                }
            ++cases;
        }
        {
            auto source = function_text(
                "def @f(%x:i8)->i8 as ^r{let %a=add(%x,250:i8); "
                "let %b=add(20:i8,%a); <%b|^r>}", false);
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize_air(optimized);
            if (!report.reassociated)
                throw std::runtime_error("AIR wrapping addition did not reassociate");
            for (uint64_t x = 0; x < 256; ++x) {
                if (result(original, {x}) != result(optimized, {x}))
                    throw std::runtime_error("AIR reassociation changed an observation");
                ++checks;
            }
            ++cases;
        }
        {
            // C0 regression (HTP exp18/exp24): a failed reassociation search
            // must not match previous[0]. The loop header's rhs
            // `add(%n, 2^63)` looks up %n among prior bindings, misses, and
            // — before the fix — rewrote against the unrelated lhs
            // `add(%i_1, 2^63)`, which simplify then folded to `%i_1`; the
            // header compare became `ult(i+2^63, i)` (false), and the whole
            // runtime-bound loop optimized away to `ret 0` — invisible to
            // structural verify.
            auto source = function_text(
                "def @f(%n:i64)->i64 as ^done{join ^j(%acc:i64,%i:i64){<%acc|^done>} in {"
                "join ^loop(%a:i64,%b:i64){"
                "let %lhs=add(%b,9223372036854775808:i64);"
                "let %rhs=add(%n,9223372036854775808:i64);"
                "let %c=ult(%lhs,%rhs);"
                "if %c{let %a2=add(%a,%b);let %b2=add(%b,1:i64);jump ^loop(%a2,%b2);}"
                "else{jump ^j(%a,%b);}}"
                "in {jump ^loop(0:i64,0:i64);}}}",
                false);
            auto original = read(source);
            verify(original);
            auto optimized = original;
            optimize_air(optimized);
            verify(optimized);
            auto low = optimized;
            lower(low);
            verify(low);
            optimize(low, {10000000, 1000000});
            verify(low);
            for (uint64_t n = 0; n < 64; ++n) {
                if (result(original, {n}) != result(low, {n}))
                    throw std::runtime_error(
                        "C0: runtime-bound loop deleted or corrupted (sum 0..n-1, n=" +
                        std::to_string(n) + ")\n" + write(low));
                ++checks;
            }
            ++cases;
        }
        {
            auto source = function_text(
                "def @g(%y:i8)->i8 as ^gr{let %z=add(%y,1:i8);<%z|^gr>} "
                "def @f(%x:i8)->i8 as ^r{let %call=call @g(%x); "
                "let %dead=add(%x,%x); let %chain=mul(%dead,3:i8); <%call|^r>}", false);
            auto original = read(source);
            verify(original);
            auto optimized = original;
            optimize_air(optimized);
            auto optimized_text = write(optimized);
            if (optimized_text.find("call @g") == std::string::npos)
                throw std::runtime_error("AIR optimizer removed a potentially effectful call");
            if (optimized_text.find("%dead") != std::string::npos ||
                optimized_text.find("%chain") != std::string::npos)
                throw std::runtime_error("AIR optimizer kept an unused pure chain");
            for (uint64_t x = 0; x < 256; ++x) {
                if (result(original, {x}, "@f") != result(optimized, {x}, "@f"))
                    throw std::runtime_error("AIR call-preserving optimization changed result");
                ++checks;
            }
            ++cases;
        }
        {
            auto source = function_text("def @f(%x:i8)->i8 as ^r{let %a=add(1:i8,2:i8); "
                                        "let %b=add(%x,0:i8); < %b | ^r >}", false);
            auto untouched = read(source);
            verify(untouched);
            auto original = write(untouched);
            auto exhausted = optimize_air(untouched, {0, 100000});
            if (!exhausted.exhausted || exhausted.meter != "work" ||
                write(untouched) != original)
                throw std::runtime_error("AIR optimizer work exhaustion was not atomic");
            exhausted = optimize_air(untouched, {100000, 1});
            if (!exhausted.exhausted || exhausted.meter != "space" ||
                write(untouched) != original)
                throw std::runtime_error("AIR optimizer space exhaustion was not atomic");
            ++cases;
        }
        // C11: a flat chain of wrapping add/mul terms is spelled left-deep by
        // lowering, so its dependency depth grows with the term count while the
        // arithmetic stays one sum. Depth is measured on the OUTPUT (no
        // optimizer internals consulted) and every observation goes through the
        // same oracle as the rest of this file.
        {
            // 7 terms: 6 deep when written left-deep, 3 after (ceil(log2 7)).
            auto source =
                "lair 4.0;module @m{fn @f(%a:i64,%b:i64,%c:i64,%d:i64,%e:i64,%f:i64,%g:i64)"
                "->i64{^entry:%v0 = add %a, %b : i64; %v1 = add %v0, %c : i64; "
                "%v2 = add %v1, %d : i64; %v3 = add %v2, %e : i64; %v4 = add %v3, %f : i64; "
                "%v5 = add %v4, %g : i64; ret %v5;}}";
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (!report.reassociated)
                throw std::runtime_error("C11: a 7-term add chain was not rebalanced");
            if (max_depth(optimized, "@f") > 3)
                throw std::runtime_error("C11: balanced depth is " +
                                         std::to_string(max_depth(optimized, "@f")) +
                                         ", expected <= 3\n" + write(optimized));
            std::mt19937_64 random(0xC11C11);
            for (size_t k = 0; k < 64; ++k) {
                vector<uint64_t> args;
                for (size_t i = 0; i < 7; ++i)
                    args.push_back(random());
                if (result(original, args) != result(optimized, args))
                    throw std::runtime_error("C11: rebalancing changed an observation\n" +
                                             write(optimized));
                ++checks;
            }
            // A balanced shape is left alone: no churn between equally deep
            // spellings (the first version of the pass looped forever here).
            auto balanced = read(
                "lair 4.0;module @m{fn @f(%a:i64,%b:i64,%c:i64,%d:i64)->i64{^entry:"
                "%l = add %a, %b : i64; %r = add %c, %d : i64; %t = add %l, %r : i64; "
                "ret %t;}}");
            verify(balanced);
            auto settled = balanced;
            auto settled_report = optimize(settled, {10000000, 1000000});
            if (write(settled) != write(balanced) || settled_report.reassociated)
                throw std::runtime_error("C11: an already-balanced chain was rewritten");
            ++cases;
        }
        {
            // Rebalancing must not hide a `(x + k) - k` cancellation, which is
            // how the fold ladders remove literals: it runs only on a round
            // where nothing else moved. Gating it early left
            // legacy/tests/air3/prog/cl01_escaping_closure.pie at 199 -> 201
            // bindings, because the balanced shape separated the pair.
            auto source =
                "lair 4.0;module @m{fn @f(%a:i64,%b:i64,%c:i64)->i64{^entry:"
                "%v0 = add %a, %b : i64; %v1 = add %v0, %c : i64; "
                "%v2 = add %v1, 2 : i64; %v3 = sub %v2, 2 : i64; ret %v3;}}";
            auto original = read(source);
            verify(original);
            auto optimized = original;
            optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (write(optimized).find("sub") != std::string::npos)
                throw std::runtime_error("C11: the rebalance hid a cancellation\n" +
                                         write(optimized));
            std::mt19937_64 random(0xCA3CE1);
            for (size_t k = 0; k < 32; ++k) {
                vector<uint64_t> args = {random(), random(), random()};
                if (result(original, args) != result(optimized, args))
                    throw std::runtime_error("C11: cancellation regression changed an observation");
                ++checks;
            }
            ++cases;
        }
        // The same rewrite under the oracle at every width, with the term count
        // and opcode varying, plus the extra-use shape it must not touch.
        for (unsigned width : {8u, 16u, 32u, 64u}) {
            std::string w = std::to_string(width);
            for (size_t sample = 0; sample < 16; ++sample) {
                std::string body;
                for (size_t i = 0; i < 6; ++i) {
                    std::string op = (sample % 3 == 2) ? "mul" : "add";
                    body += "%v" + std::to_string(i) + " = " + op + " " +
                            (i == 0 ? std::string("%x, %y") : "%v" + std::to_string(i - 1) + ", " +
                                                                  val_operand(width)) +
                            " : i" + w + "; ";
                }
                body += "ret %v5;";
                invariant_width("lair 4.0;module @m{fn @f(%x:i" + w + ",%y:i" + w + ")->i" + w +
                                "{^entry:" + body + "}}", width, 3);
            }
        }
        {
            // An intermediate with a second use is a leaf: the pass may not
            // rewrite a chain through it (that would move a live definition).
            auto source =
                "lair 4.0;module @m{fn @f(%a:i64,%b:i64,%c:i64,%d:i64)->i64{^entry:"
                "%v0 = add %a, %b : i64; %v1 = add %v0, %c : i64; %keep = add %v1, 1 : i64; "
                "%v2 = add %v1, %d : i64; %v3 = add %v2, %keep : i64; ret %v3;}}";
            auto original = read(source);
            verify(original);
            auto optimized = original;
            optimize(optimized, {10000000, 1000000});
            verify(optimized);
            std::mt19937_64 random(0x5AFE11);
            for (size_t k = 0; k < 32; ++k) {
                vector<uint64_t> args = {random(), random(), random(), random()};
                if (result(original, args) != result(optimized, args))
                    throw std::runtime_error("C11: a chain through a multiply-used value "
                                             "changed an observation\n" + write(optimized));
                ++checks;
            }
            ++cases;
        }
        // C10: loop-invariant motion. Size gates cannot see this (the bindings
        // are the same before and after; only the block changes), so these
        // tests ask which block holds the value and let the oracle cover the
        // results. `n` stays small: the oracle interprets one step per
        // iteration, so a negative bound would be a harness failure.
        {
            auto source =
                "lair 4.0;module @m{fn @f(%n:i32,%k:i32)->i32{^entry:jump ^loop(%n, 0);"
                "^loop(%i:i32,%acc:i32):%stop = eq %i, 0 : i32; br %stop, ^done(), ^step();"
                "^done(): ret %acc;"
                "^step():%sq = mul %k, %k : i32;%next = sub %i, 1 : i32;"
                "%total = add %acc, %sq : i32;jump ^loop(%next, %total);}}";
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (!report.hoisted)
                throw std::runtime_error("C10: an invariant mul was not hoisted");
            if (op_blocks(optimized, "@f", "mul") != std::vector<std::string>{"^entry"})
                throw std::runtime_error("C10: the mul did not land in the preheader\n" +
                                         write(optimized));
            for (const char* op : {"sub", "add"})
                if (op_blocks(optimized, "@f", op) != std::vector<std::string>{"^step"})
                    throw std::runtime_error(std::string("C10: the counter-dependent ") + op +
                                             " left the loop\n" + write(optimized));
            for (uint64_t n = 0; n <= 10; ++n)
                for (uint64_t k : {0u, 1u, 2u, 3u, 255u}) {
                    if (result(original, {n, k}) != result(optimized, {n, k}))
                        throw std::runtime_error("C10: hoisting changed an observation\n" +
                                                 write(optimized));
                    ++checks;
                }
            // The flag proves this pass is what moved the binding, so a later
            // change cannot quietly take the credit.
            auto plain = read(source);
            auto without = optimize(plain, OptimizeBudget{.no_hoist = true});
            if (without.hoisted ||
                op_blocks(plain, "@f", "mul") != std::vector<std::string>{"^step"})
                throw std::runtime_error("C10: no_hoist did not disable the pass\n" +
                                         write(plain));
            if (result(plain, {6, 3}) != result(optimized, {6, 3}))
                throw std::runtime_error("C10: the disabled pass changed a result");
            // Hoisting is not a fixpoint oscillator: the second run is a no-op.
            auto twice = optimized;
            auto second = optimize(twice, {10000000, 1000000});
            if (second.hoisted || write(twice) != write(optimized))
                throw std::runtime_error("C10: a second run moved something again");
            ++cases;
        }
        {
            // No unique preheader (two edges enter the header from outside), so
            // nothing may move: appending to either predecessor would execute
            // the value on a path that never reaches the loop.
            auto source =
                "lair 4.0;module @m{fn @f(%c:i32,%k:i32)->i32{^entry:%cond = eq %c, 0 : i32; "
                "br %cond, ^p1(), ^p2(); ^p1(): jump ^loop(%k, 3, 0); "
                "^p2(): jump ^loop(%k, 5, 0); "
                "^loop(%kk:i32,%i:i32,%acc:i32):%stop = eq %i, 0 : i32; "
                "br %stop, ^done(), ^step(); "
                "^done(): ret %acc; ^step():%sq = mul %kk, %kk : i32;%next = sub %i, 1 : i32; "
                "%total = add %acc, %sq : i32; jump ^loop(%kk, %next, %total);}}";
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (report.hoisted || op_blocks(optimized, "@f", "mul") !=
                                       std::vector<std::string>{"^step"})
                throw std::runtime_error("C10: hoisted without a unique preheader\n" +
                                         write(optimized));
            for (uint64_t c = 0; c < 2; ++c)
                for (uint64_t k = 0; k < 4; ++k) {
                    if (result(original, {c, k}) != result(optimized, {c, k}))
                        throw std::runtime_error("C10: two-predecessor loop changed a result");
                    ++checks;
                }
            ++cases;
        }
        {
            // A call is never hoisted (it may trap or diverge), and neither is
            // a value that depends on the counter. The callee has two bindings
            // on purpose: C14 inlines one-binding callees, and this test is
            // about the call staying in the loop, not about what it computes.
            auto source =
                "lair 4.0;module @m{fn @g(%y:i32)->i32{^entry:%a = add %y, 1 : i32; "
                "%b = mul %a, %a : i32; ret %b;} "
                "fn @f(%n:i32,%k:i32)->i32{^entry:jump ^loop(%n, 0);"
                "^loop(%i:i32,%acc:i32):%stop = eq %i, 0 : i32; br %stop, ^done(), ^step();"
                "^done(): ret %acc; ^step(): %c = call @g(%k) : i32; %sq = mul %i, %i : i32; "
                "%next = sub %i, 1 : i32; %total = add %acc, %c : i32; jump ^loop(%next, %total);}}";
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (report.hoisted)
                throw std::runtime_error("C10: hoisted a call or a counter-dependent value\n" +
                                         write(optimized));
            if (op_blocks(optimized, "@f", "@g") != std::vector<std::string>{"^step"})
                throw std::runtime_error("C10: the call left the loop\n" + write(optimized));
            for (uint64_t n = 0; n <= 6; ++n)
                for (uint64_t k = 0; k < 3; ++k) {
                    if (result(original, {n, k}, "@f") != result(optimized, {n, k}, "@f"))
                        throw std::runtime_error("C10: call loop changed a result");
                    ++checks;
                }
            ++cases;
        }
        {
            // The hoisted value is consumed by the back edge itself, i.e. it
            // becomes an argument of the preheader's jump into the loop. That
            // use is dominated by the preheader, so this shape is the one that
            // proves the append point (bindings go in before the terminator).
            auto source =
                "lair 4.0;module @m{fn @f(%n:i32,%k:i32)->i32{^entry:jump ^loop(%n, %k);"
                "^loop(%i:i32,%acc:i32):%stop = eq %i, 0 : i32; br %stop, ^done(), ^step();"
                "^done(): ret %acc; ^step():%sq = mul %k, %k : i32;%next = sub %i, 1 : i32;"
                "jump ^loop(%next, %sq);}}";
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (!report.hoisted ||
                op_blocks(optimized, "@f", "mul") != std::vector<std::string>{"^entry"})
                throw std::runtime_error("C10: a back-edge operand was not hoisted\n" +
                                         write(optimized));
            for (uint64_t n = 0; n <= 10; ++n)
                for (uint64_t k : {0u, 1u, 7u, 255u}) {
                    if (result(original, {n, k}) != result(optimized, {n, k}))
                        throw std::runtime_error("C10: back-edge hoist changed a result\n" +
                                                 write(optimized));
                    ++checks;
                }
            ++cases;
        }
        // C13: a branch whose two edges pick values for one join is a value
        // choice wearing control flow. `select` says it directly, so the branch
        // goes away, the join becomes single-entry and the block pass threads
        // it out. The lab's kernels hand-rolled this shape (arithmetic select,
        // flag-mul filter, sign-flag abs) because the IR had no such op — the
        // signed-divide helper shows the same ladder in the corpus.
        {
            auto src = function_text(
                "fn @f(%c:i1,%a:i64,%b:i64)->i64{^entry: br %c, ^j(%a), ^j(%b); "
                "^j(%x:i64): ret %x;}");
            auto plain = lower(src);
            auto report = optimize(plain, OptimizeBudget{.work = 10000000, .space = 1000000, .convert_select = true});
            verify(plain);
            if (count_op(plain, "@f", "select") != 1 ||
                count_ends(plain, "@f", Kind::Branch) != 0 || count_blocks(plain, "@f") != 1 ||
                !report.selected)
                throw std::runtime_error("C13: a value-choosing branch survived\n" +
                                         write(plain));
            for (uint64_t c = 0; c < 2; ++c)
                for (uint64_t a = 0; a < 4; ++a)
                    for (uint64_t b = 0; b < 4; ++b) {
                        auto got = result(plain, {c, a, b});
                        if (got != std::optional<uint64_t>{c ? a : b})
                            throw std::runtime_error("C13: select chose the wrong value\n" +
                                                     write(plain));
                        ++checks;
                    }
            // The conversion is what moved it: the default pipeline (this pass
            // off, because each conversion costs a binding) keeps both blocks
            // and still answers the same.
            auto disabled = lower(src);
            auto off = optimize(disabled, OptimizeBudget{.work = 10000000, .space = 1000000});
            if (off.selected || count_op(disabled, "@f", "select") != 0 ||
                count_ends(disabled, "@f", Kind::Branch) != 1 ||
                count_blocks(disabled, "@f") != 2)
                throw std::runtime_error("C13: the default pipeline converted the branch\n" +
                                         write(disabled));
            for (uint64_t c = 0; c < 2; ++c)
                if (result(disabled, {c, 5, 9}) != std::optional<uint64_t>{c ? 5u : 9u})
                    throw std::runtime_error("C13: the disabled pass changed an answer");
            ++cases;
        }
        {
            // The same choice at the function's tail: both arms return. The
            // condition still has to be honoured, and the two arm blocks must
            // disappear rather than linger as dead code.
            auto src = function_text(
                "fn @f(%c:i1,%a:i64,%b:i64)->i64{^entry: br %c, ^t(), ^f(); "
                "^t(): ret %a; ^f(): ret %b;}");
            auto plain = lower(src);
            auto report = optimize(plain, OptimizeBudget{.work = 10000000, .space = 1000000, .convert_select = true});
            verify(plain);
            if (count_op(plain, "@f", "select") != 1 || count_blocks(plain, "@f") != 1 ||
                !report.selected)
                throw std::runtime_error("C13: the returning arms survived\n" + write(plain));
            for (uint64_t c = 0; c < 2; ++c)
                for (uint64_t a = 0; a < 3; ++a)
                    for (uint64_t b = 0; b < 3; ++b) {
                        if (result(plain, {c, a, b}) != std::optional<uint64_t>{c ? a : b})
                            throw std::runtime_error("C13: the tail select chose wrong\n" +
                                                     write(plain));
                        ++checks;
                    }
            // A trap arm is never converted: dropping it would drop the trap.
            auto trapped = lower(function_text(
                "fn @f(%c:i1,%a:i64,%b:i64)->i64{^entry: br %c, ^t(), ^f(); "
                "^t(): trap; ^f(): ret %a;}"));
            optimize(trapped, OptimizeBudget{.work = 10000000, .space = 1000000, .convert_select = true});
            verify(trapped);
            if (count_op(trapped, "@f", "select") != 0)
                throw std::runtime_error("C13: a trap arm became a select\n" + write(trapped));
            ++cases;
        }
        {
            // Every differing position becomes its own select, and a position
            // the two edges already agree on does not.
            auto src = function_text(
                "fn @f(%c:i1,%a:i64,%b:i64)->i64{^entry: br %c, ^j(%a, %b), ^j(%b, %a); "
                "^j(%y:i64,%z:i64): %s = add %y, %z : i64; ret %s;}");
            auto plain = lower(src);
            auto baseline = plain;
            optimize(plain, OptimizeBudget{.work = 10000000, .space = 1000000, .convert_select = true});
            verify(plain);
            if (count_op(plain, "@f", "select") != 2 ||
                count_ends(plain, "@f", Kind::Branch) != 0)
                throw std::runtime_error("C13: a two-argument join did not convert\n" +
                                         write(plain));
            std::mt19937_64 random(0x1313);
            for (size_t k = 0; k < 32; ++k) {
                vector<uint64_t> args = {random() % 2, random() % 16, random() % 16};
                if (result(plain, args) != result(baseline, args))
                    throw std::runtime_error("C13: a two-argument join changed an answer");
                ++checks;
            }
            // An arm that computes something is not converted: only values the
            // branch would have produced on both paths may be selected.
            auto computed = lower(function_text(
                "fn @f(%c:i1,%a:i64,%b:i64)->i64{^entry: br %c, ^t(), ^f(); "
                "^t(): %x = mul %a, %a : i64; ret %x; ^f(): ret %b;}"));
            optimize(computed, OptimizeBudget{.work = 10000000, .space = 1000000, .convert_select = true});
            verify(computed);
            if (count_op(computed, "@f", "select") != 0)
                throw std::runtime_error("C13: an arm with a binding was flattened\n" +
                                         write(computed));
            ++cases;
        }
        {
            // The op itself: a literal condition picks its side, equal
            // alternatives make the condition irrelevant, and two identical
            // selects are one value.
            auto picks = lower(function_text(
                "fn @f(%a:i64,%b:i64)->i64{^entry:%s = select 1, %a, %b : i64; ret %s;}"));
            optimize(picks, {10000000, 1000000});
            verify(picks);
            if (count_op(picks, "@f", "select") != 0 || count_op(picks, "@f", "load") != 0)
                throw std::runtime_error("C13: a literal condition did not fold\n" + write(picks));
            for (uint64_t a = 0; a < 4; ++a)
                if (result(picks, {a, a + 7}) != std::optional<uint64_t>{a})
                    throw std::runtime_error("C13: the folded select chose the other side");
            auto same = lower(function_text(
                "fn @f(%c:i1,%a:i64)->i64{^entry:%s = select %c, %a, %a : i64; ret %s;}"));
            optimize(same, {10000000, 1000000});
            verify(same);
            if (count_op(same, "@f", "select") != 0)
                throw std::runtime_error("C13: equal alternatives kept the select\n" +
                                         write(same));
            auto twice = lower(function_text(
                "fn @f(%c:i1,%a:i64,%b:i64)->i64{^entry:%s = select %c, %a, %b : i64; "
                "%t = select %c, %a, %b : i64; %u = add %s, %t : i64; ret %u;}"));
            optimize(twice, {10000000, 1000000});
            verify(twice);
            if (count_op(twice, "@f", "select") != 1)
                throw std::runtime_error("C13: two identical selects were kept\n" + write(twice));
            for (uint64_t c = 0; c < 2; ++c)
                if (result(twice, {c, 3, 8}) != std::optional<uint64_t>{c ? 6u : 16u})
                    throw std::runtime_error("C13: commoned selects changed an answer");
            ++cases;
        }
        // C4: `xs[i]` lowers to `mul i, 8` + `addr base, product`, so every
        // runtime-indexed access pays a scaling multiply. The scaled form
        // `addr base, i, 8` says the same thing in one operation. The rewrite is
        // judged two ways, because either alone is a lie: structurally (the
        // multiply is gone and the address carries the element size) and against
        // the independent oracle, which reads the cell the multiply produced.
        {
            auto src =
                "lair 4.0;module @m{"
                "fn @f(%b:ptr,%i:i64)->i64{^entry:%m = mul %i, 8 : i64; "
                "%a = addr %b, %m : ptr; %l = load %a : i64; %s = add %l, %l : i64; ret %s;}"
                "fn @g(%x:i64,%i:i64)->i64{^entry:%b = stack 64 : ptr; "
                "%q = addr %b, %i, 8 : ptr; %st = store %q, %x : i64; "
                "%r = call @f(%b, %i) : i64; ret %r;}}";
            auto plain = lower(src);
            auto report = optimize(plain, {10000000, 1000000});
            verify(plain);
            if (count_arity(plain, "@f", "mul", 2) != 0 || count_arity(plain, "@f", "addr", 3) != 1 ||
                count_arity(plain, "@f", "addr", 2) != 0)
                throw std::runtime_error("C4: the scaling multiply survived\n" + write(plain));
            if (!report.scaled)
                throw std::runtime_error("C4: the fold was not reported");
            for (uint64_t x = 0; x < 8; ++x)
                for (uint64_t i = 0; i < 8; ++i) {
                    auto got = result(plain, {x, i}, "@g");
                    if (got != std::optional<uint64_t>{2 * x})
                        throw std::runtime_error("C4: the scaled address reads another cell\n" +
                                                 write(plain));
                    ++checks;
                }
            // The pass is what moved it: with `no_scale` the multiply and the
            // byte-offset address come back, and the answers do not move.
            auto disabled = lower(src);
            auto off = optimize(disabled, OptimizeBudget{.no_scale = true});
            if (off.scaled || count_arity(disabled, "@f", "mul", 2) != 1 ||
                count_arity(disabled, "@f", "addr", 3) != 0)
                throw std::runtime_error("C4: no_scale did not disable the fold\n" +
                                         write(disabled));
            for (uint64_t x = 0; x < 4; ++x)
                if (result(disabled, {x, 3}, "@g") != std::optional<uint64_t>{2 * x})
                    throw std::runtime_error("C4: the disabled pass changed an answer");
            auto second = optimize(plain, {10000000, 1000000});
            if (second.scaled || write(plain).find("addr %b, %i, 8") == std::string::npos)
                throw std::runtime_error("C4: a second run moved the address again");
            ++cases;
        }
        {
            // The motivating shape: a loop indexing an array with the counter.
            // One multiply per iteration, and every iteration pays it. The
            // oracle runs the loop for n=0..8 through a caller that seeds the
            // first cell, so an off-by-one address would change the answer.
            auto src =
                "lair 4.0;module @m{"
                "fn @f(%b:ptr,%n:i64)->i64{^entry:jump ^loop(0, 0);"
                "^loop(%i:i64,%acc:i64): %c = slt %i, %n : i64; br %c, ^body(), ^done();"
                "^body(): %m = mul %i, 8 : i64; %a = addr %b, %m : ptr; %l = load %a : i64; "
                "%s = add %acc, %l : i64; %k = add %i, 1 : i64; jump ^loop(%k, %s);"
                "^done(): ret %acc;}"
                "fn @g(%x:i64,%n:i64)->i64{^entry:%b = stack 64 : ptr; "
                "%q = addr %b, 0, 8 : ptr; %st = store %q, %x : i64; "
                "%r = call @f(%b, %n) : i64; ret %r;}}";
            auto plain = lower(src);
            auto baseline = plain;
            optimize(plain, {10000000, 1000000});
            verify(plain);
            if (count_arity(plain, "@f", "mul", 2) != 0 ||
                count_arity(plain, "@f", "addr", 3) != 1)
                throw std::runtime_error("C4: a loop's index multiply survived\n" + write(plain));
            for (uint64_t x = 0; x < 4; ++x)
                for (uint64_t n = 0; n < 9; ++n) {
                    if (result(plain, {x, n}, "@g") != result(baseline, {x, n}, "@g"))
                        throw std::runtime_error("C4: the loop changed an observation\n" +
                                                 write(plain));
                    if (result(plain, {x, n}, "@g") != std::optional<uint64_t>{n ? x : 0})
                        throw std::runtime_error("C4: the loop reads another cell");
                    ++checks;
                }
            ++cases;
        }
        {
            // Only a 64-bit product folds. Below 64 the multiply truncates the
            // product while the scaled form computes `index*scale` in the
            // index's own width, so a narrow multiply would move the address of
            // a large index — it stays, multiply and all.
            auto src = function_text(
                "fn @f(%b:ptr,%x:i64)->i64{^entry:%t = trunc %x : i32; %m = mul %t, 8 : i32; "
                "%a = addr %b, %m : ptr; %l = load %a : i64; ret %l;}");
            auto plain = lower(src);
            auto report = optimize(plain, {10000000, 1000000});
            verify(plain);
            if (report.scaled || count_arity(plain, "@f", "addr", 2) != 1 ||
                count_arity(plain, "@f", "mul", 2) != 1)
                throw std::runtime_error("C4: a narrow product was folded into the address\n" +
                                         write(plain));
            ++cases;
        }
        {
            // A multiply with a second user keeps its binding: the address is no
            // worse off for the fold, and the arithmetic still needs the product.
            auto src = function_text(
                "fn @f(%b:ptr,%i:i64)->i64{^entry:%m = mul %i, 8 : i64; %a = addr %b, %m : ptr; "
                "%l = load %a : i64; %k = add %m, %i : i64; %s = add %l, %k : i64; ret %s;}");
            auto plain = lower(src);
            auto baseline = plain;
            optimize(plain, {10000000, 1000000});
            verify(plain);
            if (count_arity(plain, "@f", "mul", 2) != 1 ||
                count_arity(plain, "@f", "addr", 3) != 1)
                throw std::runtime_error("C4: a multiply-used product was dropped\n" + write(plain));
            std::mt19937_64 random(0xC4C4C4);
            for (size_t k = 0; k < 32; ++k) {
                vector<uint64_t> args = {random() % 8, random() % 8};
                if (result(plain, args, "@f") != result(baseline, args, "@f"))
                    throw std::runtime_error("C4: a shared product changed an answer");
                ++checks;
            }
            ++cases;
        }
        {
            // The scale is part of the address identity: two reads of one scaled
            // address are one load, and the same index at another element size is
            // another address. The caller seeds both cells, so a mistaken merge
            // shows up as a wrong sum.
            auto same = function_text(
                "fn @f(%b:ptr,%i:i64)->i64{^entry:%a0 = addr %b, %i, 8 : ptr; "
                "%l0 = load %a0 : i64; %a1 = addr %b, %i, 8 : ptr; %l1 = load %a1 : i64; "
                "%s = add %l0, %l1 : i64; ret %s;}");
            auto one = lower(same);
            optimize(one, {10000000, 1000000});
            verify(one);
            if (count_op(one, "@f", "load") != 1 || count_arity(one, "@f", "addr", 3) != 1)
                throw std::runtime_error("C4: two reads of one scaled address kept both loads\n" +
                                         write(one));
            auto different = function_text(
                "fn @f(%b:ptr,%i:i64)->i64{^entry:%a0 = addr %b, %i, 8 : ptr; "
                "%l0 = load %a0 : i64; %a1 = addr %b, %i, 4 : ptr; %l1 = load %a1 : i64; "
                "%s = add %l0, %l1 : i64; ret %s;}");
            auto two = lower(different);
            optimize(two, {10000000, 1000000});
            verify(two);
            if (count_op(two, "@f", "load") != 2)
                throw std::runtime_error("C4: two element sizes of one index were merged\n" +
                                         write(two));
            ++cases;
        }
        // C6: one redundant load is one value, whether its address came from a
        // `stack` slot or from a pointer the pass cannot resolve. Until C6 the
        // resolver refused every non-`stack` base, so the emitter's spelling of
        // `p.x * p.x` — two `addr`s and two `load`s per field — kept all four
        // loads. The fixtures allocate the object in `@g` and pass its address,
        // so the oracle reads real memory on both sides of the rewrite.
        {
            const std::string aos =
                "lair 4.0;module @m{"
                "fn @f(%p:ptr)->i64{^entry:%a0 = addr %p, 0 : ptr; %l0 = load %a0 : i64; "
                "%a1 = addr %p, 0 : ptr; %l1 = load %a1 : i64; "
                "%a2 = addr %p, 8 : ptr; %l2 = load %a2 : i64; "
                "%a3 = addr %p, 8 : ptr; %l3 = load %a3 : i64; "
                "%m0 = mul %l0, %l1 : i64; %m1 = mul %l2, %l3 : i64; "
                "%s = add %m0, %m1 : i64; ret %s;}"
                "fn @g(%x:i64,%y:i64)->i64{^entry:%b = stack 16 : ptr; %z = addr %b, 0 : ptr; "
                "%q = addr %b, 8 : ptr; %s0 = store %z, %x : i64; %s1 = store %q, %y : i64; %r = call @f(%b) : i64; ret %r;}}";
            auto plain = lower(aos);
            auto optimized = lower(aos);
            auto report = optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (count_op(plain, "@f", "load") != 4)
                throw std::runtime_error("C6: the fixture does not start with four loads");
            if (count_op(optimized, "@f", "load") != 2 ||
                count_op(optimized, "@f", "addr") != 2)
                throw std::runtime_error("C6: repeated loads through a pointer survived\n" +
                                         write(optimized));
            if (!report.forwarded)
                throw std::runtime_error("C6: no load was reported as reused");
            for (uint64_t x = 0; x < 16; ++x)
                for (uint64_t y = 0; y < 16; ++y) {
                    auto got = result(optimized, {x, y}, "@g");
                    if (got != result(plain, {x, y}, "@g"))
                        throw std::runtime_error("C6: load reuse changed an observation\n" +
                                                 write(optimized));
                    if (got != std::optional<uint64_t>{x * x + y * y})
                        throw std::runtime_error("C6: the fixture does not compute x*x+y*y");
                    ++checks;
                }
            // `no_mem` disables the reuse: the four loads come back and the
            // module still answers the same.
            auto disabled = lower(aos);
            optimize(disabled, {10000000, 1000000, false, /*no_mem=*/true});
            if (count_op(disabled, "@f", "load") != 4)
                throw std::runtime_error("C6: no_mem did not disable load reuse\n" +
                                         write(disabled));
            for (uint64_t x = 0; x < 16; ++x)
                if (result(disabled, {x, x + 1}, "@g") != std::optional<uint64_t>{x * x + (x + 1) * (x + 1)})
                    throw std::runtime_error("C6: the disabled pass changed an observation");
            ++cases;
        }
        {
            // Resolving an unknown base must not make the pass assume that
            // address did not change. A store through a second opaque pointer
            // may alias the first and a call may write anywhere, so both keep
            // the second load. The same shape with the alias removed (the last
            // entry) reuses it, so the fixtures themselves are the control.
            auto agrees = [&](const std::string& source, const std::string& entry, size_t nargs,
                              size_t expect_loads) {
                auto plain = lower(source);
                auto optimized = lower(source);
                optimize(optimized, {10000000, 1000000});
                verify(optimized);
                if (count_op(optimized, "@f", "load") != expect_loads)
                    throw std::runtime_error("C6: expected " + std::to_string(expect_loads) +
                                             " loads, found " +
                                             std::to_string(count_op(optimized, "@f", "load")) +
                                             "\n" + write(optimized));
                std::mt19937_64 random(0xC6C6C6);
                for (size_t k = 0; k < 32; ++k) {
                    std::vector<uint64_t> args;
                    for (size_t i = 0; i < nargs; ++i)
                        args.push_back(random() % 16);
                    auto before = result(plain, args, entry);
                    auto after = result(optimized, args, entry);
                    if (before != after)
                        throw std::runtime_error("C6: a barrier was crossed\n" + write(optimized));
                    ++checks;
                }
                ++cases;
            };
            // 1: a store through `%q` may write `%p`'s cell — the second load
            //    stays, and the pair still sees `x` then `9`.
            agrees("lair 4.0;module @m{"
                   "fn @f(%p:ptr,%q:ptr)->i64{^entry:%a0 = addr %p, 0 : ptr; "
                   "%l0 = load %a0 : i64; %a1 = addr %q, 0 : ptr; %st = store %a1, 9 : i64; "
                   "%a2 = addr %p, 0 : ptr; %l1 = load %a2 : i64; "
                   "%s = add %l0, %l1 : i64; ret %s;}"
                   "fn @g(%x:i64)->i64{^entry:%b = stack 8 : ptr; %z = addr %b, 0 : ptr; "
                   "%s0 = store %z, %x : i64; %r = call @f(%b, %b) : i64; ret %r;}}",
                   "@g", 1, 2);
            // 2: a call may write anywhere, so it clears the evidence too.
            // The callee has two bindings so C14 leaves the call in place: the
            // barrier this test exercises is the call, not the body.
            agrees("lair 4.0;module @m{"
                   "fn @h(%x:i64)->i64{^entry:%t = add %x, 1 : i64; %u = mul %t, %t : i64; "
                   "ret %u;}"
                   "fn @f(%p:ptr)->i64{^entry:%a0 = addr %p, 0 : ptr; %l0 = load %a0 : i64; "
                   "%c = call @h(%l0) : i64; %a1 = addr %p, 0 : ptr; %l1 = load %a1 : i64; "
                   "%s = add %l0, %l1 : i64; ret %s;}"
                   "fn @g(%x:i64)->i64{^entry:%b = stack 8 : ptr; %z = addr %b, 0 : ptr; "
                   "%s0 = store %z, %x : i64; %r = call @f(%b) : i64; ret %r;}}",
                   "@g", 1, 2);
            // 3: two different dynamic offsets are two addresses.
            agrees("lair 4.0;module @m{"
                   "fn @f(%p:ptr,%i:i64,%j:i64)->i64{^entry:%a0 = addr %p, %i : ptr; "
                   "%l0 = load %a0 : i64; %a1 = addr %p, %j : ptr; %l1 = load %a1 : i64; "
                   "%s = add %l0, %l1 : i64; ret %s;}"
                   "fn @g(%x:i64,%i:i64,%j:i64)->i64{^entry:%b = stack 64 : ptr; "
                   "%q0 = addr %b, %i : ptr; %s0 = store %q0, %x : i64; "
                   "%q1 = addr %b, %j : ptr; %s1 = store %q1, 7 : i64; "
                   "%r = call @f(%b, %i, %j) : i64; ret %r;}}",
                   "@g", 3, 2);
            // 4: the same dynamic offset twice is one address — the pass keys
            //    on the offset's name, and SSA makes that name its identity.
            agrees("lair 4.0;module @m{"
                   "fn @f(%p:ptr,%i:i64)->i64{^entry:%a0 = addr %p, %i : ptr; "
                   "%l0 = load %a0 : i64; %a1 = addr %p, %i : ptr; %l1 = load %a1 : i64; "
                   "%s = add %l0, %l1 : i64; ret %s;}"
                   "fn @g(%x:i64,%i:i64)->i64{^entry:%b = stack 64 : ptr; "
                   "%q0 = addr %b, %i : ptr; %s0 = store %q0, %x : i64; "
                   "%r = call @f(%b, %i) : i64; ret %r;}}",
                   "@g", 2, 1);
        }
        // C1/C3 under the same differential oracle. The six native bitwise and
        // shift ops plus the signed compare landed 2026-12-25 with pinned
        // semantics (signed `>>` is `sar`/floor division, a shift amount at or
        // past the width saturates to 0 or the sign fill); their folds are
        // exactly where the optimizer and the interpreter could disagree.
        {
            std::mt19937_64 random(0x03C1C3);
            const std::array<std::string, 8> operations = {"add", "sub", "mul", "and",
                                                           "or",  "xor", "shl", "sar"};
            for (size_t sample = 0; sample < 96; ++sample) {
                std::string body;
                for (size_t i = 0; i < 8; ++i) {
                    auto operand = [&]() {
                        auto choice = random() % (i + 2);
                        if (choice == 0)
                            return std::string("%x");
                        if (choice <= i)
                            return "%v" + std::to_string(choice - 1);
                        return std::to_string(random() & 255);
                    };
                    const auto& op = operations[random() % operations.size()];
                    std::string lhs = operand();
                    // 0..10 spans shift-by-0, by-width-1 and past the width.
                    std::string rhs = op == "shl" || op == "sar" || op == "shr"
                                              ? std::to_string(random() % 11)
                                              : operand();
                    body += "%v" + std::to_string(i) + " = " + op + " " + lhs + ", " + rhs +
                            " : i8; ";
                }
                body += "ret %v7;";
                invariant(module_text(body));
            }
            // Signed vs unsigned compare at the sign boundary, and the i1 they
            // produce feeding a chain (both orders, so the bias adds cannot
            // hide a disagreement).
            for (const char* cmp : {"slt", "ult"}) {
                invariant(module_text(std::string("%c = ") + cmp +
                                      " %x, 128 : i8; %v = add %x, 1 : i8; ret %v;"));
                invariant(module_text(std::string("%c = ") + cmp +
                                      " %x, 0 : i8; %v = sub %x, 1 : i8; ret %v;"));
                invariant(module_text(std::string("%c = ") + cmp +
                                      " %x, 255 : i8; %v = mul %x, 3 : i8; ret %v;"));
            }
            // Shift saturation past the width, and bitwise ops on the high bit.
            invariant("lair 4.0;module @m{fn @f(%x:i16)->i16{^entry:%a = sar %x, 20 : i16; "
                      "%b = shl %a, 20 : i16; ret %b;}}");
            invariant("lair 4.0;module @m{fn @f(%x:i64)->i64{^entry:%a = sar %x, 64 : i64; "
                      "%b = shr %a, 64 : i64; ret %b;}}");
            invariant("lair 4.0;module @m{fn @f(%x:i64)->i64{^entry:%a = and %x, 4294967295 : "
                      "i64; %b = xor %a, 9223372036854775808 : i64; ret %b;}}");
        }
        // Exact folds, algebraic identities, repeated operands and dead pure
        // instructions. Every input is observed at all 256 i8 values.
        invariant(
            module_text("let %a = add(3:i8, 4:i8); let %b = mul(%a, 255:i8); <%b | ^r>", false));
        invariant(module_text("let %a = add(%x, 0:i8); let %b = sub(%a, 0:i8); <%b | ^r>", false));
        invariant(module_text("let %a = mul(%x, 1:i8); let %b = mul(%a, %x); <%b | ^r>", false));
        invariant(
            module_text("%a = add %x, 0 : i8; %b = eq %x, %x : i8; %c = ult %b, %b : i1; ret %a;"));
        invariant(
            module_text("%z = mul %x, 0 : i8; %eq = eq %z, 0 : i8; %v = add %x, 1 : i8; ret %v;"));
        invariant(module_text("%u = sub 0, 1 : i8; %v = add %x, %u : i8; ret %v;"));
        invariant(module_text("%a = add 255, 1 : i8; %b = mul %a, 3 : i8; ret %b;"));
        invariant(module_text("%v = add %x, 255 : i8; %w = ult %v, 10 : i8; ret %v;"));
        invariant(module_text("%dot = mul 16, 16 : i8; ret %dot;"));
        // i1 and i64 boundaries.
        invariant("lair 4.0;module @m{fn @f(%x:i1)->i1{^entry:%a = add %x, 1 : i1; %b = eq %a, %x "
                  ": i1; ret %b;}}");
        invariant("lair 4.0;module @m{fn @f(%x:i64)->i64{^entry:%a = mul 4294967296, 4294967295 : "
                  "i64; %b = add %a, %x : i64; ret %b;}}");
        invariant("lair 4.0;module @m{fn @f(%x:i16)->i16{^entry:%a = sub 0, 1 : i16; %b = mul %a, "
                  "%x : i16; ret %b;}}");
        // A branch becomes a jump only after the equality is known. The
        // untaken arm traps, so this also tests that observations agree.
        invariant(
            module_text("%c = eq 1, 1 : i8; br %c, ^yes(), ^no(); ^yes(): ret %x; ^no(): trap;"));
        invariant(
            module_text("%c = ult 2, 1 : i8; br %c, ^no(), ^yes(); ^yes(): ret 7; ^no(): trap;"));
        invariant(
            module_text("%c = eq 0, 0 : i8; br %c, ^no(), ^yes(); ^yes(): ret 7; ^no(): trap;"));
        // A call is never deleted, even with an unused result. Its arguments
        // and result feed later code but are not folded across the call.
        // The callee has two bindings so C14 leaves the call where it is —
        // this test is about deletion, and a one-binding callee is now
        // legitimately inlined away.
        auto call_mod =
            lower(function_text("fn @g(%y:i8)->i8{^entry:%t = add %y, 1 : i8; %u = mul %t, %t : i8; "
                                "ret %u;} fn @f(%x:i8)->i8{^entry:%call = "
                                "call @g(0) : i8; %dead = add %x, 0 : i8; ret %x;}"));
        auto call_before = write(call_mod);
        auto call_report = optimize(call_mod);
        auto call_after = write(call_mod);
        if (call_after.find("call @g") == std::string::npos)
            throw std::runtime_error("deleted a call with unused result");
        if (call_before == call_after || !call_report.changed)
            throw std::runtime_error("unexpected call optimization");
        // A trapping call keeps trapping after cleanup of an unused result.
        auto trap_mod =
            lower(function_text("fn @g()->i8{^entry:trap;} fn @f(%x:i8)->i8{^entry:%call = call "
                                "@g() : i8; %dead = add %x, 0 : i8; ret %x;}"));
        if (result(trap_mod, {1}, "@f") != std::nullopt)
            throw std::runtime_error("oracle did not trap before cleanup");
        optimize(trap_mod);
        if (result(trap_mod, {1}, "@f") != std::nullopt)
            throw std::runtime_error("deleted trapping call");
        // Literal i8 wrap, mixed-width error in input, and AIR rejection.
        auto wrap = lower(module_text("%a = add 255, 1 : i8; ret %a;"));
        auto wrap_report = optimize(wrap);
        if (!wrap_report.changed || !write(wrap).contains("ret 0;"))
            throw std::runtime_error("expected wrap fold to zero");
        bool rejected = false;
        try {
            auto air = read(module_text("trap;", false));
            optimize(air);
        } catch (const std::invalid_argument& e) {
            rejected = std::string_view(e.what()).find("LAIR") != std::string_view::npos;
        }
        if (!rejected)
            throw std::runtime_error("AIR accepted by LAIR optimizer");
        // Budget exhaustion is deterministic, leaves input intact, and is
        // distinct from an invalid transformation.
        auto budget_source = module_text("%a = add 1, 2 : i8; %b = mul %a, 4 : i8; %c = sub %b, 1 "
                                         ": i8; %d = add %c, 0 : i8; %e = mul %d, 1 : i8; ret %e;");
        auto budget_mod = lower(budget_source);
        auto original = write(budget_mod);
        OptimizeReport tiny;
        for (size_t limit = 0; limit < 80; ++limit) {
            auto copy = lower(budget_source);
            tiny = optimize(copy, {limit, 1000});
            if (tiny.exhausted) {
                if (tiny.meter != "work" || tiny.changed || write(copy) != original)
                    throw std::runtime_error("partial optimization escaped");
                // Retrying with ample fuel starts from the same verified graph.
                auto retry = optimize(copy, {1000000, 1000000});
                if (retry.exhausted || !retry.changed)
                    throw std::runtime_error("retry after exhaustion failed");
                break;
            }
            if (limit == 79)
                throw std::runtime_error("tiny work budget never exhausted");
        }
        auto small = lower(budget_source);
        auto spaced = optimize(small, {100000, 2});
        if (!spaced.exhausted || spaced.meter != "space" || write(small) != original)
            throw std::runtime_error("space exhaustion damaged input");
        // Optimized -> written -> reparsed is idempotent.
        auto idem = lower(module_text("%a = add %x,0 : i8; %b = add %a,2 : i8; ret %b;"));
        optimize(idem);
        auto once = write(idem);
        auto twice = read(once);
        verify(twice);
        auto r2 = optimize(twice);
        if (r2.changed || write(twice) != once)
            throw std::runtime_error("second optimization changed output");
        // Random small straight-line programs, fixed seed, compared with the
        // independent oracle at all 256 inputs. Constants use every boundary.
        std::mt19937 rng(712);
        const char* aops[] = {"add", "sub", "mul", "and", "or", "xor", "shl", "sar", "shr"};
        const char* consts[] = {"0", "1", "2", "3", "127", "128", "255"};
        for (unsigned trial = 0; trial < 300; ++trial) {
            std::string body;
            std::vector<std::string> wide{"%x"}, narrow;
            unsigned n = 1 + rng() % 7;
            for (unsigned i = 0; i < n; ++i) {
                std::string name = "%v" + std::to_string(i);
                bool predicate = rng() % 4 == 0;
                auto& pool = predicate ? narrow : wide;
                auto arg = [&]() {
                    if (!pool.empty() && rng() % 4 == 0)
                        return pool[rng() % pool.size()];
                    if (predicate)
                        return std::string(rng() % 2 ? "0" : "1");
                    return std::string(consts[rng() % std::size(consts)]);
                };
                std::string op;
                if (predicate) {
                    unsigned pick = rng() % 3;
                    op = pick == 0 ? "eq" : pick == 1 ? "ult" : "slt";
                } else
                    op = aops[rng() % 9];
                body += name + " = " + op + " " + arg() + ", " + arg() + " : " +
                        (predicate ? "i1" : "i8") + "; ";
                pool.push_back(name);
            }
            body += "ret " + wide.back() + ";";
            invariant(module_text(body));
        }
        // A value used in a dominated block must survive local folding and
        // dead-result removal. Both instructions are in ^entry; only the
        // child block observes them.
        {
            auto dominated = lower(
                function_text("fn @f(%x:i8)->i8{^entry:%a = add %x, 0 : i8; jump ^child(); "
                              "^child(): %b = add %a, 1 : i8; %u = sub %x, %x : i8; ret %b;}"));
            auto original = write(dominated);
            // Threading off: the blocks stay apart, so the cross-block guard
            // is what preserves %a. With threading on, rung 18 splices the
            // child into ^entry and the same fold becomes legal; the oracle
            // checks in the rung-18 tests cover that path.
            auto r = optimize(dominated, {10000000, 1000000, /*no_thread=*/true, false});
            auto changed = write(dominated);
            if (changed.find("%a = add %x, 0") == std::string::npos)
                throw std::runtime_error("folded a value used in another block");
            if (changed.find("%u = sub %x, %x") != std::string::npos || !r.changed)
                throw std::runtime_error("missed local cleanup in CFG");
            for (uint64_t x = 0; x < 256; ++x)
                if (result(read(original), {x}) != result(dominated, {x}))
                    throw std::runtime_error("dominated-block optimization changed result");
        }
        {
            auto dominated =
                lower(function_text("fn @f(%x:i8)->i8{^entry:%y = add %x, 1 : i8; jump ^child(); "
                                    "^child(): %a = add %y, 0 : i8; ret %a;}"));
            auto before = write(dominated);
            // Threading off, as above: the guard under test needs the
            // blocks to stay separate.
            auto r = optimize(dominated, {10000000, 1000000, /*no_thread=*/true, false});
            auto text = write(dominated);
            if (text.find("%y = add %x, 1") == std::string::npos || !r.changed ||
                text.find("%a = add %y, 0") != std::string::npos)
                throw std::runtime_error("dominated-block value handling changed");
            for (uint64_t x = 0; x < 256; ++x)
                if (result(read(before), {x}) != result(dominated, {x}))
                    throw std::runtime_error("dominated child folding changed result");
        }
        // Two predecessor blocks cannot observe each other's locals. Each
        // fold stays within its own block.
        {
            auto branches = lower(
                function_text("fn @f(%x:i1)->i8{^entry:%c = eq %x, 0 : i1; br %c, ^a(), ^b(); "
                              "^a(): %v = add 1, 2 : i8; ret %v; "
                              "^b(): %w = mul 2, 3 : i8; ret %w;}"));
            auto r = optimize(branches);
            auto text = write(branches);
            if (text.find("add 1, 2") != std::string::npos ||
                text.find("mul 2, 3") != std::string::npos || !r.changed)
                throw std::runtime_error("missed per-block folding");
            for (uint64_t x = 0; x < 2; ++x)
                if (result(read(text), {x}) != result(branches, {x}))
                    throw std::runtime_error("branch block result changed");
        }
        // A duplicated comparison that a dominating branch already decided
        // folds to the proven bit, and its branch collapses to a jump. The
        // probe graph matches LAIR/analysis.md: input 16 must still trap in
        // the original and the optimized program alike.
        {
            std::string text = "lair 4.0;module @m{pub fn @f(%x:i8)->i8{"
                               "^entry: %fits = ult %x, 16 : i8; br %fits, ^pass(%x), ^fail(); "
                               "^pass(%y:i8): %again = ult %y, 16 : i8; br %again, ^yes(), ^no(); "
                               "^yes(): ret %y; ^no(): trap; ^fail(): ret 255;}}";
            auto original = lower(text);
            auto mod = lower(text);
            auto report = optimize(mod);
            auto after = write(mod);
            if (after.find("%again") != std::string::npos || !report.changed)
                throw std::runtime_error("dominating branch fact did not fold");
            // The fold collapses the branch; rung 18 may then splice the
            // jump target in and thread the emptied shell away, so the
            // durable proof of the collapse is that the trap arm ^no
            // became unreachable and was deleted.
            if (after.find("^no") != std::string::npos)
                throw std::runtime_error("proven branch did not become a jump");
            // Behavior agrees on every i8 input including 16 and 255.
            for (uint64_t x = 0; x < 256; ++x)
                if (result(original, {x}) != result(mod, {x}))
                    throw std::runtime_error("fact folding changed result at " + std::to_string(x));
            ++cases;
        }
        // A branch fact must not leak across the merge: both edges carrying
        // different narrowings to one block yield a wide hull, so the test
        // there is not folded.
        {
            std::string text = "lair 4.0;module @m{pub fn @f(%x:i8)->i8{"
                               "^entry: %fits = ult %x, 16 : i8; br %fits, ^k(%x), ^k2(%x); "
                               "^k(%a:i8): jump ^join(%a); ^k2(%b:i8): jump ^join(%b); "
                               "^join(%v:i8): %test = ult %v, 16 : i8; br %test, ^t(), ^f(); "
                               "^t(): ret 1; ^f(): ret 0;}}";
            auto original = lower(text);
            auto mod = lower(text);
            optimize(mod);
            auto after = write(mod);
            if (after.find("%test = ult %v, 16") == std::string::npos)
                throw std::runtime_error("merge hull incorrectly refined a test");
            for (uint64_t x = 0; x < 256; ++x)
                if (result(original, {x}) != result(mod, {x}))
                    throw std::runtime_error("merge fact changed result");
            ++cases;
        }
        // A loop-carried value must not be folded from its first-iteration
        // bound; sum(3) remains 6 after the fact-aware pass.
        {
            std::ifstream in("../LAIR/examples/sum.lair");
            std::string text((std::istreambuf_iterator<char>(in)), {});
            auto mod = read(text);
            verify(mod);
            optimize(mod);
            for (uint64_t n : {0u, 1u, 3u, 10u})
                if (result(read(text), {n}, "@sum") != result(mod, {n}, "@sum"))
                    throw std::runtime_error("loop fact changed sum result");
            ++cases;
        }
        // Adjacent additions combine their constants modulo the result
        // width. The inner result may die if it has no other consumer.
        {
            auto chain = lower(function_text(
                "fn @f(%x:i8)->i8{^entry:%a = add %x, 250 : i8; "
                "%b = add 20, %a : i8; ret %b;}"));
            auto original = write(chain);
            auto mod = lower(original);
            auto report = optimize(mod);
            auto after = write(mod);
            if (!report.reassociated || after.find("add 14, %x") == std::string::npos ||
                after.find("%a = add") != std::string::npos)
                throw std::runtime_error("wrapping addition was not reassociated (count=" + std::to_string(report.reassociated) + ")\n" + after);
            for (uint64_t x = 0; x < 256; ++x)
                if (result(read(original), {x}) != result(mod, {x}))
                    throw std::runtime_error("addition reassociation changed result");
            ++cases;
        }
        // The e-graph stage cancels a variable through sub(add(x,y),z):
        // reassociation, then a fold, then an identity — three rule
        // directions clean_block's single source-order visit does not
        // chain (reassociate_constants only combines literal terms).
        // With the stage disabled the sub must survive; with it enabled
        // the result must still evaluate identically for every input.
        {
            auto chain = lower(function_text(
                "fn @f(%x:i8, %y:i8, %z:i8)->i8{^entry:%a = add %x, %y : i8; "
                "%b = add %a, %z : i8; %c = sub %b, %z : i8; ret %c;}"));
            auto original = write(chain);
            auto plain = lower(original);
            auto without = optimize(plain, OptimizeBudget{.no_egraph = true});
            (void)without;
            if (write(plain).find("%c = sub") == std::string::npos)
                throw std::runtime_error(
                    "clean_block unexpectedly cancelled the chain on its own; "
                    "the e-graph case needs a pass it cannot do\n" + write(plain));
            auto mod = lower(original);
            auto report = optimize(mod);
            auto after = write(mod);
            if (!report.egraph || after.find("%c = sub") != std::string::npos ||
                after.find("ret %a") == std::string::npos)
                throw std::runtime_error("e-graph did not cancel sub(add(x,y),z) (count=" +
                                         std::to_string(report.egraph) + ")\n" + after);
            for (uint64_t x = 0; x < 8; ++x)
                for (uint64_t y = 0; y < 8; ++y)
                    for (uint64_t z = 0; z < 8; ++z)
                        if (result(read(original), {x, y, z}, "@f") !=
                            result(mod, {x, y, z}, "@f"))
                            throw std::runtime_error("e-graph cancellation changed result");
            ++cases;
        }
        // Multiplication and subtraction chains combine constants with the
        // same modular-width discipline as addition.
        for (auto [body, expected] : {
                 std::pair{"%a = mul %x, 250 : i8; %b = mul 20, %a : i8; ret %b;",
                           "mul 136, %x"},
                 std::pair{"%a = sub %x, 250 : i8; %b = sub %a, 20 : i8; ret %b;",
                           "sub %x, 14"}}) {
            auto source = function_text(std::string("fn @f(%x:i8)->i8{^entry:") + body + "}");
            auto original = lower(source);
            auto mod = lower(source);
            auto report = optimize(mod);
            auto after = write(mod);
            if (!report.reassociated || after.find(expected) == std::string::npos)
                throw std::runtime_error("modular constant reassociation failed: " + after);
            for (uint64_t x = 0; x < 256; ++x)
                if (result(original, {x}) != result(mod, {x}))
                    throw std::runtime_error("modular reassociation changed result");
            ++cases;
        }
        // Exact duplicate pure expressions in one block reuse the first
        // result; two calls with identical text are never merged.
        {
            // Two bindings, so C14 keeps both calls for the CSE pass to refuse.
            auto dup =
                lower(function_text("fn @g(%a:i8)->i8{^entry:%t = add %a, 1 : i8; "
                                    "%u = mul %t, %t : i8; ret %u;} fn @f(%x:i8)->i8{^entry:"
                                    "%a = mul %x, 3 : i8; %b = mul %x, 3 : i8; "
                                    "%c = add %a, %b : i8; %d = call @g(%x) : i8; "
                                    "%e = call @g(%x) : i8; %s = add %c, %e : i8; ret %s;}"));
            auto original = write(dup);
            auto mod = lower(original);
            auto report = optimize(mod);
            auto after = write(mod);
            if (after.find("%b = mul") != std::string::npos || !report.changed || report.reused < 1)
                throw std::runtime_error("duplicate expression not reused");
            if (after.find("%d = call @g(%x)") == std::string::npos ||
                after.find("%e = call @g(%x)") == std::string::npos)
                throw std::runtime_error("merged two calls as common subexpression");
            for (uint64_t x = 0; x < 256; ++x)
                if (result(read(original), {x}) != result(mod, {x}))
                    throw std::runtime_error("CSE changed result");
            ++cases;
        }
        // Commutative operands share one exact expression key for add, mul
        // and eq; ordered comparisons deliberately remain directional.
        {
            auto source = function_text(
                "fn @sum(%x:i8,%y:i8)->i8{^entry:%a = add %x, %y : i8; "
                "%b = add %y, %x : i8; %s = add %a, %b : i8; ret %s;} "
                "fn @same(%x:i1,%y:i1)->i1{^entry:%a = eq %x, %y : i1; "
                "%b = eq %y, %x : i1; %s = add %a, %b : i1; ret %s;}");
            auto original = lower(source);
            auto mod = lower(source);
            auto report = optimize(mod);
            auto after = write(mod);
            if (report.reused < 2 || after.find("%b = add %y, %x") != std::string::npos ||
                after.find("%b = eq %y, %x") != std::string::npos)
                throw std::runtime_error("commutative common expression was not reused");
            for (uint64_t x : {0u, 1u, 127u, 255u})
                for (uint64_t y : {0u, 1u, 127u, 255u})
                    if (result(original, {x, y}, "@sum") != result(mod, {x, y}, "@sum"))
                        throw std::runtime_error("commutative add CSE changed result");
            for (uint64_t x : {0u, 1u})
                for (uint64_t y : {0u, 1u})
                    if (result(original, {x, y}, "@same") != result(mod, {x, y}, "@same"))
                        throw std::runtime_error("commutative eq CSE changed result");
            ++cases;
        }
        // A duplicate in another block is not reused: the name from the first
        // block may not dominate there. Both blocks keep their own result.
        {
            auto split =
                lower(function_text("fn @f(%x:i8)->i8{^entry:%a = add %x, 5 : i8; jump ^c(); "
                                    "^c(): %b = add %x, 5 : i8; %s = add %a, %b : i8; ret %s;}"));
            auto mod = lower(write(split));
            // Threading off: rung 18 would splice ^c into ^entry, after
            // which the reuse is legal; the dominance guard needs the
            // blocks to stay apart.
            optimize(mod, {10000000, 1000000, /*no_thread=*/true, false});
            auto after = write(mod);
            if (after.find("%a = add %x, 5") == std::string::npos ||
                after.find("%b = add %x, 5") == std::string::npos)
                throw std::runtime_error("reused an expression across blocks");
            for (uint64_t x = 0; x < 256; ++x)
                if (result(split, {x}) != result(mod, {x}))
                    throw std::runtime_error("cross-block CSE changed result");
            ++cases;
        }
        // An expression whose first copy is also observed in a dominated
        // block may still supply an identical copy later in this block.
        {
            auto kept = lower(function_text("fn @f(%x:i8)->i8{^entry:%a = add %x, 1 : i8; "
                                            "%b = add %x, 1 : i8; jump ^c(); ^c(): ret %a;}"));
            auto mod = lower(write(kept));
            optimize(mod);
            auto after = write(mod);
            if (after.find("%b = add") != std::string::npos ||
                after.find("%a = add %x, 1") == std::string::npos)
                throw std::runtime_error("in-block reuse blocked by outer use");
            for (uint64_t x = 0; x < 256; ++x)
                if (result(kept, {x}) != result(mod, {x}))
                    throw std::runtime_error("outer-use CSE changed result");
            ++cases;
        }
        // Reuse after a chain of substitutions: %c folds to %a, then the two
        // identical %add results collapse to one.
        {
            auto chain = lower(function_text("fn @f(%x:i8)->i8{^entry:%a = add %x, 4 : i8; "
                                             "%c = add %a, 0 : i8; %d = add %a, 0 : i8; "
                                             "%s = add %c, %d : i8; ret %s;}"));
            auto mod = lower(write(chain));
            optimize(mod);
            auto after = write(mod);
            if (after.find("%d = add") != std::string::npos)
                throw std::runtime_error("chained duplicate not reused");
            for (uint64_t x = 0; x < 256; ++x)
                if (result(chain, {x}) != result(mod, {x}))
                    throw std::runtime_error("chained CSE changed result");
            ++cases;
        }
        // Run 18a: an empty forwarding block is threaded away and the CFG
        // shrinks. With jump threading disabled the structure must not.
        {
            auto count_blocks = [](const std::string& t) {
                return std::count(t.begin(), t.end(), '^');
            };
            auto src = function_text(
                "fn @f(%x:i8)->i8{^entry:%a = add %x, 1 : i8; jump ^mid(%a); "
                "^mid(%b: i8): jump ^out(%b); ^out(%c: i8): ret %c;}");
            auto plain = lower(src);
            auto plain_text = write(plain);
            auto blocks_before = count_blocks(plain_text);
            auto enabled = lower(src);
            auto on = optimize(enabled);
            if (!on.threaded)
                throw std::runtime_error("jump threading did not fire");
            if (count_blocks(write(enabled)) >= blocks_before)
                throw std::runtime_error("jump threading did not shrink the CFG");
            verify(enabled);
            invariant(src);
            auto disabled = lower(src);
            auto off = optimize(disabled, {10000000, 1000000, /*no_thread=*/true, false});
            if (off.threaded || write(disabled) != plain_text)
                throw std::runtime_error("CFG shrank with jump threading disabled");
            ++cases;
        }
        // Run 18b: a load right after a store to the same slot takes the
        // stored value and disappears. With load forwarding disabled it
        // must stay.
        {
            auto src = function_text(
                "fn @f(%x:i64)->i64{^entry:%p = stack 8 : ptr; %s = store %p, %x : i64; "
                "%r = load %p : i64; ret %r;}");
            auto plain = lower(src);
            auto plain_text = write(plain);
            auto enabled = lower(src);
            auto on = optimize(enabled, {10000000, 1000000, /*no_thread=*/true, false});
            if (!on.forwarded || on.removed < 1)
                throw std::runtime_error("store-to-load forwarding did not fire");
            if (write(enabled).find("load") != std::string::npos)
                throw std::runtime_error("load survived forwarding");
            verify(enabled);
            for (uint64_t x = 0; x < 256; ++x) {
                if (result(plain, {x}) != result(enabled, {x}))
                    throw std::runtime_error("forwarding changed result");
                ++checks;
            }
            auto disabled = lower(src);
            auto off = optimize(disabled, {10000000, 1000000, false, /*no_mem=*/true});
            if (off.forwarded || write(disabled) != plain_text)
                throw std::runtime_error("load removed with forwarding disabled");
            ++cases;
        }
        // Run 23: continuation-tree cut elimination. Each of the three
        // rewrites fires with the pass enabled, leaves the join structure
        // untouched behind `no_cut`, and both variants agree with the
        // independent oracle at every input.
        auto joins_in = [](const Module& m) {
            size_t n = 0;
            for (const auto& f : m.functions)
                for (const auto& b : f.blocks)
                    if (b.end.kind == Kind::Join)
                        ++n;
            return n;
        };
        // 23a: a join with exactly one jump is that jump's continuation. The
        // body takes the site's block and the join disappears; disabled, the
        // structure must not move. The site sits inside the escape body's if,
        // so the splice lands deeper than the body itself.
        {
            auto src = function_text(
                "def @f(%x:i8,%c:i1)->i8 as ^r{let %one = add(0:i8, 1:i8); "
                "join ^k(%v:i8) {let %w = mul(%v, 3:i8); <%w | ^r>} "
                "in {if %c {jump ^k(%one); } else {<%x | ^r>}}}", false);
            auto original = read(src);
            verify(original);
            if (joins_in(original) != 1)
                throw std::runtime_error("β witness must start with one join");
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            if (on.exhausted || !on.beta || joins_in(enabled) != 0)
                throw std::runtime_error("single-entry join did not β-reduce");
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, true});
            if (off.exhausted || off.beta || joins_in(disabled) != 1)
                throw std::runtime_error("join vanished with cut elimination disabled");
            for (uint64_t x = 0; x < 256; ++x)
                for (uint64_t c = 0; c < 2; ++c) {
                    auto a = result(original, {x, c});
                    if (a != result(enabled, {x, c}) || a != result(disabled, {x, c}))
                        throw std::runtime_error("β-reduction changed an observation");
                    ++checks;
                }
            ++cases;
        }
        // 23b: no site outside the continuation ever enters the join, so K is
        // unreachable and the escape body takes the join's place.
        {
            auto src = function_text(
                "def @f(%x:i8)->i8 as ^r{join ^k(%v:i8) {<%v | ^r>} "
                "in {<%x | ^r>}}", false);
            auto original = read(src);
            verify(original);
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            if (on.exhausted || !on.deadjoins || joins_in(enabled) != 0)
                throw std::runtime_error("unentered join was not deleted");
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, true});
            if (off.exhausted || off.deadjoins || joins_in(disabled) != 1)
                throw std::runtime_error("dead join survived with cut elimination disabled");
            for (uint64_t x = 0; x < 256; ++x) {
                auto a = result(original, {x});
                if (a != result(enabled, {x}) || a != result(disabled, {x}))
                    throw std::runtime_error("dead-join deletion changed an observation");
                ++checks;
            }
            ++cases;
        }
        // 23c: entered from the entry edge and its own back edge, the join is
        // a loop header — it must not β-reduce — but its parameters fold: one
        // is never read, one is the same constant at every site, one is the
        // same visible name at every site.
        {
            auto src = function_text(
                "def @f(%x:i8)->i8 as ^r{"
                "join ^k(%acc:i8, %junk:i8, %step:i8, %base:i8) {"
                "let %next = sub(%acc, %step); let %zero = eq(%acc, 0:i8); "
                "if %zero {<%base | ^r>} else {jump ^k(%next, 7:i8, 1:i8, %x); }} "
                "in {jump ^k(%x, 7:i8, 1:i8, %x); }}", false);
            auto original = read(src);
            verify(original);
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            if (on.exhausted || on.beta || on.joinparams != 3)
                throw std::runtime_error("loop-header join parameters did not fold");
            if (write(enabled).find("join ^k(%acc: i8)") == std::string::npos)
                throw std::runtime_error("folded join kept a dropped parameter");
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, true});
            if (off.exhausted || off.joinparams ||
                write(disabled).find("join ^k(%acc: i8, %junk: i8") == std::string::npos)
                throw std::runtime_error("parameters folded with cut elimination disabled");
            for (uint64_t x = 0; x < 256; ++x) {
                auto a = result(original, {x});
                if (a != result(enabled, {x}) || a != result(disabled, {x}))
                    throw std::runtime_error("parameter folding changed an observation");
                ++checks;
            }
            ++cases;
        }
        // 23d: a unary join entered from both branches keeps its body but
        // loses its unread parameter, and each cut — which carries exactly
        // one value — becomes a plain jump to the now-empty parameter list.
        {
            auto src = function_text(
                "def @f(%x:i8,%c:i1)->i8 as ^r{join ^k(%junk:i8) {<%x | ^r>} "
                "in {let %y = add(%x, 1:i8); "
                "if %c {<%y | ^k>} else {<%x | ^k>}}}", false);
            auto original = read(src);
            verify(original);
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            if (on.exhausted || on.beta || on.joinparams != 1)
                throw std::runtime_error("cut-site parameter did not fold");
            auto text = write(enabled);
            if (text.find("join ^k()") == std::string::npos ||
                text.find("jump ^k()") == std::string::npos)
                throw std::runtime_error("cut site did not become a plain jump");
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, true});
            if (off.exhausted || off.joinparams ||
                write(disabled).find("join ^k(%junk: i8)") == std::string::npos)
                throw std::runtime_error("cut-site join reduced while disabled");
            for (uint64_t x = 0; x < 256; ++x)
                for (uint64_t c = 0; c < 2; ++c) {
                    auto a = result(original, {x, c});
                    if (a != result(enabled, {x, c}) || a != result(disabled, {x, c}))
                        throw std::runtime_error("cut-to-jump rewrite changed an observation");
                    ++checks;
                }
            ++cases;
        }
        // Run 24a: a plain store invalidates exactly the byte range it
        // overlaps on its slot. Disjoint evidence on the same slot
        // survives the store and still forwards; an overlapping store
        // still kills; a same-key store still overwrites; behind
        // `no_mem` nothing moves. Every enabled variant agrees with the
        // oracle at every input.
        // 24a-1: two disjoint i64 stores on one slot — the load after
        // them takes the first value, which no store touched. Before run
        // 24a the second store killed the first fact and the load stayed.
        {
            auto src = function_text(
                "fn @f(%x:i64,%y:i64)->i64{^entry:%p = stack 16 : ptr; "
                "%q = addr %p, 8 : ptr; %s0 = store %p, %x : i64; "
                "%s1 = store %q, %y : i64; %r = load %p : i64; ret %r;}");
            auto plain = lower(src);
            auto plain_text = write(plain);
            auto enabled = lower(src);
            auto on = optimize(enabled, {10000000, 1000000, /*no_thread=*/true, false});
            if (!on.forwarded || on.removed < 1)
                throw std::runtime_error("disjoint store evidence did not forward");
            if (write(enabled).find("load") != std::string::npos)
                throw std::runtime_error("load survived disjoint-store forwarding");
            verify(enabled);
            for (uint64_t x = 0; x < 256; ++x) {
                if (result(plain, {x, x + 1}) != result(enabled, {x, x + 1}))
                    throw std::runtime_error("disjoint-store forwarding changed result");
                ++checks;
            }
            auto disabled = lower(src);
            auto off = optimize(disabled, {10000000, 1000000, false, /*no_mem=*/true});
            if (off.forwarded || write(disabled) != plain_text)
                throw std::runtime_error("disjoint load removed with forwarding disabled");
            ++cases;
        }
        // 24a-2: an overlapping store (base+4 under an i64 at base+0)
        // kills the earlier fact — the load keeps its binding and no
        // stale value is forwarded. This guard holds before and after
        // run 24a.
        {
            auto src = function_text(
                "fn @f(%x:i64,%y:i64)->i64{^entry:%p = stack 16 : ptr; "
                "%q = addr %p, 4 : ptr; %s0 = store %p, %x : i64; "
                "%s1 = store %q, %y : i64; %r = load %p : i64; ret %r;}");
            auto plain = lower(src);
            auto plain_text = write(plain);
            auto enabled = lower(src);
            auto on = optimize(enabled, {10000000, 1000000, /*no_thread=*/true, false});
            if (write(enabled).find("load") == std::string::npos)
                throw std::runtime_error("overlapping store forwarded a stale value");
            verify(enabled);
            for (uint64_t x = 0; x < 256; ++x) {
                if (result(plain, {x, x + 1}) != result(enabled, {x, x + 1}))
                    throw std::runtime_error("overlap guard changed result");
                ++checks;
            }
            auto disabled = lower(src);
            auto off = optimize(disabled, {10000000, 1000000, false, /*no_mem=*/true});
            if (off.forwarded || write(disabled) != plain_text)
                throw std::runtime_error("overlap program changed behind no_mem");
            ++cases;
        }
        // 24a-3: a same-key store still overwrites — the load takes the
        // second value, never the first.
        {
            auto src = function_text(
                "fn @f(%x:i64,%y:i64)->i64{^entry:%p = stack 8 : ptr; "
                "%s0 = store %p, %x : i64; %s1 = store %p, %y : i64; "
                "%r = load %p : i64; ret %r;}");
            auto plain = lower(src);
            auto enabled = lower(src);
            auto on = optimize(enabled, {10000000, 1000000, /*no_thread=*/true, false});
            if (!on.forwarded || write(enabled).find("load") != std::string::npos)
                throw std::runtime_error("same-key overwrite did not forward");
            verify(enabled);
            for (uint64_t x = 0; x < 256; ++x) {
                uint64_t y = x ^ 0x5A;
                if (result(plain, {x, y}) != result(enabled, {x, y}))
                    throw std::runtime_error("same-key overwrite forwarded a stale value");
                ++checks;
            }
            ++cases;
        }
        // Run 24b: pure-node late scheduling. In the AIR dialect a pure
        // binding sinks past a conversion to just above its first use; a
        // barrier (here a store — air.md:51) stops it; behind `no_sched`
        // nothing moves. Every variant agrees with the oracle at every
        // input.
        {
            auto src = function_text(
                "def @f(%x:i64,%y:i64)->i64 as ^r{"
                "let %a = add(%x, 1:i64); let %t = trunc(%y) : i32; "
                "let %u = add(%a, %y); <%u | ^r>}", false);
            auto original = read(src);
            verify(original);
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            if (!on.scheduled)
                throw std::runtime_error("pure binding did not sink past the conversion");
            auto text = write(enabled);
            auto conv_at = text.find("trunc");
            auto sunk_at = text.find("%a");
            if (conv_at == std::string::npos || sunk_at == std::string::npos ||
                conv_at > sunk_at)
                throw std::runtime_error("sunk binding stayed above the conversion");
            // The barrier guard: a store after the definition stops the
            // sink — ordered state keeps its position. The value is the
            // result itself, so no other pass can fold it away.
            auto bsrc = function_text(
                "def @f(%x:i64,%y:i64)->i64 as ^r{"
                "let %p = stack(8:i64) : ptr; let %a = add(%x, %y); "
                "let %s = store(%p, %y); <%a | ^r>}",
                false);
            auto boriginal = read(bsrc);
            verify(boriginal);
            auto benabled = boriginal;
            auto bon = optimize_air(benabled);
            verify(benabled);
            auto btext = write(benabled);
            auto store_at = btext.find("store");
            auto b_a_at = btext.find("%a");
            if (bon.scheduled || store_at == std::string::npos ||
                b_a_at == std::string::npos || b_a_at > store_at)
                throw std::runtime_error("binding crossed a store barrier");
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false,
                                              false, /*no_sched=*/true});
            auto off_text = write(disabled);
            auto off_conv = off_text.find("trunc");
            auto off_a = off_text.find("%a");
            if (off.scheduled || off_conv == std::string::npos ||
                off_a == std::string::npos || off_a > off_conv)
                throw std::runtime_error("binding sank with scheduling disabled");
            for (uint64_t x = 0; x < 256; ++x) {
                uint64_t y = x * 3 + 1;
                auto a = result(original, {x, y});
                if (a != result(enabled, {x, y}) || a != result(disabled, {x, y}))
                    throw std::runtime_error("scheduling changed an observation");
                auto b = result(boriginal, {x, y});
                if (b != result(benabled, {x, y}))
                    throw std::runtime_error("barrier program changed an observation");
                ++checks;
            }
            ++cases;
        }
        // Run 25: trap pruning by proof. A conversion behind a guard keeps
        // the guard's range, the equality it feeds folds, and the orphaned
        // trap block leaves with the round — `traps` counts the deletion.
        // Behind `no_trap` the new proof rules sleep and the guard stays.
        {
            auto src = function_text(
                "fn @f(%x:i32)->i32{"
                "^entry:%c0=ult %x,8:i32;br %c0,^ok(),^bad();"
                "^bad():ret 0;"
                "^ok():%t=trunc %x:i8;%e=eq %t,99:i8;br %e,^boom(),^fine();"
                "^boom():trap;^fine():ret %x;}");
            auto baseline = lower(src);
            auto enabled = baseline;
            auto on = optimize(enabled, {10000000, 1000000, true, false, false, false, false});
            verify(enabled);
            auto on_text = write(enabled);
            if (on_text.find("trap") != std::string::npos || on.traps < 1)
                throw std::runtime_error("conversion guard survived with proof: " + on_text);
            auto disabled = baseline;
            auto off = optimize(disabled, {10000000, 1000000, true, false, false, false,
                                           /*no_trap=*/true});
            verify(disabled);
            auto off_text = write(disabled);
            if (off_text.find("trap") == std::string::npos || off.traps != 0)
                throw std::runtime_error("conversion guard pruned with the flag off");
            for (uint64_t x = 0; x < 256; ++x) {
                auto a = result(baseline, {x});
                if (a != result(enabled, {x}) || a != result(disabled, {x}))
                    throw std::runtime_error("conversion guard changed an observation at " +
                                             std::to_string(x));
                ++checks;
            }
            ++cases;
        }
        // The negation shape: a branch on sub(1, %q) refines through the
        // flip, so the equality behind it folds against the refined range.
        // With `no_trap` the look-through sleeps and the guard stays.
        {
            auto src = function_text(
                "fn @f(%x:i32)->i32{"
                "^entry:%q=eq %x,0:i32;%ne=sub 1,%q:i1;br %ne,^nz(),^z();"
                "^z():ret 0;"
                "^nz():%e2=eq %x,0:i32;br %e2,^boom(),^fine();"
                "^boom():trap;^fine():ret %x;}");
            auto baseline = lower(src);
            auto enabled = baseline;
            auto on = optimize(enabled, {10000000, 1000000, true, false, false, false, false});
            verify(enabled);
            auto on_text = write(enabled);
            if (on_text.find("trap") != std::string::npos || on.traps < 1)
                throw std::runtime_error("negated guard survived with proof: " + on_text);
            auto disabled = baseline;
            auto off = optimize(disabled, {10000000, 1000000, true, false, false, false,
                                           /*no_trap=*/true});
            verify(disabled);
            auto off_text = write(disabled);
            if (off_text.find("trap") == std::string::npos || off.traps != 0)
                throw std::runtime_error("negated guard pruned with the flag off");
            for (uint64_t x = 0; x < 256; ++x) {
                auto a = result(baseline, {x});
                if (a != result(enabled, {x}) || a != result(disabled, {x}))
                    throw std::runtime_error("negated guard changed an observation at " +
                                             std::to_string(x));
                ++checks;
            }
            ++cases;
        }
        // The guard path the facts already knew: a prior branch narrows the
        // subject and the equality folds without any conversion help. It
        // prunes on both sides of the flag — `no_trap` gates the new proof
        // rules, not the existing ones.
        {
            auto src = function_text(
                "fn @f(%x:i32)->i32{"
                "^entry:%c0=ult %x,8:i32;br %c0,^ok(),^bad();"
                "^bad():ret 0;"
                "^ok():%e=eq %x,99:i32;br %e,^boom(),^fine();"
                "^boom():trap;^fine():ret %x;}");
            auto baseline = lower(src);
            auto enabled = baseline;
            auto on = optimize(enabled, {10000000, 1000000, true, false, false, false, false});
            verify(enabled);
            if (write(enabled).find("trap") != std::string::npos || on.traps < 1)
                throw std::runtime_error("plain guard did not prune");
            auto disabled = baseline;
            auto off = optimize(disabled, {10000000, 1000000, true, false, false, false,
                                           /*no_trap=*/true});
            verify(disabled);
            if (write(disabled).find("trap") != std::string::npos || off.traps < 1)
                throw std::runtime_error("plain guard pruning depends on the flag");
            for (uint64_t x = 0; x < 256; ++x) {
                auto a = result(baseline, {x});
                if (a != result(enabled, {x}) || a != result(disabled, {x}))
                    throw std::runtime_error("plain guard changed an observation at " +
                                             std::to_string(x));
                ++checks;
            }
            ++cases;
        }
        // The AIR side: an `if` on a literal splices its taken arm into the
        // block and the discarded trap leaves with compact; nested literals
        // reduce in the same fixpoint; a parameter condition is untouched.
        {
            auto src = function_text(
                "def @f(%x:i64)->i64 as ^r{if 0:i1{trap;}else{<%x|^r>}}", false);
            auto original = read(src);
            verify(original);
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            auto on_text = write(enabled);
            if (on_text.find("trap") != std::string::npos || on.branches < 1 || on.traps < 1)
                throw std::runtime_error("literal if did not reduce: " + on_text);
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, false, false,
                                               /*no_trap=*/true});
            verify(disabled);
            auto off_text = write(disabled);
            if (off_text.find("trap") == std::string::npos || off.branches != 0 ||
                off.traps != 0)
                throw std::runtime_error("literal if reduced with the flag off");
            auto nested_src = function_text(
                "def @f(%x:i64)->i64 as ^r{if 1:i1{if 0:i1{trap;}else{<%x|^r>}}else{trap;}}",
                false);
            auto nested = read(nested_src);
            verify(nested);
            auto nested_on = optimize_air(nested);
            verify(nested);
            if (write(nested).find("trap") != std::string::npos || nested_on.traps < 2)
                throw std::runtime_error("nested literal ifs did not reduce to the value");
            // A parameter condition is not a literal: the guard stays.
            auto guard_src = function_text(
                "def @f(%x:i64,%c:i1)->i64 as ^r{if %c{trap;}else{<%x|^r>}}", false);
            auto guard = read(guard_src);
            verify(guard);
            auto guard_on = optimize_air(guard);
            verify(guard);
            if (write(guard).find("trap") == std::string::npos || guard_on.traps != 0)
                throw std::runtime_error("parametric guard was reduced");
            for (uint64_t x = 0; x < 256; ++x) {
                uint64_t c = x & 1;
                auto a = result(original, {x});
                if (a != result(enabled, {x}) || a != result(disabled, {x}) ||
                    a != result(read(src), {x}))
                    throw std::runtime_error("literal if changed an observation at " +
                                             std::to_string(x));
                auto g = result(guard, {x, c});
                if (g != result(read(guard_src), {x, c}))
                    throw std::runtime_error("parametric guard changed an observation");
                ++checks;
            }
            ++cases;
        }
        // Run 26: structured tree rewrites. An `if` whose arms are equal
        // up to renaming selects nothing — the survivor takes the block's
        // place and the other arm leaves with compact. Behind `no_tree`
        // nothing collapses. Every variant agrees with the oracle.
        {
            auto src = function_text(
                "def @f(%x:i64,%c:i1)->i64 as ^r{if %c{<%x|^r>}else{<%x|^r>}}", false);
            auto original = read(src);
            verify(original);
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            auto on_text = write(enabled);
            if (on_text.find("if ") != std::string::npos || on.merged < 1)
                throw std::runtime_error("equal arms did not collapse: " + on_text);
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, false, false,
                                               false, /*no_tree=*/true});
            verify(disabled);
            if (write(disabled).find("if ") == std::string::npos || off.merged != 0)
                throw std::runtime_error("equal arms collapsed with the flag off");
            for (uint64_t x = 0; x < 256; ++x) {
                uint64_t c = x & 1;
                auto a = result(original, {x, c});
                if (a != result(enabled, {x, c}) || a != result(disabled, {x, c}))
                    throw std::runtime_error("arm collapse changed an observation at " +
                                             std::to_string(x));
                ++checks;
            }
            ++cases;
        }
        // The arms are equal only up to renaming: fresh local names on
        // each side still collapse.
        {
            auto src = function_text(
                "def @f(%x:i64,%c:i1)->i64 as ^r{"
                "if %c{let %a=add(%x,1:i64);<%a|^r>}"
                "else{let %b=add(%x,1:i64);<%b|^r>}}",
                false);
            auto original = read(src);
            verify(original);
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            auto on_text = write(enabled);
            if (on_text.find("if ") != std::string::npos || on.merged < 1)
                throw std::runtime_error("renamed arms did not collapse: " + on_text);
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, false, false,
                                               false, /*no_tree=*/true});
            verify(disabled);
            if (write(disabled).find("if ") == std::string::npos || off.merged != 0)
                throw std::runtime_error("renamed arms collapsed with the flag off");
            for (uint64_t x = 0; x < 256; ++x) {
                uint64_t c = x & 1;
                auto a = result(original, {x, c});
                if (a != result(enabled, {x, c}) || a != result(disabled, {x, c}))
                    throw std::runtime_error("renamed collapse changed an observation");
                ++checks;
            }
            ++cases;
        }
        // Both arms do nothing but run the same test: the test moves above
        // the `if`, the duplicate definition leaves, and the arms keep the
        // original branch. With `no_tree` both definitions stay.
        {
            auto src = function_text(
                "def @f(%x:i64,%y:i64,%p:i64)->i64 as ^r{"
                "let %c=eq(%p,0:i64);"
                "if %c{let %d1=eq(%x,%y);if %d1{<%x|^r>}else{<%y|^r>}}"
                "else{let %d2=eq(%x,%y);if %d2{<%y|^r>}else{<%x|^r>}}}",
                false);
            auto original = read(src);
            verify(original);
            auto count_tests = [](const std::string& text) {
                size_t at = 0, seen = 0;
                while ((at = text.find("eq(%x, %y)", at)) != std::string::npos) {
                    ++seen;
                    at += 10;
                }
                return seen;
            };
            if (count_tests(write(original)) != 2)
                throw std::runtime_error("factoring fixture must start with two tests");
            auto enabled = original;
            auto on = optimize_air(enabled);
            verify(enabled);
            auto on_text = write(enabled);
            if (on.factored < 1 || count_tests(on_text) != 1)
                throw std::runtime_error("shared test was not factored: " + on_text);
            auto disabled = original;
            auto off = optimize_air(disabled, {10000000, 1000000, false, false, false, false,
                                               false, /*no_tree=*/true});
            verify(disabled);
            if (off.factored != 0 || count_tests(write(disabled)) != 2)
                throw std::runtime_error("shared test factored with the flag off");
            for (uint64_t i = 0; i < 256; ++i) {
                uint64_t x = i, y = i * 3 + 1, p = i & 1;
                auto a = result(original, {x, y, p});
                if (a != result(enabled, {x, y, p}) || a != result(disabled, {x, y, p}))
                    throw std::runtime_error("factoring changed an observation at " +
                                             std::to_string(i));
                ++checks;
            }
            ++cases;
        }
        // Guards: arms that differ — in their value or in their store —
        // are not equal and stay under the flag and without it.
        {
            for (const char* body :
                 {"if %c{<%x|^r>}else{<%y|^r>}",
                  "let %p=stack(8:i64):ptr;"
                  "if %c{let %s1=store(%p,%x);<%x|^r>}"
                  "else{let %s2=store(%p,%y);<%y|^r>}"}) {
                auto src = function_text(
                    std::string("def @f(%x:i64,%y:i64,%c:i1)->i64 as ^r{") + body + "}",
                    false);
                auto original = read(src);
                verify(original);
                auto enabled = original;
                auto on = optimize_air(enabled);
                verify(enabled);
                if (write(enabled).find("if ") == std::string::npos || on.merged != 0 ||
                    on.factored != 0)
                    throw std::runtime_error("unequal arms were rewritten");
                auto disabled = original;
                auto off = optimize_air(disabled, {10000000, 1000000, false, false, false,
                                                   false, false, /*no_tree=*/true});
                verify(disabled);
                if (off.merged != 0 || off.factored != 0)
                    throw std::runtime_error("unequal arms rewritten with the flag off");
                for (uint64_t i = 0; i < 256; ++i) {
                    uint64_t c = i & 1;
                    auto a = result(original, {i, i + 7, c});
                    if (a != result(enabled, {i, i + 7, c}) ||
                        a != result(disabled, {i, i + 7, c}))
                        throw std::runtime_error("guard program changed an observation");
                    ++checks;
                }
                ++cases;
            }
        }
        // C14: inline a call whose callee body is one effect-free binding (or
        // nothing at all). The count of `call @sq` bindings is the metric a
        // size gate cannot see — it stays one binding either way — and the
        // oracle covers the results. The flag proves the pass is what moved
        // the body, so a later change cannot quietly take the credit.
        {
            auto source =
                "lair 4.0;module @m{"
                "fn @sq(%n:i32)->i32{^entry:%t = mul %n, %n : i32;ret %t;}"
                "fn @f(%n:i32,%k:i32)->i32{^entry:jump ^loop(%n, 0);"
                "^loop(%i:i32,%acc:i32):%stop = eq %i, 0 : i32;br %stop, ^done(), ^step();"
                "^done():ret %acc;"
                "^step():%s = call @sq(%k) : i32;%next = sub %i, 1 : i32;"
                "%total = add %acc, %s : i32;jump ^loop(%next, %total);}}";
            auto count_bindings = [](const Module& m, const std::string& fn) {
                size_t n = 0;
                for (const auto& f : m.functions)
                    if (f.name == fn)
                        for (const auto& b : f.blocks)
                            n += b.bindings.size();
                return n;
            };
            auto original = read(source);
            verify(original);
            auto optimized = original;
            auto report = optimize(optimized, {10000000, 1000000});
            verify(optimized);
            if (report.inlined != 1)
                throw std::runtime_error("C14: the loop's call was not inlined\n" +
                                         write(optimized));
            if (count_op(optimized, "@f", "@sq") != 0)
                throw std::runtime_error("C14: a call to @sq survived\n" + write(optimized));
            if (count_op(optimized, "@f", "mul") != 1)
                throw std::runtime_error("C14: the body did not arrive in the caller\n" +
                                         write(optimized));
            // The callee stays: inlining rewrites call sites, it never removes
            // a definition, so `@sq` keeps its entry point in the module.
            if (write(optimized).find("fn @sq(") == std::string::npos)
                throw std::runtime_error("C14: the callee was dropped\n" + write(optimized));
            if (count_bindings(optimized, "@f") > count_bindings(original, "@f"))
                throw std::runtime_error("C14: inlining grew the caller\n" + write(optimized));
            for (uint64_t n = 0; n <= 10; ++n)
                for (uint64_t k : {0u, 1u, 2u, 3u, 255u}) {
                    if (result(original, {n, k}) != result(optimized, {n, k}))
                        throw std::runtime_error("C14: inlining changed an observation\n" +
                                                 write(optimized));
                    ++checks;
                }
            auto plain = read(source);
            auto without = optimize(plain, OptimizeBudget{.no_inline = true});
            if (without.inlined != 0 || count_op(plain, "@f", "@sq") != 1)
                throw std::runtime_error("C14: no_inline did not disable the pass\n" +
                                         write(plain));
            for (uint64_t n = 0; n <= 10; ++n)
                if (result(plain, {n, 3}) != result(optimized, {n, 3}))
                    throw std::runtime_error("C14: the disabled pass changed a result");
            // A second run finds nothing to inline: the rewrite is a fixpoint.
            auto again = write(optimized);
            auto twice = read(again);
            auto second = optimize(twice, {10000000, 1000000});
            if (second.inlined != 0 || write(twice) != again)
                throw std::runtime_error("C14: inlining is not a fixpoint\n" + write(twice));
            ++cases;
            // A callee that only returns its parameter becomes the argument,
            // a callee that returns a literal becomes that constant: both
            // shrink the caller, and neither needs a new binding.
            struct Small {
                const char* source;
                const char* fn;
                const char* callee;
                const char* keeps;
            } smalls[] = {
                {"lair 4.0;module @m{fn @id(%x:i64)->i64{^entry:ret %x;}"
                 "fn @f(%x:i64)->i64{^entry:%r = call @id(%x) : i64;ret %r;}}",
                 "@f", "@id", "ret %x;"},
                {"lair 4.0;module @m{fn @seven()->i8{^entry:ret 7;}"
                 "fn @f(%x:i8)->i8{^entry:%r = call @seven() : i8;ret %r;}}",
                 "@f", "@seven", "ret 7;"},
            };
            for (const auto& c : smalls) {
                auto before = read(c.source);
                verify(before);
                auto after = before;
                auto r = optimize(after, {10000000, 1000000});
                verify(after);
                if (r.inlined != 1 || count_op(after, c.fn, c.callee) != 0)
                    throw std::runtime_error(std::string("C14: ") + c.callee +
                                             " was not inlined\n" + write(after));
                if (write(after).find(c.keeps) == std::string::npos)
                    throw std::runtime_error(std::string("C14: ") + c.callee +
                                             " did not become its value\n" + write(after));
                if (count_bindings(after, c.fn) >= count_bindings(before, c.fn) &&
                    count_bindings(before, c.fn) != 0)
                    throw std::runtime_error(std::string("C14: ") + c.callee +
                                             " did not shrink the caller\n" + write(after));
                for (uint64_t x : {0u, 1u, 5u, 200u})
                    if (result(before, {x}) != result(after, {x}))
                        throw std::runtime_error(std::string("C14: ") + c.callee +
                                                 " changed an observation");
                ++checks;
            }
            ++cases;
            // What must NOT be inlined: a body with two bindings (it would
            // grow the file — C13's trade, not this pass's), a body that reads
            // memory, a body with more than one block, and a recursive callee.
            struct No {
                const char* source;
                const char* why;
            } nos[] = {
                {"lair 4.0;module @m{fn @big(%a:i32,%b:i32)->i32{^entry:"
                 "%s = add %a, %b : i32;%d = mul %s, %s : i32;ret %d;}"
                 "fn @f(%a:i32)->i32{^entry:%r = call @big(%a, %a) : i32;ret %r;}}",
                 "a two-binding callee"},
                {"lair 4.0;module @m{fn @peek(%p:ptr)->i8{^entry:%v = load %p : i8;ret %v;}"
                 "fn @f(%p:ptr)->i8{^entry:%r = call @peek(%p) : i8;ret %r;}}",
                 "a callee that loads"},
                {"lair 4.0;module @m{fn @pick(%c:i32)->i32{^entry:%z = eq %c, 0 : i32;"
                 "br %z, ^yes(), ^no();^yes():ret 1;^no():ret 2;}"
                 "fn @f(%c:i32)->i32{^entry:%r = call @pick(%c) : i32;ret %r;}}",
                 "a multi-block callee"},
            };
            for (const auto& n : nos) {
                auto before = read(n.source);
                verify(before);
                auto after = before;
                auto r = optimize(after, {10000000, 1000000});
                verify(after);
                if (r.inlined != 0)
                    throw std::runtime_error(std::string("C14: inlined ") + n.why + "\n" +
                                             write(after));
                for (uint64_t x : {0u, 1u, 2u, 9u})
                    if (result(before, {x}) != result(after, {x}))
                        throw std::runtime_error(std::string("C14: ") + n.why + " changed a result");
                ++checks;
            }
            ++cases;
            // A conversion's operand width lives nowhere in the binding, so a
            // literal in that position prints as `sext 7 : i64` and reads back
            // as an i64-to-i64 sext — a module the verifier rejects. The pass
            // must therefore leave the call alone in exactly that shape (the
            // corpus gate caught this on
            // examples/pride/make_any_computer_nerd_go_crazy.pie) while still
            // inlining the same callee called with a name.
            {
                const std::string callee =
                    "fn @ext(%x:i8)->i64{^entry:%t = sext %x : i64; ret %t;}";
                auto name_call = read("lair 4.0;module @m{" + callee +
                                      "fn @f(%a:i8)->i64{^entry:%r = call @ext(%a) : i64; ret %r;}}");
                verify(name_call);
                auto name_after = name_call;
                auto name_report = optimize(name_after, {10000000, 1000000});
                verify(name_after);
                if (name_report.inlined != 1 || count_op(name_after, "@f", "@ext") != 0)
                    throw std::runtime_error("C14: a conversion callee with a name argument was "
                                             "not inlined\n" + write(name_after));
                for (uint64_t x : {0u, 1u, 127u, 255u})
                    if (result(name_call, {x}) != result(name_after, {x}))
                        throw std::runtime_error("C14: the conversion inline changed a result");
                auto literal_call = read("lair 4.0;module @m{" + callee +
                                         "fn @f(%a:i64)->i64{^entry:%r = call @ext(7) : i64; ret %r;}}");
                verify(literal_call);
                auto literal_after = literal_call;
                auto literal_report = optimize(literal_after, {10000000, 1000000});
                verify(literal_after);
                if (literal_report.inlined != 0 || count_op(literal_after, "@f", "@ext") != 1)
                    throw std::runtime_error("C14: inlined a literal into a conversion operand\n" +
                                             write(literal_after));
                auto reread = read(write(literal_after));
                verify(reread);
                if (result(literal_call, {0}) != result(reread, {0}))
                    throw std::runtime_error("C14: the conversion guard changed a result");
                // The same hazard from the other side: a callee that returns a
                // literal, used as a conversion's operand.
                auto through = read("lair 4.0;module @m{fn @k()->i8{^entry:ret 7;}"
                                    "fn @f(%a:i8)->i64{^entry:%r = call @k() : i8; "
                                    "%z = sext %r : i64; ret %z;}}");
                verify(through);
                auto through_after = through;
                auto through_report = optimize(through_after, {10000000, 1000000});
                verify(through_after);
                if (through_report.inlined != 0)
                    throw std::runtime_error("C14: a literal reached a conversion operand\n" +
                                             write(through_after));
                auto through_round = read(write(through_after));
                verify(through_round);
                ++checks;
                ++cases;
            }
            // `pub` only describes linkage here: the call site is ours to
            // rewrite, and the definition stays for anyone linking against it.
            {
                auto source =
                    "lair 4.0;module @m{pub fn @pubid(%x:i64)->i64{^entry:ret %x;}"
                    "fn @f(%x:i64)->i64{^entry:%r = call @pubid(%x) : i64;ret %r;}}";
                auto before = read(source);
                verify(before);
                auto after = before;
                auto r = optimize(after, {10000000, 1000000});
                verify(after);
                if (r.inlined != 1 || count_op(after, "@f", "@pubid") != 0)
                    throw std::runtime_error("C14: a pub callee's call was not inlined\n" +
                                             write(after));
                if (write(after).find("pub fn @pubid(") == std::string::npos)
                    throw std::runtime_error("C14: inlining dropped a pub definition\n" +
                                             write(after));
                for (uint64_t x : {0u, 7u, 123456789u})
                    if (result(before, {x}) != result(after, {x}))
                        throw std::runtime_error("C14: inlining a pub callee changed a result");
                ++checks;
                ++cases;
            }
        }
        // C15: `mul(a,k) + mul(b,k)` is `mul(a+b,k)` in a wrapping ring, so
        // the rewrite is exact at every width — no overflow contract. Two muls
        // and an add become one mul and one add: the block shrinks by a
        // binding and the machine does one multiply less.
        {
            auto count_bindings = [](const Module& m, const std::string& fn) {
                size_t n = 0;
                for (const auto& f : m.functions)
                    if (f.name == fn)
                        for (const auto& b : f.blocks)
                            n += b.bindings.size();
                return n;
            };
            struct Case {
                const char* source;
                const char* fn;
                size_t muls;
                size_t binds;
            } cases_[] = {
                // `a*k + b*k`, factor on the right on both sides.
                {"lair 4.0;module @m{fn @f(%a:i64,%b:i64,%k:i64)->i64{^entry:"
                 "%x = mul %a, %k : i64;%y = mul %b, %k : i64;%s = add %x, %y : i64;"
                 "ret %s;}}",
                 "@f", 1, 2},
                // The factor on the left on both sides, with a subtraction.
                {"lair 4.0;module @m{fn @f(%a:i64,%b:i64,%k:i64)->i64{^entry:"
                 "%x = mul %k, %a : i64;%y = mul %k, %b : i64;%s = sub %x, %y : i64;"
                 "ret %s;}}",
                 "@f", 1, 2},
                // Three terms chain: the pass runs again on its own output.
                {"lair 4.0;module @m{fn @f(%a:i64,%b:i64,%c:i64,%k:i64)->i64{^entry:"
                 "%x = mul %a, %k : i64;%y = mul %b, %k : i64;%s = add %x, %y : i64;"
                 "%z = mul %c, %k : i64;%t = add %s, %z : i64;ret %t;}}",
                 "@f", 1, 3},
                // Literal factor, i8 width: the masking has to agree too.
                {"lair 4.0;module @m{fn @f(%a:i8,%b:i8)->i8{^entry:"
                 "%x = mul %a, 7 : i8;%y = mul %b, 7 : i8;%s = add %x, %y : i8;"
                 "ret %s;}}",
                 "@f", 1, 2},
            };
            std::mt19937_64 random(0xC15C15);
            for (const auto& c : cases_) {
                auto before = read(c.source);
                verify(before);
                auto after = before;
                auto report = optimize(after, {10000000, 1000000});
                verify(after);
                if (!report.distributed)
                    throw std::runtime_error("C15: the shared factor was not factored\n" +
                                             write(after));
                if (count_op(after, c.fn, "mul") != c.muls)
                    throw std::runtime_error("C15: expected " + std::to_string(c.muls) +
                                             " mul, found " +
                                             std::to_string(count_op(after, c.fn, "mul")) + "\n" +
                                             write(after));
                if (count_bindings(after, c.fn) != c.binds ||
                    count_bindings(after, c.fn) >= count_bindings(before, c.fn))
                    throw std::runtime_error("C15: the factored block did not shrink\n" +
                                             write(after));
                // The printed module must read back, and answer the same.
                auto round = read(write(after));
                verify(round);
                if (write(round) != write(after))
                    throw std::runtime_error("C15: unstable print\n" + write(after));
                for (size_t k = 0; k < 64; ++k) {
                    std::vector<uint64_t> args = {random(), random(), random(), random()};
                    args.resize(4);
                    if (result(before, args) != result(after, args))
                        throw std::runtime_error("C15: factoring changed an observation\n" +
                                                 write(after));
                    ++checks;
                }
                // Wrapping is the point: the i8 case at its extremes.
                for (uint64_t a : {0u, 1u, 127u, 128u, 255u})
                    for (uint64_t b : {0u, 1u, 127u, 255u}) {
                        std::vector<uint64_t> args = {a, b, 7u, 3u};
                        if (result(before, args) != result(after, args))
                            throw std::runtime_error("C15: factoring changed a narrow observation");
                        ++checks;
                    }
                // The flag proves this pass is what rewrote the block.
                auto plain = read(c.source);
                auto without = optimize(plain, OptimizeBudget{.no_factor = true});
                if (without.distributed ||
                    count_op(plain, c.fn, "mul") != count_op(before, c.fn, "mul"))
                    throw std::runtime_error("C15: no_factor did not disable the pass\n" +
                                             write(plain));
                ++cases;
            }
            // What must NOT be factored: a mul with a second reader (erasing it
            // would change that reader), and two different factors.
            struct No {
                const char* source;
                const char* why;
            } nos[] = {
                {"lair 4.0;module @m{fn @f(%a:i64,%b:i64,%k:i64)->i64{^entry:"
                 "%x = mul %a, %k : i64;%y = mul %b, %k : i64;%s = add %x, %y : i64;"
                 "%t = add %s, %x : i64;ret %t;}}",
                 "a mul with a second reader"},
                {"lair 4.0;module @m{fn @f(%a:i64,%b:i64)->i64{^entry:"
                 "%x = mul %a, 3 : i64;%y = mul %b, 5 : i64;%s = add %x, %y : i64;"
                 "ret %s;}}",
                 "two different factors"},
            };
            for (const auto& n : nos) {
                auto before = read(n.source);
                verify(before);
                auto after = before;
                auto r = optimize(after, {10000000, 1000000});
                verify(after);
                if (r.distributed)
                    throw std::runtime_error(std::string("C15: factored ") + n.why + "\n" +
                                             write(after));
                for (uint64_t x : {0u, 1u, 3u, 200u})
                    if (result(before, {x, x + 1, 9u}) != result(after, {x, x + 1, 9u}))
                        throw std::runtime_error(std::string("C15: ") + n.why +
                                                 " changed a result");
                ++checks;
            }
            ++cases;
        }
        // C16: the emitter rotates do-while loops. The two shapes below are
        // what it produced before and after the change, lowered to LAIR: the
        // old one carried a phase bit through the loop and tested it in the
        // head (two branches per iteration), the new one puts the body in the
        // head block and re-tests the condition in a latch join that carries
        // the loop's values (one branch per iteration). Both must answer the
        // same thing, and the latch must test the value AFTER the body ran.
        {
            struct Loop {
                const char* what;
                const char* phase;   // pre-C16 emission
                const char* rotated; // post-C16 emission
            } loops[] = {
                // do { i = i + 1 } while i < n ; return i
                {"a plain do-while",
                 "lair 4.0;module @m{fn @f(%n:i64)->i64{"
                 "^entry: %one = eq 0, 0 : i64; %zero = eq 1, 0 : i64; "
                 "%seed = sub %n, %n : i64; jump ^head(%seed, %one);"
                 "^head(%i:i64,%ph:i1): br %ph, ^body(), ^cond();"
                 "^body(): %i2 = add %i, 1 : i64; jump ^head(%i2, %zero);"
                 "^cond(): %c = slt %i, %n : i64; br %c, ^head(%i, %one), ^exit(%i);"
                 "^exit(%r:i64): ret %r;}}",
                 "lair 4.0;module @m{fn @f(%n:i64)->i64{"
                 "^entry: %seed = sub %n, %n : i64; jump ^body(%seed);"
                 "^body(%i:i64): %i2 = add %i, 1 : i64; jump ^latch(%i2);"
                 "^latch(%j:i64): %c = slt %j, %n : i64; br %c, ^body(%j), ^exit(%j);"
                 "^exit(%r:i64): ret %r;}}"},
                // do { i = i + 1; if i == 2 { continue } acc = acc + 10 } while i < n
                {"a do-while with continue",
                 "lair 4.0;module @m{fn @f(%n:i64)->i64{"
                 "^entry: %one = eq 0, 0 : i64; %zero = eq 1, 0 : i64; "
                 "%seed = sub %n, %n : i64; jump ^head(%seed, %seed, %one);"
                 "^head(%i:i64,%acc:i64,%ph:i1): br %ph, ^body(), ^cond();"
                 "^body(): %i2 = add %i, 1 : i64; %two = eq %i2, 2 : i64;"
                 " br %two, ^head(%i2, %acc, %zero), ^step(%i2, %acc);"
                 "^step(%i3:i64,%acc2:i64): %acc3 = add %acc2, 10 : i64;"
                 " jump ^head(%i3, %acc3, %zero);"
                 "^cond(): %c = slt %i, %n : i64; br %c, ^head(%i, %acc, %one), ^exit(%acc);"
                 "^exit(%r:i64): ret %r;}}",
                 "lair 4.0;module @m{fn @f(%n:i64)->i64{"
                 "^entry: %seed = sub %n, %n : i64; jump ^body(%seed, %seed);"
                 "^body(%i:i64,%acc:i64): %i2 = add %i, 1 : i64; %two = eq %i2, 2 : i64;"
                 " br %two, ^latch(%i2, %acc), ^step(%i2, %acc);"
                 "^step(%i3:i64,%acc2:i64): %acc3 = add %acc2, 10 : i64; jump ^latch(%i3, %acc3);"
                 "^latch(%j:i64,%acc4:i64): %c = slt %j, %n : i64;"
                 " br %c, ^body(%j, %acc4), ^exit(%acc4);"
                 "^exit(%r:i64): ret %r;}}"},
                // do { i = i + 1; if i == 2 { break } } while i < n ; return i
                {"a do-while with break",
                 "lair 4.0;module @m{fn @f(%n:i64)->i64{"
                 "^entry: %one = eq 0, 0 : i64; %zero = eq 1, 0 : i64; "
                 "%seed = sub %n, %n : i64; jump ^head(%seed, %one);"
                 "^head(%i:i64,%ph:i1): br %ph, ^body(), ^cond();"
                 "^body(): %i2 = add %i, 1 : i64; %two = eq %i2, 2 : i64;"
                 " br %two, ^exit(%i2), ^head(%i2, %zero);"
                 "^cond(): %c = slt %i, %n : i64; br %c, ^head(%i, %one), ^exit(%i);"
                 "^exit(%r:i64): ret %r;}}",
                 "lair 4.0;module @m{fn @f(%n:i64)->i64{"
                 "^entry: %seed = sub %n, %n : i64; jump ^body(%seed);"
                 "^body(%i:i64): %i2 = add %i, 1 : i64; %two = eq %i2, 2 : i64;"
                 " br %two, ^exit(%i2), ^latch(%i2);"
                 "^latch(%j:i64): %c = slt %j, %n : i64; br %c, ^body(%j), ^exit(%j);"
                 "^exit(%r:i64): ret %r;}}"},
            };
            for (const auto& l : loops) {
                auto old = lower(l.phase);
                auto newer = lower(l.rotated);
                verify(old);
                verify(newer);
                // The latch counts one branch fewer than the phase shape, and
                // one block fewer: that is the whole point of the rotation.
                size_t old_br = count_ends(old, "@f", Kind::Branch);
                size_t new_br = count_ends(newer, "@f", Kind::Branch);
                if (new_br + 1 != old_br || count_blocks(newer, "@f") + 1 != count_blocks(old, "@f"))
                    throw std::runtime_error(std::string("C16: ") + l.what +
                                             " did not lose a branch and a block: " +
                                             std::to_string(old_br) + "->" + std::to_string(new_br) +
                                             ", " + std::to_string(count_blocks(old, "@f")) + "->" +
                                             std::to_string(count_blocks(newer, "@f")) + "\n" +
                                             write(newer));
                for (uint64_t n = 0; n <= 12; ++n) {
                    auto before = result(old, {n});
                    auto after = result(newer, {n});
                    if (before != after)
                        throw std::runtime_error(std::string("C16: ") + l.what +
                                                 " changed an answer at n=" + std::to_string(n) +
                                                 "\n" + write(newer));
                    ++checks;
                }
                // Hand-checked answers, so a shape that is self-consistently
                // wrong cannot pass: the body runs at least once, `continue`
                // skips the rest of the body, `break` leaves.
                ++cases;
            }
            // The plain loop answers max(n, 1): the body runs before the test.
            if (result(lower(loops[0].rotated), {0}) != std::optional<uint64_t>{1} ||
                result(lower(loops[0].rotated), {5}) != std::optional<uint64_t>{5})
                throw std::runtime_error("C16: the rotated do-while lost its post-test");
            // continue at i == 2 skips one increment of 10: n=3 counts i=1 and
            // i=3; n=0 runs exactly one iteration.
            if (result(lower(loops[1].rotated), {3}) != std::optional<uint64_t>{20} ||
                result(lower(loops[1].rotated), {0}) != std::optional<uint64_t>{10})
                throw std::runtime_error("C16: continue does not skip to the condition");
            // break at i == 2 leaves with 2; below that the condition decides.
            if (result(lower(loops[2].rotated), {9}) != std::optional<uint64_t>{2} ||
                result(lower(loops[2].rotated), {1}) != std::optional<uint64_t>{1})
                throw std::runtime_error("C16: break leaves at the wrong value");
            ++checks;
            ++cases;
        }
        // C17: a reduction loop gets a second accumulator over an unrolled
        // pair, so the loop's recurrence is one fold per TWO elements instead
        // of one per element. It is the one pass here that spends bindings on
        // purpose, so it runs under a size budget: the rows it spends have to
        // be rows the module already saved, and no module may end above the
        // rows it was lowered with. `split_growth` is the profile that skips
        // that accounting and takes the cost on purpose.
        {
            const std::string sum_loop =
                "lair 4.0;module @m{fn @f(%n:i64)->i64{^entry:jump ^loop(0, 0);"
                "^loop(%acc:i64,%i:i64):%c = slt %i, %n : i64; br %c, ^body(), ^done(%acc, %i);"
                "^body():%next = add %acc, %i : i64;%step = add %i, 1 : i64;"
                "jump ^loop(%next, %step);"
                "^done(%r:i64,%last:i64):ret %r;}}";
            // Folds feeding an accumulator that the loop carries: one before the
            // split, two after, because each accumulator now folds every other
            // element.
            // The accumulators are the parameters named `%acc...` (the counter is
            // `%i`), so this counts the folds that advance an accumulator.
            auto folds = [](const Module& m) {
                size_t count = 0;
                for (const auto& f : m.functions) {
                    if (f.name != "@f")
                        continue;
                    std::vector<std::string> carried; // the loop's accumulators
                    for (const auto& b : f.blocks)
                        if (b.label == "^loop")
                            for (const auto& p : b.params)
                                if (p.name.starts_with("%acc"))
                                    carried.push_back(p.name);
                    for (const auto& b : f.blocks)
                        for (const auto& inst : b.bindings) {
                            if (inst.op != "add")
                                continue;
                            for (const auto& arg : inst.args)
                                if (std::find(carried.begin(), carried.end(), arg.text) !=
                                    carried.end()) {
                                    ++count;
                                    break;
                                }
                        }
                }
                return count;
            };
            auto original = read(sum_loop);
            verify(original);
            // Default budget: the split is enabled, but this module is one
            // bare loop — the pass saves nothing here, so there is nothing to
            // spend on a second body and the loop stays rolled.
            auto plain = original;
            auto without = optimize(plain, {10000000, 1000000});
            if (without.split != 0 || count_blocks(plain, "@f") != count_blocks(original, "@f") ||
                folds(plain) != 1)
                throw std::runtime_error("C17: the split spent rows the module did not save\n" +
                                         write(plain));
            auto optimized = original;
            auto report = optimize(optimized, OptimizeBudget{.split_reductions = true, .split_growth = true});
            verify(optimized);
            if (report.split != 1)
                throw std::runtime_error("C17: a canonical reduction loop was not split\n" +
                                         write(optimized));
            if (folds(optimized) != 2)
                throw std::runtime_error("C17: the loop does not carry two folds\n" +
                                         write(optimized));
            // The two chains meet in exactly one combine block, reached from
            // both exits.
            {
                size_t combines = 0;
                for (const auto& f : optimized.functions)
                    if (f.name == "@f")
                        for (const auto& b : f.blocks)
                            if (b.label.ends_with(".combine"))
                                ++combines;
                if (combines != 1)
                    throw std::runtime_error("C17: expected one combine block, found " +
                                             std::to_string(combines) + "\n" + write(optimized));
            }
            // The split value must equal the sequential one at every trip
            // count — zero and one included, which is where an identity and a
            // missing tail show up.
            for (uint64_t n = 0; n <= 40; ++n) {
                const auto got = result(optimized, {n});
                if (got != result(original, {n}))
                    throw std::runtime_error("C17: the split changed an observation at n=" +
                                             std::to_string(n) + "\n" + write(optimized));
                ++checks;
            }
            // Idempotence: the split shape has three header parameters and a
            // mid-loop test, so a second run has nothing to match.
            auto twice = optimized;
            auto again = optimize(twice, OptimizeBudget{.split_reductions = true, .split_growth = true});
            if (again.split != 0 || result(twice, {12}) != result(original, {12}))
                throw std::runtime_error("C17: the split is not a fixpoint\n" + write(twice));
            ++cases;
        }
        // C17's size budget is the reason the pass can default on: a loop is
        // unrolled when the rest of the module paid for the copy, and the
        // module still ends no larger than it was lowered.
        {
            const std::string paid =
                "lair 4.0;module @m{"
                "fn @f(%n:i64)->i64{^entry:jump ^loop(0, 0);"
                "^loop(%acc:i64,%i:i64):%c = slt %i, %n : i64; br %c, ^body(), ^done(%acc);"
                "^body():%next = add %acc, %i : i64;%step = add %i, 1 : i64;"
                "jump ^loop(%next, %step);"
                "^done(%r:i64):ret %r;}"
                "fn @g(%x:i64)->i64{^entry:%a = add %x, 1 : i64;%b = mul %a, 2 : i64;"
                "%c = sub %b, %b : i64;%d = add %c, %c : i64;%e = mul %d, 0 : i64;"
                "%un = add %e, 7 : i64;ret %x;}}";
            auto rows = [](const Module& m) {
                size_t total = 0;
                for (const auto& f : m.functions)
                    for (const auto& b : f.blocks)
                        total += b.bindings.size();
                return total;
            };
            auto before = read(paid);
            verify(before);
            auto after = before;
            auto report = optimize(after, {10000000, 1000000});
            if (report.split != 1)
                throw std::runtime_error("C17: a loop whose module saved rows was not split\n" +
                                         write(after));
            if (rows(after) > rows(before))
                throw std::runtime_error("C17: the split outgrew the module's own lowering\n" +
                                         write(after));
            for (uint64_t n = 0; n <= 12; ++n)
                if (result(after, {n}) != result(before, {n}))
                    throw std::runtime_error("C17: the paid split changed an answer at n=" +
                                             std::to_string(n) + "\n" + write(after));
            ++checks;
            ++cases;
        }
        // C17 controls, each one a real rule of the pass.
        {
            // A mul reduction: the second accumulator must start at the fold's
            // identity, which is 1 here — 0 would zero the product.
            const std::string mul_loop =
                "lair 4.0;module @m{fn @f(%n:i64)->i64{^entry:jump ^loop(0, 1);"
                "^loop(%i:i64,%acc:i64):%c = slt %i, %n : i64; br %c, ^body(), ^done(%acc);"
                "^body():%next = mul %acc, 2 : i64;%step = add %i, 1 : i64;"
                "jump ^loop(%step, %next);"
                "^done(%r:i64):ret %r;}}";
            auto original = read(mul_loop);
            verify(original);
            auto optimized = original;
            auto report = optimize(optimized, OptimizeBudget{.split_reductions = true, .split_growth = true});
            verify(optimized);
            if (report.split != 1)
                throw std::runtime_error("C17: a mul reduction was not split\n" + write(optimized));
            for (uint64_t n = 0; n <= 8; ++n)
                if (result(optimized, {n}) != result(original, {n}))
                    throw std::runtime_error("C17: the mul identity is wrong at n=" +
                                             std::to_string(n) + "\n" + write(optimized));
            // A side effect in the body would run twice.
            const std::string effect_loop =
                "lair 4.0;module @m{fn @g(%x:i64)->i64{^entry:%a = add %x, 1 : i64;"
                "%b = mul %a, 2 : i64;ret %b;}"
                "fn @f(%n:i64)->i64{^entry:jump ^loop(0, 0);"
                "^loop(%acc:i64,%i:i64):%c = slt %i, %n : i64; br %c, ^body(), ^done(%acc);"
                "^body():%w = call @g(%i) : i64;%next = add %acc, %w : i64;"
                "%step = add %i, 1 : i64;jump ^loop(%next, %step);"
                "^done(%r:i64):ret %r;}}";
            auto effect = read(effect_loop);
            verify(effect);
            if (optimize(effect, OptimizeBudget{.split_reductions = true, .split_growth = true}).split != 0)
                throw std::runtime_error("C17: a loop with a call in its body was split\n" +
                                         write(effect));
            // The accumulator read twice in the body cannot be split: the
            // second reader needs the value the first fold just made.
            const std::string twice_loop =
                "lair 4.0;module @m{fn @f(%n:i64)->i64{^entry:jump ^loop(0, 0);"
                "^loop(%acc:i64,%i:i64):%c = slt %i, %n : i64; br %c, ^body(), ^done(%acc);"
                "^body():%probe = mul %acc, 2 : i64;%next = add %acc, %probe : i64;"
                "%step = add %i, 1 : i64;jump ^loop(%next, %step);"
                "^done(%r:i64):ret %r;}}";
            auto twice = read(twice_loop);
            verify(twice);
            if (optimize(twice, OptimizeBudget{.split_reductions = true, .split_growth = true}).split != 0)
                throw std::runtime_error("C17: a twice-read accumulator was split\n" +
                                         write(twice));
            // A step of two is not the canonical one, and the pass assumes it.
            const std::string stride_loop =
                "lair 4.0;module @m{fn @f(%n:i64)->i64{^entry:jump ^loop(0, 0);"
                "^loop(%acc:i64,%i:i64):%c = slt %i, %n : i64; br %c, ^body(), ^done(%acc);"
                "^body():%next = add %acc, %i : i64;%step = add %i, 2 : i64;"
                "jump ^loop(%next, %step);"
                "^done(%r:i64):ret %r;}}";
            auto stride = read(stride_loop);
            verify(stride);
            if (optimize(stride, OptimizeBudget{.split_reductions = true, .split_growth = true}).split != 0)
                throw std::runtime_error("C17: a stride-2 loop was split\n" + write(stride));
            // The emitter's joined exits read the loop's value BY NAME from a
            // dominated block instead of taking it as an edge argument; that
            // block has to adopt the combined value or it returns one
            // accumulator's half.
            const std::string named_exit =
                "lair 4.0;module @m{fn @f(%n:i64)->i64{^entry:jump ^loop(0, 0);"
                "^loop(%acc:i64,%i:i64):%c = slt %i, %n : i64; br %c, ^body(), ^done();"
                "^body():%next = add %acc, %i : i64;%step = add %i, 1 : i64;"
                "jump ^loop(%next, %step);"
                "^done():ret %acc;}}";
            auto named = read(named_exit);
            verify(named);
            auto named_optimized = named;
            auto named_report = optimize(named_optimized, OptimizeBudget{.split_reductions = true, .split_growth = true});
            verify(named_optimized);
            if (named_report.split != 1)
                throw std::runtime_error("C17: a by-name exit was not split\n" +
                                         write(named_optimized));
            for (uint64_t n = 0; n <= 20; ++n)
                if (result(named_optimized, {n}) != result(named, {n}))
                    throw std::runtime_error("C17: the by-name exit returns half the sum at n=" +
                                             std::to_string(n) + "\n" + write(named_optimized));
            ++cases;
        }
        // AIR strength reduction: a literal power of two multiplies as a shift.
        // The oracle sweeps the operands at their width, so the wrap is checked.
        {
            struct Case {
                const char* source;
                const char* width;
                size_t shifts;
            };
            const std::vector<Case> cases_ = {
                {"air 4.0;module @m{def @f(%x:i64,%y:i64)->i64 as ^r{"
                 "let %a = mul(%x, 8:i64); let %b = mul(16:i64, %y); "
                 "let %c = add(%a, %b); <%c | ^r>}}",
                 "i64", 2},
                // i8: 128 is 2^7, the top bit; the product wraps.
                {"air 4.0;module @m{def @f(%x:i8,%y:i8)->i8 as ^r{"
                 "let %a = mul(%x, 128:i8); let %b = mul(%y, 2:i8); "
                 "let %c = add(%a, %b); <%c | ^r>}}",
                 "i8", 2},
            };
            for (const auto& c : cases_) {
                auto before = read(c.source);
                verify(before);
                auto after = before;
                auto report = optimize_air(after, OptimizeBudget{.shift_powers = true});
                verify(after);
                if (report.strength != c.shifts || count_op(after, "@f", "mul") != 0 ||
                    count_op(after, "@f", "shl") != c.shifts)
                    throw std::runtime_error("strength: expected " + std::to_string(c.shifts) +
                                             " shl\n" + write(after));
                const bool narrow = std::string(c.width) == "i8";
                const uint64_t top = narrow ? 255 : 1000;
                for (uint64_t x = 0; x <= top; x += narrow ? 1 : 37)
                    for (uint64_t y = 0; y <= top; y += narrow ? 3 : 41) {
                        if (result(before, {x, y}) != result(after, {x, y}))
                            throw std::runtime_error("strength: observation changed\n" + write(after));
                        ++checks;
                    }
                // Default options keep the multiply (the shift is an opt-in trade).
                auto off = before;
                auto off_report = optimize_air(off);
                if (off_report.strength || count_op(off, "@f", "shl") != 0)
                    throw std::runtime_error("strength: rewritten without shift_powers");
                // A literal of 3 is not a power of two: the multiply stays.
                auto kept = read("air 4.0;module @m{def @f(%x:i64)->i64 as ^r{"
                                 "let %a = mul(%x, 3:i64); <%a | ^r>}}");
                auto kept_after = kept;
                auto kept_report = optimize_air(kept_after, OptimizeBudget{.shift_powers = true});
                if (kept_report.strength || count_op(kept_after, "@f", "mul") != 1)
                    throw std::runtime_error("strength: a non-power-of-two was rewritten");
                ++cases;
            }
        }
        // AIR if-conversion, opt-in with convert_select: both arms cut to the
        // exit with pure bindings, so the branch becomes one select.
        {
            const std::string diamond =
                "air 4.0;module @m{def @f(%x:i64)->i64 as ^r{"
                "let %c = slt(%x, 0:i64); if %c {let %a = sub(0:i64, %x); <%a | ^r>} "
                "else {let %b = mul(%x, 3:i64); let %d = add(%b, 1:i64); <%d | ^r>}}}";
            auto original = read(diamond);
            verify(original);
            auto converted = original;
            auto report = optimize_air(converted, OptimizeBudget{.convert_select = true});
            verify(converted);
            if (report.ifselects != 1 || count_op(converted, "@f", "select") != 1 ||
                count_blocks(converted, "@f") != 1)
                throw std::runtime_error("if-select: the diamond was not converted\n" + write(converted));
            const std::vector<uint64_t> probes = {0, 1, 2, 77, 1ull << 62, ~0ull, ~0ull - 5,
                                                  0x8000000000000000ull, 0x7fffffffffffffffull};
            for (uint64_t x : probes) {
                if (result(original, {x}) != result(converted, {x}))
                    throw std::runtime_error("if-select: observation changed at " + std::to_string(x) +
                                             "\n" + write(converted));
                ++checks;
            }
            // Default options: the same program is left as a branch.
            auto plain = original;
            auto plain_report = optimize_air(plain);
            if (plain_report.ifselects || count_op(plain, "@f", "select") != 0 || count_blocks(plain, "@f") < 3)
                throw std::runtime_error("if-select: converted without convert_select");
            // An arm that cuts to a join is not a leaf of the exit: kept.
            auto join_arm = read(
                "air 4.0;module @m{def @f(%x:i64)->i64 as ^r{"
                "join ^k(%v:i64) {<%v | ^r>} in {"
                "let %c = slt(%x, 0:i64); if %c {let %a = sub(0:i64, %x); <%a | ^k>} "
                "else {<%x | ^k>}}}}");
            verify(join_arm);
            auto join_after = join_arm;
            auto join_report = optimize_air(join_after, OptimizeBudget{.convert_select = true});
            if (join_report.ifselects || count_op(join_after, "@f", "select") != 0)
                throw std::runtime_error("if-select: converted an arm that cuts to a join");
            // Too many speculated bindings: the arms run only on their own branch.
            auto heavy = read(
                "air 4.0;module @m{def @f(%x:i64)->i64 as ^r{"
                "let %c = slt(%x, 0:i64); if %c {let %a = sub(0:i64, %x); let %b = mul(%a, 3:i64); "
                "let %e = add(%b, 5:i64); let %g = mul(%e, %e); <%g | ^r>} "
                "else {let %h = mul(%x, 7:i64); let %i = add(%h, 9:i64); <%i | ^r>}}}");
            verify(heavy);
            auto heavy_after = heavy;
            auto heavy_report = optimize_air(heavy_after, OptimizeBudget{.convert_select = true});
            if (heavy_report.ifselects || count_op(heavy_after, "@f", "select") != 0)
                throw std::runtime_error("if-select: speculated more than the limit");
            ++cases;
        }
        // The reference examples survive the pass.
        for (std::string name : {"tick", "guard", "sum"}) {
            std::ifstream in("../LAIR/examples/" + name + ".lair");
            std::string text((std::istreambuf_iterator<char>(in)), {});
            auto l = lower(text);
            auto r = optimize(l);
            std::string entry = name == "guard" ? "@checked_square" : "@" + name;
            auto before = result(read(text), {3}, entry);
            auto after = result(l, {3}, entry);
            if (before != after)
                throw std::runtime_error("example changed " + name);
            if (r.exhausted)
                throw std::runtime_error("example exhausted budget");
        }
        std::cout << cases << " programs, " << checks
                  << " oracle observations + budget and call checks: PASS\n";
    } catch (const std::exception& e) {
        std::cerr << "after " << cases << " cases: " << e.what() << '\n';
        return 1;
    }
}
