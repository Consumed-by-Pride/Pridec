#include "ir.hpp"
#include <sstream>

namespace air4 {
namespace {
struct Writer {
    bool low;
    std::ostringstream out;

    void params(const Params& p) {
        out << '(';
        for (size_t i = 0; i < p.size(); ++i) {
            if (i) out << ", ";
            out << p[i].name << ": " << width_name(p[i].width);
        }
        out << ')';
    }
    void value(const Value& v) {
        out << v.text;
        // A reference takes its type from its binding — AIR prints no
        // annotation on a local (P021) — so only literals carry one here.
        if (!low && v.width && !v.text.starts_with('%')) out << ":" << width_name(v.width);
    }
    void args(const vector<Value>& a, bool parens) {
        if (parens) out << '(';
        for (size_t i = 0; i < a.size(); ++i) {
            if (i) out << ", ";
            value(a[i]);
        }
        if (parens) out << ')';
    }
    void edge(const Edge& e) { out << e.label; args(e.args, true); }
    void body(const Function& f, size_t i, const string& indent) {
        const auto& block = f.blocks[i];
        for (const auto& inst : block.bindings) {
            bool call = inst.op.starts_with('@');
            out << indent << (low ? "" : "let ") << inst.name << " = ";
            if (call) out << "call ";
            out << inst.op;
            if (low && !call && inst.op != "calli") out << ' ';
            args(inst.args, !low || call || inst.op == "calli");
            bool cvt = inst.op == "trunc" || inst.op == "zext" || inst.op == "sext" ||
                       inst.op == "fpext" || inst.op == "fptrunc" || inst.op == "sitofp" ||
                       inst.op == "uitofp" || inst.op == "fptosi" || inst.op == "fptoui" ||
                       inst.op == "bitcast";
            // AIR prints a binding annotation only where the grammar has one:
            // every LAIR binding, a conversion, and the annotated bindings
            // `load`, `stack`, `fnptr` and `calli` (their result types are
            // not recoverable from the operand).
            if (low || cvt || inst.op == "load" || inst.op == "vload" || inst.op == "stack" ||
                inst.op == "fnptr" || inst.op == "calli")
                out << " : " << width_name(inst.width);
            out << ";\n";
        }
        const auto& e = block.end;
        out << indent;
        switch (e.kind) {
        case Kind::If:
        case Kind::Join:
            if (e.kind == Kind::If) { out << "if "; value(e.value); }
            else { out << "join " << e.dest; params(e.params); }
            out << " {\n";
            body(f, e.first, indent + "  ");
            out << indent << (e.kind == Kind::If ? "} else {\n" : "} in {\n");
            body(f, e.second, indent + "  ");
            out << indent << "}\n";
            return;
        case Kind::Cut:
            out << "⟨"; value(e.value); out << " | " << e.dest << "⟩\n";
            return;
        case Kind::Jump: out << "jump "; edge(e.edges[0]); break;
        case Kind::Trap: out << "trap"; break;
        case Kind::Return: out << "ret "; value(e.value); break;
        case Kind::Branch:
            out << "br "; value(e.value); out << ", "; edge(e.edges[0]);
            out << ", "; edge(e.edges[1]); break;
        }
        out << ";\n";
    }
    void function(const Function& f) {
        if (f.is_extern) {
            out << "  extern " << (low ? "fn " : "def ") << f.name;
            params(f.params);
            out << " -> " << width_name(f.result) << ";\n";
            return;
        }
        out << "  " << (f.exported ? "pub " : "") << (low ? "fn " : "def ") << f.name;
        params(f.params);
        out << " -> " << width_name(f.result);
        if (!low) out << " as " << f.exit;
        out << " {\n";
        if (low) {
            for (size_t i = 0; i < f.blocks.size(); ++i) {
                out << "  " << f.blocks[i].label;
                if (i) params(f.blocks[i].params);
                out << ":\n";
                body(f, i, "    ");
            }
        } else body(f, 0, "    ");
        out << "  }\n";
    }
};
} // namespace
string write(const Module& m) {
    Writer w{m.low, {}};
    w.out.exceptions(std::ios::badbit | std::ios::failbit);
    w.out << (m.low ? "lair" : "air") << " 4.0;\nmodule " << m.name << " {\n";
    for (size_t i = 0; i < m.functions.size(); ++i) {
        if (i) w.out << '\n';
        w.function(m.functions[i]);
    }
    w.out << "}\n";
    return std::move(w.out).str();
}
} // namespace air4
