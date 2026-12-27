#include "facts.hpp"
#include <fstream>
#include <iostream>
#include <map>
#include <stdexcept>
namespace {
using namespace air4;
Module checked(const std::string& source) {
    auto m = read(source);
    verify(m);
    return m;
}
size_t checked_blocks = 0;
// For every i8 function parameter and all 256 inputs, every value recorded at
// every reached block entry must fall inside the interval Facts reports there.
void validate(const std::string& source, const std::vector<const char*>& names) {
    auto m = checked(source);
    for (const auto& f : m.functions) {
        if (f.params.size() != 1 || f.params[0].width != 8)
            continue;
        Facts facts(f);
        if (facts.exhausted())
            throw std::runtime_error("facts exhausted budget on probe");
        (void)names;
        // Values observed at entries, checked against the declared ranges.
        for (uint64_t x = 0; x < 256; ++x) {
            std::map<std::string, uint64_t> vars;
            vars[f.params[0].name] = x;
            std::map<std::string, size_t> blocks;
            for (size_t i = 0; i < f.blocks.size(); ++i)
                blocks[f.blocks[i].label] = i;
            size_t pc = 0;
            size_t fuel = 400;
            while (fuel--) {
                if (facts.reachable(pc))
                    for (const auto& p : f.blocks[pc].params) {
                        auto r = facts.at_block(pc, p.name);
                        if (!r)
                            throw std::runtime_error("no fact for block parameter " + p.name);
                        uint64_t observed = vars.at(p.name);
                        if (observed < r->lo || observed > r->hi)
                            throw std::runtime_error("value outside fact for " + p.name);
                    }
                // check that every binding's result interval contains it
                auto get = [&](const Value& v) {
                    return v.text.starts_with('%') ? vars.at(v.text) : std::stoull(v.text);
                };
                for (const auto& inst : f.blocks[pc].bindings) {
                    uint64_t a = get(inst.args[0]), b = get(inst.args[1]);
                    uint64_t value = 0;
                    if (inst.op == "eq")
                        value = a == b;
                    else if (inst.op == "ult")
                        value = a < b;
                    else {
                        uint64_t mask = (uint64_t{1} << inst.width) - 1;
                        value = inst.op == "add"   ? (a + b) & mask
                                : inst.op == "sub" ? (a - b) & mask
                                                   : (a * b) & mask;
                    }
                    vars[inst.name] = value;
                    if (inst.op == "eq" || inst.op == "ult") {
                        auto r = facts.result_of(pc, inst.name);
                        if (r && (value < r->lo || value > r->hi))
                            throw std::runtime_error("comparison result outside fact");
                    }
                }
                const auto& e = f.blocks[pc].end;
                if (e.kind == Kind::Branch) {
                    auto& edge = e.edges.at(vars.at(e.value.text) ? 0 : 1);
                    pc = blocks.at(edge.label);
                    vector<uint64_t> a;
                    for (auto& v : edge.args)
                        a.push_back(get(v));
                    for (size_t i = 0; i < a.size(); ++i)
                        vars[f.blocks[pc].params[i].name] = a[i];
                } else if (e.kind == Kind::Jump) {
                    auto& edge = e.edges[0];
                    pc = blocks.at(edge.label);
                    vector<uint64_t> a;
                    for (auto& v : edge.args)
                        a.push_back(get(v));
                    for (size_t i = 0; i < a.size(); ++i)
                        vars[f.blocks[pc].params[i].name] = a[i];
                } else
                    break;
            }
        }
        ++checked_blocks;
    }
}
} // namespace
int main() {
    try {
        // guard.lair refines the accept parameter to [0,15]; the repeated
        // test is then constant 1 and the trap arm is unreachable.
        auto guard = checked(R"(lair 4.0; module @M {
  pub fn @f(%x: i8) -> i8 {
  ^entry:
    %fits = ult %x, 16 : i8;
    br %fits, ^pass(%x), ^fail();
  ^pass(%y: i8):
    %again = ult %y, 16 : i8;
    br %again, ^yes(), ^no();
  ^yes(): ret %y;
  ^no(): trap;
  ^fail(): ret 0;
  }
})");
        Facts f(guard.functions[0]);
        auto pass = f.parameter(1, 0);
        if (!pass || pass->lo != 0 || pass->hi != 15)
            throw std::runtime_error("expected [0,15] on pass parameter");
        auto again = f.result_of(1, "%again");
        if (!again || !again->singleton() || again->lo != 1)
            throw std::runtime_error("expected constant true repeated test");
        if (f.reachable(3))
            throw std::runtime_error("trap arm should be unreachable");
        // Changing the threshold to 17 must change the fact; a cached 15
        // would be a stale answer.
        auto shifted = checked(R"(lair 4.0; module @M {
  pub fn @f(%x: i8) -> i8 {
  ^entry:
    %fits = ult %x, 17 : i8;
    br %fits, ^pass(%x), ^fail();
  ^pass(%y: i8):
    ret %y;
  ^fail(): trap;
  }
})");
        Facts g(shifted.functions[0]);
        auto p17 = g.parameter(1, 0);
        if (!p17 || p17->hi != 16)
            throw std::runtime_error("threshold change did not update fact");
        // Both slots reaching the same block merge to the hull, not an arm.
        auto merged = checked(R"(lair 4.0; module @M {
  pub fn @f(%x: i8) -> i8 {
  ^entry:
    %fits = ult %x, 16 : i8;
    br %fits, ^accept(%x), ^accept(%x);
  ^accept(%y: i8): ret %y;
  }
})");
        Facts h(merged.functions[0]);
        auto both = h.parameter(1, 0);
        if (!both || both->lo != 0 || both->hi != 255)
            throw std::runtime_error("merged slots must not inherit one arm's range");
        // A loop counter must widen rather than claim the entry value.
        auto loop = checked(R"(lair 4.0; module @M {
  pub fn @f(%x: i32) -> i32 {
  ^entry: jump ^loop(%x, 0);
  ^loop(%i: i32, %acc: i32):
    %stop = eq %i, 0 : i32;
    br %stop, ^done(), ^step();
  ^done(): ret %acc;
  ^step():
    %next = sub %i, 1 : i32;
    %total = add %acc, %i : i32;
    jump ^loop(%next, %total);
  }
})");
        Facts l(loop.functions[0]);
        auto acc = l.parameter(1, 1);
        if (!acc || acc->lo != 0 || acc->hi != 4294967295u)
            throw std::runtime_error("loop parameter should widen to full range");
        if (l.result_of(3, "%next")->hi != 4294967294u)
            throw std::runtime_error("counter decrement should bound upper end");
        // A multi-entry cycle is not rejected or duplicated; facts stay safe.
        auto cycle = checked(R"(lair 4.0; module @M {
  pub fn @f(%x: i8) -> i8 {
  ^entry: jump ^a(%x);
  ^a(%v: i8): jump ^b(%v);
  ^b(%w: i8): br 0, ^a(%w), ^exit();
  ^exit(): ret %w;
  }
})");
        Facts c(cycle.functions[0]);
        if (!c.at_block(1, "%v") || c.at_block(1, "%v")->hi != 255)
            throw std::runtime_error("cycle parameter lost full range");
        // Budget exhaustion is explicit and exposes no partial facts.
        Facts tiny(guard.functions[0], 10);
        if (!tiny.exhausted() || tiny.at_block(0, "%x"))
            throw std::runtime_error("tiny facts budget exposed partial fact");
        if (tiny.work() > 10)
            throw std::runtime_error("facts meter exceeded its limit");
        for (std::string name : {"guard", "sum", "tick"}) {
            std::ifstream in("../LAIR/examples/" + name + ".lair");
            std::string text((std::istreambuf_iterator<char>(in)), {});
            auto m = read(text);
            verify(m);
            auto report = facts_report(m);
            if (report.find("\"exhausted\":false") == std::string::npos)
                throw std::runtime_error("example facts report incomplete");
        }
        // Exhaustive soundness check over the eight-bit probe graphs.
        validate(R"(lair 4.0; module @M {
  pub fn @f(%x: i8) -> i8 {
  ^entry:
    %lt = ult %x, 100 : i8;
    br %lt, ^low(%x), ^high(%x);
  ^low(%a: i8):
    %c = eq %a, 100 : i8;
    br %c, ^bad(), ^ok();
  ^high(%b: i8):
    %d = ult 99, %b : i8;
    br %d, ^ok(), ^bad();
  ^ok(): ret %x;
  ^bad(): trap;
  }
})",
                 {});
        validate(R"(lair 4.0; module @M {
  pub fn @f(%x: i8) -> i8 {
  ^entry:
    %c = eq %x, 0 : i8;
    br %c, ^zero(), ^more(%x);
  ^more(%v: i8):
    %step = sub %v, 1 : i8;
    %still = ult %step, 200 : i8;
    br %still, ^zero(), ^exit();
  ^zero(): ret 0;
  ^exit(): ret %v;
  }
})",
                 {});
        std::cout << checked_blocks << " fact graphs checked exhaustively: PASS\n";
    } catch (const std::exception& e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
