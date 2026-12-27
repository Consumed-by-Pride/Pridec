#include "cbackend.hpp"
#include "version.hpp"
#include <algorithm>
#include <cstdlib>
#include <map>
#include <set>
#include <sstream>

namespace air4 {
namespace {

// The primitives this backend implements. Every one of them is a pure function
// of its operands in a fixed width, which is why C can carry them: the
// interpreter's arithmetic is exactly "mask to the width", including the shift
// rules, and nothing here reads memory or crosses a foreign boundary.
const std::set<string> kSupported = {
    "add", "sub", "mul", "and", "or", "xor",
    "shl", "shr", "sar", "slt", "ult", "eq",
    "trunc", "zext", "sext", "select",
};

bool is_call(const Binding& b) { return !b.op.empty() && b.op[0] == '@'; }

// A name that C will accept, from an AIR name like `%i` or `@sum`.
string ident(const string& air) {
    string out;
    for (char c : air)
        out += (c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))
                   ? c
                   : '_';
    return out;
}

string mask_of(unsigned width) {
    if (width >= 64) return "UINT64_MAX";
    std::ostringstream out;
    out << "UINT64_C(0x" << std::hex << ((uint64_t{1} << width) - 1) << ")";
    return out.str();
}

// The interpreter keeps every value pre-masked, so a literal is the number the
// parser read, and a reference is the variable of that name. `%x` in two blocks
// is the same variable there too: the reference implementation binds names in
// one flat map, and reproducing that is the point of a differential gate.
string operand(const Value& v, const std::map<string, string>& names) {
    if (!v.text.empty() && v.text[0] == '%') {
        auto found = names.find(v.text);
        if (found == names.end()) throw std::logic_error("unplaced value " + v.text);
        return found->second;
    }
    // `strtoull` accepts the leading `-` the same way the interpreter's
    // `stoull` does, and emits the wrapped value, so `-1:i8` and `255:i8` meet.
    return "UINT64_C(" + std::to_string(std::strtoull(v.text.c_str(), nullptr, 10)) + ")";
}

struct Emitter {
    std::ostringstream out;
    const Module& m;
    const std::map<string, size_t> function_index;

    Emitter(const Module& module, std::map<string, size_t> index)
        : m(module), function_index(std::move(index)) {}

    string function_name(size_t i) const { return "air_f" + std::to_string(i); }

    // Every name a function mentions becomes one function-scope variable: the
    // parameters, each block's parameters and every binding. Declaring them all
    // up front is what makes `goto` legal here.
    std::vector<string> variables(const Function& f) const {
        std::vector<string> names;
        auto add = [&](const string& air) {
            if (air.empty() || air[0] != '%') return;
            auto id = ident(air);
            if (std::find(names.begin(), names.end(), id) == names.end()) names.push_back(id);
        };
        for (const auto& p : f.params) add(p.name);
        for (const auto& b : f.blocks) {
            for (const auto& p : b.params) add(p.name);
            for (const auto& inst : b.bindings) {
                add(inst.name);
                for (const auto& extra : inst.extras) add(extra);
            }
        }
        return names;
    }

    string expression(const Binding& b, const std::map<string, string>& names) const {
        std::vector<string> a;
        for (const auto& v : b.args) a.push_back(operand(v, names));
        const unsigned w = b.width;
        const string mask = mask_of(w);
        auto arg = [&](size_t i) { return a.at(i); };
        if (is_call(b)) {
            auto found = function_index.find(b.op);
            if (found == function_index.end()) throw std::logic_error("unknown callee " + b.op);
            std::ostringstream call;
            call << function_name(found->second) << '(';
            for (size_t i = 0; i < a.size(); ++i) call << (i ? ", " : "") << a[i];
            call << ')';
            return call.str();
        }
        if (b.op == "add") return "(" + arg(0) + " + " + arg(1) + ") & " + mask;
        if (b.op == "sub") return "(" + arg(0) + " - " + arg(1) + ") & " + mask;
        if (b.op == "mul") return "(" + arg(0) + " * " + arg(1) + ") & " + mask;
        if (b.op == "and") return "(" + arg(0) + " & " + arg(1) + ")";
        if (b.op == "or") return "(" + arg(0) + " | " + arg(1) + ")";
        if (b.op == "xor") return "(" + arg(0) + " ^ " + arg(1) + ")";
        if (b.op == "eq") return "((uint64_t)(" + arg(0) + " == " + arg(1) + "))";
        if (b.op == "ult") return "((uint64_t)(" + arg(0) + " < " + arg(1) + "))";
        if (b.op == "slt")
            return "((uint64_t)(air_signed(" + arg(0) + ", " + std::to_string(w) + ") < air_signed(" +
                   arg(1) + ", " + std::to_string(w) + ")))";
        if (b.op == "shl")
            return "(air_shl(" + arg(0) + ", " + arg(1) + ", " + std::to_string(w) + "))";
        if (b.op == "shr")
            return "(air_shr(" + arg(0) + ", " + arg(1) + ", " + std::to_string(w) + "))";
        if (b.op == "sar")
            return "(air_sar(" + arg(0) + ", " + arg(1) + ", " + std::to_string(w) + "))";
        if (b.op == "trunc") return "(" + arg(0) + " & " + mask + ")";
        // zext and sext are no-ops on pre-masked values in the interpreter, and
        // they are no-ops here for the same reason: nothing re-masks on the way
        // out, so a wider width simply keeps the unsigned representation.
        if (b.op == "zext" || b.op == "sext") return arg(0);
        if (b.op == "select") return "(" + arg(0) + " ? " + arg(1) + " : " + arg(2) + ")";
        throw std::logic_error("unsupported primitive reached the emitter: " + b.op);
    }

    void function(const Function& f, size_t index) {
        // label -> block index, so an edge can bind the target's parameters
        std::map<string, size_t> label_of;
        for (size_t i = 0; i < f.blocks.size(); ++i) label_of[f.blocks[i].label] = i;
        std::map<string, string> names;
        std::set<string> used;
        auto remember = [&](const string& air) {
            if (air.empty() || air[0] != '%') return;
            const string id = ident(air);
            if (names.count(air) != 0) return;
            if (!used.insert(id).second)
                throw std::logic_error("two names share the C identifier " + id);
            names.emplace(air, id);
        };
        for (const auto& p : f.params) remember(p.name);
        for (const auto& b : f.blocks) {
            for (const auto& p : b.params) remember(p.name);
            for (const auto& inst : b.bindings) remember(inst.name);
        }

        out << "static uint64_t " << function_name(index) << '(';
        for (size_t i = 0; i < f.params.size(); ++i)
            out << (i ? ", " : "") << "uint64_t a" << i;
        if (f.params.empty()) out << "void";
        out << ")\n{\n";
        for (const auto& v : variables(f)) out << "    uint64_t " << v << " = 0;\n";
        for (size_t i = 0; i < f.params.size(); ++i)
            out << "    " << names.at(f.params[i].name) << " = a" << i << ";\n";
        for (const auto& v : variables(f)) out << "    (void)" << v << ";\n";
        if (f.blocks.size() > 1) out << "    goto air_b0;\n";
        const bool labelled = f.blocks.size() > 1;
        for (size_t i = 0; i < f.blocks.size(); ++i) {
            const auto& b = f.blocks[i];
            if (labelled) out << "air_b" << i << ":;\n";
            for (const auto& inst : b.bindings) {
                if (!inst.extras.empty())
                    throw std::logic_error("multi-result binding reached the emitter: " + inst.name);
                out << "    " << ident(inst.name) << " = " << expression(inst, names) << ";\n";
            }
            const auto& e = b.end;
            auto transfer = [&](size_t edge_index, const string& indent) {
                const auto& ed = e.edges.at(edge_index);
                auto found = label_of.find(ed.label);
                if (found == label_of.end()) throw std::logic_error("edge to unknown block");
                const auto& target = f.blocks[found->second];
                for (size_t k = 0; k < ed.args.size(); ++k)
                    out << indent << names.at(target.params.at(k).name) << " = "
                        << operand(ed.args[k], names) << ";\n";
                out << indent << "goto air_b" << found->second << ";\n";
            };
            switch (e.kind) {
            case Kind::Return:
                out << "    return " << operand(e.value, names) << ";\n";
                break;
            case Kind::Trap:
                out << "    air_trap_now();\n";
                break;
            case Kind::Jump:
                transfer(0, "    ");
                break;
            case Kind::Branch:
                out << "    if (" << operand(e.value, names) << ") {\n";
                transfer(0, "        ");
                out << "    } else {\n";
                transfer(1, "        ");
                out << "    }\n";
                break;
            default:
                throw std::logic_error("unlowered transfer reached the emitter");
            }
        }
        out << "}\n\n";
    }
};

} // namespace

// A width the subset cannot carry: the interpreter has a bit pattern for an
// integer of a known width and for nothing else. Checking this at every place a
// width appears -- signature, block parameter, binding result, operand, transfer
// -- is what keeps a float or a pointer from being emitted as if it were an i64.
string width_refusal(unsigned width, const string& where, const string& name) {
    if (is_float_width(width)) return "float " + where + " in " + name;
    if (is_ptr_width(width)) return "pointer " + where + " in " + name;
    return {};
}

string cbackend_refusal(const Module& m) {
    if (!m.globals.empty())
        return "module-level globals (gptr/load/store) are outside the scalar subset";
    for (const auto& f : m.functions) {
        if (f.variadic) return "variadic function " + f.name;
        if (auto why = width_refusal(f.result, "result", f.name); !why.empty()) return why;
        for (const auto& p : f.params) {
            if (auto why = width_refusal(p.width, "parameter", f.name); !why.empty()) return why;
        }
        if (f.is_extern) continue;
        for (const auto& b : f.blocks) {
            if (b.end.kind == Kind::If || b.end.kind == Kind::Join || b.end.kind == Kind::Cut)
                return "unlowered transfer in " + f.name;
            if (auto why = width_refusal(b.end.value.width, "transfer value", f.name); !why.empty())
                return why;
            for (const auto& p : b.params) {
                if (auto why = width_refusal(p.width, "block parameter", f.name); !why.empty())
                    return why;
            }
            for (const auto& inst : b.bindings) {
                if (!inst.extras.empty())
                    return "multi-result binding `" + inst.name + "` in " + f.name;
                if (is_call(inst)) {
                    const Function* callee = nullptr;
                    for (const auto& g : m.functions)
                        if (g.name == inst.op) callee = &g;
                    if (callee == nullptr) return "call to unknown function " + inst.op;
                    // An extern has a signature and no body here: emitting the call
                    // would produce C that does not link, which is a compile error
                    // dressed up as a translation.
                    if (callee->is_extern)
                        return "call to extern function " + inst.op + " in " + f.name +
                               " (the backend has no body to link)";
                    continue;
                }
                if (inst.op == "load" || inst.op == "vload" || inst.op == "store" ||
                    inst.op == "vstore" || inst.op == "stack" || inst.op == "addr" ||
                    inst.op == "gptr")
                    return "memory operation `" + inst.op + "` in " + f.name +
                           " (the interpreter's cell map is not a target memory model)";
                if (inst.op == "asm") return "inline asm in " + f.name;
                if (inst.op == "calli" || inst.op == "fnptr")
                    return "indirect call in " + f.name;
                if (kSupported.find(inst.op) == kSupported.end())
                    return "primitive `" + inst.op + "` in " + f.name;
                // Widths come last: a memory operation's result is a pointer and a
                // float operation's is a float, and the operation is the better
                // thing to name. This is the check that catches whatever else
                // reaches an integer op with a width C cannot carry.
                if (auto why = width_refusal(inst.width, "result", f.name); !why.empty()) return why;
                for (const auto& arg : inst.args) {
                    if (auto why = width_refusal(arg.width, "operand", f.name); !why.empty())
                        return why;
                }
            }
        }
    }
    return {};
}

string cbackend(Module m) {
    if (!m.low) lower(m);
    verify(m);
    const string refusal = cbackend_refusal(m);
    if (!refusal.empty()) throw std::invalid_argument(refusal);

    std::map<string, size_t> index;
    for (size_t i = 0; i < m.functions.size(); ++i) index[m.functions[i].name] = i;

    std::ostringstream out;
    out << "/* air4c: C translation of AIR 4 module " << m.name << " (scalar integer subset).\n"
           " * Generated from the module, not written: `AIR/tests/cbackend.sh` compiles this and\n"
           " * compares its results with the reference interpreter, case by case. */\n";
    out << "#include <setjmp.h>\n#include <stdint.h>\n#include <stdio.h>\n#include <stdlib.h>\n"
           "#include <string.h>\n\n";
    out << "static jmp_buf air_trap;\n";
    // Only a module that can trap needs the transfer. `_Noreturn` (C11) is the
    // truth about a trap and it is also what lets gcc see that a block ending in
    // one does not fall through into the next block.
    bool traps = false;
    for (const auto& f : m.functions)
        for (const auto& b : f.blocks)
            if (b.end.kind == Kind::Trap) traps = true;
    if (traps)
        out << "static _Noreturn void air_trap_now(void) { longjmp(air_trap, 1); }\n\n";
    out << "/* Pre-masked values: mask(w) keeps w bits, air_signed reads them as two's\n"
           " * complement. Both follow the interpreter this is checked against. */\n";
    out << "static inline uint64_t air_mask(unsigned w) { return w >= 64 ? UINT64_MAX : "
           "(UINT64_C(1) << w) - 1; }\n";
    out << "static inline int64_t air_signed(uint64_t v, unsigned w)\n{\n"
           "    if (w == 0 || w >= 64) return (int64_t)v;\n"
           "    v = v & air_mask(w);\n"
           "    if (v & (UINT64_C(1) << (w - 1))) return (int64_t)v - ((int64_t)1 << w);\n"
           "    return (int64_t)v;\n}\n";
    out << "static inline uint64_t air_shl(uint64_t v, uint64_t n, unsigned w)\n{\n"
           "    uint64_t m = air_mask(w);\n"
           "    n = n & m;\n"
           "    return n >= w ? 0 : (v << n) & m;\n}\n";
    out << "static inline uint64_t air_shr(uint64_t v, uint64_t n, unsigned w)\n{\n"
           "    uint64_t m = air_mask(w);\n"
           "    n = n & m;\n"
           "    return n >= w ? 0 : (v & m) >> n;\n}\n";
    out << "static inline uint64_t air_sar(uint64_t v, uint64_t n, unsigned w)\n{\n"
           "    uint64_t m = air_mask(w);\n"
           "    n = n & m;\n"
           "    if (n >= w) return air_signed(v, w) < 0 ? m : 0;\n"
           "    return (uint64_t)(air_signed(v, w) >> n) & m;\n}\n\n";

    Emitter emitter{m, index};
    for (size_t i = 0; i < m.functions.size(); ++i) {
        const auto& f = m.functions[i];
        if (f.is_extern) continue;
        out << "static uint64_t " << emitter.function_name(i) << '(';
        for (size_t k = 0; k < f.params.size(); ++k) out << (k ? ", " : "") << "uint64_t";
        if (f.params.empty()) out << "void";
        out << ");\n";
    }
    if (!m.functions.empty()) out << '\n';
    for (size_t i = 0; i < m.functions.size(); ++i) {
        if (m.functions[i].is_extern) continue;
        emitter.function(m.functions[i], i);
    }
    out << emitter.out.str();

    out << "static inline uint64_t air_arg(const char* text) { return (uint64_t)strtoll(text, NULL, 10); }\n\n";
    out << "static void air_label(char* out, size_t cap, const char* name, int argc, char** argv)\n{\n"
           "    size_t used = (size_t)snprintf(out, cap, \"%s(\", name);\n"
           "    for (int i = 0; i < argc && used < cap; ++i)\n"
           "        used += (size_t)snprintf(out + used, cap - used, \"%s%s\", i ? \", \" : \"\", argv[i]);\n"
           "    if (used < cap) snprintf(out + used, cap - used, \")\");\n}\n\n";
    out << "int main(int argc, char** argv)\n{\n";
    out << "    if (argc == 2 && (!strcmp(argv[1], \"--version\") || !strcmp(argv[1], \"-V\"))) {\n";
    out << "        printf(\"air4c (Pridec) " << pride_version
        << "\\n  AIR 4 to C: the scalar integer subset, checked against build/aireval\\n\");\n"
           "        return 0;\n    }\n";
    out << "    if (argc < 2) {\n"
           "        fprintf(stderr, \"usage: %s FUNCTION [ARG...]   (AIR function name, e.g. @sum 3)\\n\","
           " argv[0]);\n"
           "        return 2;\n    }\n";
    out << "    char label[512];\n    air_label(label, sizeof label, argv[1], argc - 2, argv + 2);\n"
           "    if (setjmp(air_trap) != 0) { printf(\"%s = trap\\n\", label); return 0; }\n";
    for (size_t i = 0; i < m.functions.size(); ++i) {
        const auto& f = m.functions[i];
        if (f.is_extern) continue;
        out << "    if (!strcmp(argv[1], \"" << f.name << "\")) {\n";
        out << "        if (argc - 2 != " << f.params.size() << ") {\n"
               "            fprintf(stderr, \"air4c: "
            << f.name << " takes " << f.params.size()
            << " parameter(s); got %d\\n\", argc - 2);\n"
               "            return 2;\n        }\n";
        out << "        printf(\"%s = %lld\\n\", label, (long long)"
            << emitter.function_name(i) << "(";
        for (size_t k = 0; k < f.params.size(); ++k)
            out << (k ? ", " : "") << "air_arg(argv[" << (k + 2) << "])";
        out << "));\n        return 0;\n    }\n";
    }
    out << "    fprintf(stderr, \"air4c: no function %s in this module\\n\", argv[1]);\n"
           "    return 2;\n}\n";
    return out.str();
}
} // namespace air4
