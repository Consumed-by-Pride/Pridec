// Test oracle only: run the two kinds of control flow directly, without
// lowering the source to evaluate it. Exhaustion is not a program trap.
#include "ir.hpp"
#include <algorithm>
#include <fstream>
#include <iostream>
#include <iterator>
#include <optional>
#include <unordered_map>

namespace {
using namespace air4;
using Bits = uint64_t;
struct Trapped {};
struct Interpreter {
    const Module& module;
    size_t fuel = 1'000'000;

    Bits call(const Function& f, const vector<Bits>& input, unsigned depth) {
        if (depth > 128) throw std::runtime_error("test call budget exhausted");
        std::unordered_map<string, Bits> vars;
        auto bind = [&](const Params& params, const vector<Bits>& bits) {
            for (size_t i = 0; i < params.size(); ++i) vars[params[i].name] = bits.at(i);
        };
        bind(f.params, input);
        auto get = [&](const Value& v) -> Bits {
            return v.text.starts_with('%') ? vars.at(v.text) : std::stoull(v.text);
        };
        auto values = [&](const vector<Value>& args) {
            vector<Bits> bits;
            for (const auto& a : args) bits.push_back(get(a));
            return bits;
        };
        auto compute = [&](const Binding& inst) -> Bits {
            auto args = values(inst.args);
            if (inst.op.starts_with('@')) {
                for (const auto& callee : module.functions)
                    if (callee.name == inst.op) return call(callee, args, depth + 1);
                throw std::runtime_error("missing callee");
            }
            Bits a = args.at(0), b = args.at(1);
            if (inst.op == "eq") return a == b;
            if (inst.op == "ult") return a < b;
            Bits mask = UINT64_MAX >> (64 - inst.width);
            if (inst.op == "add") return (a + b) & mask;
            if (inst.op == "sub") return (a - b) & mask;
            if (inst.op == "mul") return (a * b) & mask;
            throw std::runtime_error("unexpected operation");
        };
        struct Target { size_t block; const Params* params; };
        std::unordered_map<string, Target> targets;
        if (module.low) for (size_t i = 0; i < f.blocks.size(); ++i)
            targets.emplace(f.blocks[i].label, Target{i, &f.blocks[i].params});
        size_t pc = 0;
        auto jump = [&](const string& label, const vector<Bits>& bits) {
            const auto& target = targets.at(label);
            pc = target.block;
            bind(*target.params, bits);
        };
        while (fuel > 0) {
            --fuel;
            const auto& b = f.blocks.at(pc);
            for (const auto& inst : b.bindings) vars[inst.name] = compute(inst);
            const auto& e = b.end;
            switch (e.kind) {
            case Kind::Join:
                targets.emplace(e.dest, Target{e.first, &e.params});
                pc = e.second;
                break;
            case Kind::If: pc = get(e.value) ? e.first : e.second; break;
            case Kind::Cut:
                if (e.dest == f.exit) return get(e.value);
                jump(e.dest, {get(e.value)});
                break;
            case Kind::Return: return get(e.value);
            case Kind::Branch:
            case Kind::Jump: {
                const auto& edge = e.edges.at(e.kind == Kind::Branch && !get(e.value) ? 1 : 0);
                jump(edge.label, values(edge.args));
                break;
            }
            case Kind::Trap: throw Trapped{};
            }
        }
        throw std::runtime_error("test step budget exhausted");
    }
};
std::optional<Bits> observe(const Module& m, Bits n) {
    try { return Interpreter{m}.call(m.functions.at(0), {n}, 0); }
    catch (Trapped&) { return std::nullopt; }
}
Module checked(const string& source) {
    auto m = read(source);
    verify(m);
    return m;
}
Module load(const string& file) {
    std::ifstream in(file);
    if (!in) throw std::runtime_error(file);
    return checked(string{std::istreambuf_iterator<char>(in), {}});
}
size_t count = 0;
void test(const string& name, const Module& m) {
    auto check = [&](Bits n, std::optional<Bits> expected) {
        if (observe(m, n) != expected) throw std::runtime_error(name + " failed for " + std::to_string(n));
        ++count;
    };
    if (name == "sum") {
        for (Bits n : {0, 1, 3, 92682}) check(n, (n * (n + 1) / 2) & UINT32_MAX);
    } else for (Bits x = 0; x < 256; ++x) {
        if (name == "tick") check(x, std::min<Bits>(x + 1, 255));
        else if (x < 16) check(x, x*x);
        else check(x, std::nullopt);
    }
}
}
int main() {
    for (string name : {"tick", "guard", "sum"}) {
        auto air = load("examples/" + name + ".air");
        test(name, air);
        test(name, load("../LAIR/examples/" + name + ".lair"));
        lower(air);
        test(name, checked(write(air)));
    }
    auto wrong = write(load("../LAIR/examples/guard.lair"));
    wrong.replace(wrong.find("16 : i8"), 2, "17");
    if (observe(checked(wrong), 16) != 0) throw std::runtime_error("missed threshold control");
    std::cout << count << " input checks + well-typed wrong translation control: PASS\n";
}
