// aireval — evaluate one function of an emitted AIR 4 program, either over an
// argument sweep (one integer parameter, what `pride-run` uses) or once with an
// explicit argument list (`--at A,B,...`, any arity, including none).
//
// The compiler ends at AIR 4: there is no backend, so nothing executes a .pie
// program. That leaves emitter changes (control-flow shapes, dispatch) with
// shape tests only. This tool closes the gap the cheap way: it lowers the AIR
// text and evaluates it with the same independent oracle the optimizer harness
// uses, so an emitted program can be checked against expected results and two
// emitter shapes can be diffed on identical inputs:
//
//   ./pfrontc case.pie --emit-air4 -o /tmp/old.air    # before a change
//   ./pfrontc case.pie --emit-air4 -o /tmp/new.air    # after a change
//   build/aireval /tmp/old.air @classify 0 40 | tail -1
//   build/aireval /tmp/new.air @classify 0 40 | tail -1
//
// Both must print the same `checksum`; `steps` is the dynamic work of the
// sweep (blocks executed), which is the number a dispatch rewrite is trying to
// lower. The oracle below is a copy of the one in tests/optimize.cpp: it shares
// no compile/opt code with the library, so it cannot agree by construction.
#include "optimize.hpp"
#include "version.hpp"
#include "syntax/witness.hpp"
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>
namespace {
using namespace air4;
struct Oracle {
    const Module& module;
    size_t fuel = 200000;
    uint64_t next_slot = 1; // per-observation stack() ids
    std::map<uint64_t, uint64_t> memory; // per-observation store/load cells
    uint64_t steps = 0; // blocks executed across every observation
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
            ++steps;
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

Module load(const std::string& source) {
    auto m = read(source);
    verify(m);
    if (!m.low)
        lower(m);
    verify(m);
    return m;
}
} // namespace

int main(int argc, char** argv) {
    if (argc >= 2 && (std::string_view(argv[1]) == "--version" || std::string_view(argv[1]) == "-V")) {
        std::cout << "aireval (Pridec) " << air4::pride_version << '\n'
                  << "  AIR 4 value interpreter (not a backend: sweeps one integer parameter,"
                     " or evaluates once with --at)" << '\n';
        return 0;
    }
    if (argc < 3) {
        std::cerr << "usage: aireval FILE FN [LO HI]      (FN takes one integer parameter)\n"
                     "       aireval FILE FN --at A,B,...  (one evaluation; `--at \"\"` for none)\n"
                     "  evaluates FN over the inclusive sweep LO..HI (default 0..8),\n"
                     "  or once with the arguments given to --at, whose count must equal FN's\n"
                     "  arity. Prints `FN(x) = value` per case, then `steps N checksum 0x...`\n";
        return 2;
    }
    const std::string path = argv[1];
    const std::string want = argv[2];
    long long lo = 0, hi = 8;
    /*
     Two shapes, because a value table needs both: a SWEEP of one parameter
     (what `pride-run` does, and what the eight match-dispatch tables pin) and a
     single call with the arguments written out (`--at`). Without the second,
     only programs that happen to expose a unary `i64 -> i64` function can have
     an expected value at all -- 12 of the 64 in tests/exec.

     The sweep stays the default and keeps its exact output, including the
     checksum, which `make test-run` pins.
    */
    bool at_mode = false;
    std::vector<uint64_t> at_args;
    if (argc >= 4 && std::string_view(argv[3]) == "--at") {
        at_mode = true;
        std::string_view list = argc >= 5 ? std::string_view(argv[4]) : std::string_view{};
        while (!list.empty()) {
            const auto comma = list.find(',');
            const std::string_view item = list.substr(0, comma);
            at_args.push_back(static_cast<uint64_t>(
                std::strtoll(std::string(item).c_str(), nullptr, 10)));
            if (comma == std::string_view::npos)
                break;
            list.remove_prefix(comma + 1);
        }
    } else if (argc >= 5) {
        lo = std::strtoll(argv[3], nullptr, 10);
        hi = std::strtoll(argv[4], nullptr, 10);
    }
    std::ifstream in(path);
    if (!in) {
        std::cerr << "aireval: cannot read " << path << "\n";
        return 2;
    }
    std::stringstream ss;
    ss << in.rdbuf();
    Module m;
    try {
        m = load(ss.str());
    } catch (const std::exception& e) {
        std::cerr << "aireval: " << path << ": " << e.what() << "\n";
        return 1;
    }
    const Function* fn = nullptr;
    for (const auto& f : m.functions)
        if (f.name == want)
            fn = &f;
    if (fn == nullptr) {
        std::cerr << "aireval: no function " << want << " in " << path << " (have:";
        for (const auto& f : m.functions)
            std::cerr << ' ' << f.name;
        std::cerr << ")\n";
        return 1;
    }
    if (at_mode) {
        if (at_args.size() != fn->params.size()) {
            std::cerr << "aireval: " << want << " takes " << fn->params.size()
                      << " parameters; --at was given " << at_args.size() << '\n';
            return 2;
        }
    } else if (fn->params.size() != 1) {
        std::cerr << "aireval: " << want << " takes " << fn->params.size()
                  << " parameters; the sweep form takes one integer parameter"
                     " (use --at A,B,... for the rest)\n";
        return 2;
    }
    Oracle o{.module = m};
    uint64_t checksum = 1469598103934665603ull; // FNV-1a over every observation
    auto mix = [&](uint64_t v) {
        checksum = (checksum ^ v) * 1099511628211ull;
    };
    size_t trapped = 0;
    /*
     One code path for both shapes: a case is a label plus its arguments, so a
     sweep is a run of one-argument cases and `--at` is a run of one case. The
     checksum mixes the same fields in the same order either way.
    */
    std::vector<std::pair<std::string, std::vector<uint64_t>>> cases;
    if (at_mode) {
        std::string label;
        for (size_t i = 0; i < at_args.size(); ++i) {
            if (i != 0)
                label += ", ";
            label += std::to_string(static_cast<long long>(at_args[i]));
        }
        cases.emplace_back(label, at_args);
    } else {
        for (long long x = lo; x <= hi; ++x)
            cases.emplace_back(std::to_string(x),
                               std::vector<uint64_t>{static_cast<uint64_t>(x)});
    }
    for (const auto& [label, argv_case] : cases) {
        std::cout << want << '(' << label << ") = ";
        try {
            const uint64_t y = o.run(*fn, argv_case, 0);
            std::cout << static_cast<long long>(y) << '\n';
            mix(1);
            mix(y);
        } catch (const std::out_of_range&) {
            std::cout << "trap\n";
            ++trapped;
            mix(2);
            mix(0);
        } catch (const std::exception& e) {
            std::cout << "error: " << e.what() << '\n';
            mix(3);
            mix(0);
            trapped++;
        }
        for (uint64_t a : argv_case)
            mix(a);
    }
    std::cout << "steps " << o.steps << " checksum 0x" << std::hex << checksum << std::dec;
    if (trapped != 0)
        std::cout << " traps " << trapped;
    std::cout << '\n';
    return 0;
}
