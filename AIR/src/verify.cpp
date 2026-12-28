#include "ir.hpp"
#include <charconv>
#include <unordered_map>
#include <unordered_set>

namespace air4 {
namespace {
using Signatures = std::unordered_map<string, const Function*>;
using Globals = std::unordered_map<string, const Global*>;
struct Checker {
    const Signatures& signatures;
    const Globals& globals;
    Function& f;
    bool low = false; // LAIR surface: it has forms the AIR 4 grammar does not
    std::unordered_set<string> declared, labels;
    std::unordered_map<string, unsigned> available;
    std::unordered_map<string, const Params*> targets;

    Checker(const Signatures& signatures, const Globals& globals, Function& f)
        : signatures(signatures), globals(globals), f(f) {}

    void define(Location at, const string& name, unsigned width) {
        if (!declared.insert(name).second) at.fail("duplicate definition " + name);
        available.emplace(name, width);
    }
    void bind(Location at, const Params& params) {
        for (const auto& p : params) define(at, p.name, p.width);
    }
    void leave(const Params& params, const Block& b) {
        for (const auto& p : params) available.erase(p.name);
        for (const auto& inst : b.bindings) {
            available.erase(inst.name);
            for (const auto& extra : inst.extras) available.erase(extra);
        }
    }
    unsigned value(const Value& v, unsigned expected = 0) const {
        unsigned w;
        if (v.text.starts_with('%')) {
            auto it = available.find(v.text);
            if (it == available.end()) v.at.fail("undefined or non-dominating value " + v.text);
            w = it->second;
        } else {
            w = v.width ? v.width : expected;
            // LAIR attaches a literal's width from the operand context
            // (text.md); where the context names no particular width —
            // a stack size, an addr offset, a raw calli argument — a bare
            // natural stands in as i64 for the range check.
            if (!w) w = 64;
            const bool dotted = v.text.find('.') != std::string_view::npos;
            if (dotted || is_float_width(w)) {
                // `1.5` is an IEEE-754 value: it needs a float width. An
                // integer in a float position is that exact value.
                if (!is_float_width(w)) {
                    v.at.fail("decimal literal needs a float width");
                } else {
                    double d;
                    auto r = std::from_chars(v.text.data(), v.text.data() + v.text.size(), d);
                    if (r.ec != std::errc{} || r.ptr != v.text.data() + v.text.size())
                        v.at.fail("literal is not a decimal");
                }
            } else {
                uint64_t bits;
                auto r = std::from_chars(v.text.data(), v.text.data() + v.text.size(), bits);
                if (r.ec != std::errc{} || (w < 64 && bits >= (uint64_t{1} << w)))
                    v.at.fail("literal out of range for " + width_name(w));
            }
        }
        if (expected && w != expected)
            v.at.fail("expected " + width_name(expected) + ", got " + width_name(w));
        return w;
    }
    void arguments(Location at, const vector<Value>& args, const Params& params,
                   bool variadic = false) const {
        if (variadic) {
            // A variadic callee checks the fixed prefix exactly; trailing
            // operands are well-typed values of any width (air.md).
            if (args.size() < params.size()) at.fail("variadic call needs the fixed arguments");
            for (size_t i = 0; i < params.size(); ++i) value(args[i], params[i].width);
            for (size_t i = params.size(); i < args.size(); ++i) value(args[i]);
            return;
        }
        if (args.size() != params.size()) at.fail("argument count mismatch");
        for (size_t i = 0; i < args.size(); ++i) value(args[i], params[i].width);
    }
    void bindings(Block& b) {
        for (auto& inst : b.bindings) {
            if (!inst.extras.empty() && inst.op != "asm")
                inst.at.fail("only asm bindings take multiple results");
            if (inst.op.starts_with('@')) {
                auto it = signatures.find(inst.op);
                if (it == signatures.end()) inst.at.fail("unknown function " + inst.op);
                const auto& callee = *it->second;
                arguments(inst.at, inst.args, callee.params, callee.variadic);
                if (inst.width && inst.width != callee.result) inst.at.fail("wrong call result width");
                inst.width = callee.result;
            } else if (inst.op == "trunc" || inst.op == "zext" || inst.op == "sext" ||
                       inst.op == "fpext" || inst.op == "fptrunc" || inst.op == "sitofp" ||
                       inst.op == "uitofp" || inst.op == "fptosi" || inst.op == "fptoui" ||
                       inst.op == "bitcast") {
                if (inst.args.size() != 1) inst.at.fail("conversion takes exactly one operand");
                if (!inst.width) inst.at.fail("conversion needs a result type");
                unsigned in = value(inst.args[0]);
                if (inst.op == "bitcast" && (is_ptr_width(in) || is_ptr_width(inst.width))) {
                    // A pointer's bits are its address: the one pointer/integer
                    // conversion is between `ptr` and `i64`.
                    bool to_addr = is_ptr_width(inst.width) && in == 64;
                    bool from_addr = is_ptr_width(in) && inst.width == 64;
                    if (!to_addr && !from_addr)
                        inst.at.fail("bitcast converts a pointer only to or from i64");
                } else if (inst.op == "bitcast") {
                    unsigned from = bit_width(in);
                    if (from == 0 || bit_width(inst.width) != from)
                        inst.at.fail("bitcast needs two types of equal bit size");
                } else if (inst.op == "fpext" || inst.op == "fptrunc") {
                    bool widening = inst.op == "fpext";
                    if (in != (widening ? kF32Width : kF64Width) ||
                        inst.width != (widening ? kF64Width : kF32Width))
                        inst.at.fail(widening ? "fpext goes from f32 to f64"
                                              : "fptrunc goes from f64 to f32");
                } else if (inst.op == "sitofp" || inst.op == "uitofp") {
                    if (!is_int_width(in) || in == 1 || !is_float_width(inst.width))
                        inst.at.fail("integer to float conversion needs an integer operand "
                                     "and a float result");
                } else if (inst.op == "fptosi" || inst.op == "fptoui") {
                    if (!is_float_width(in) || !is_int_width(inst.width) || inst.width == 1)
                        inst.at.fail("float to integer conversion needs a float operand "
                                     "and an integer result");
                } else if (!is_int_width(in) || !is_int_width(inst.width)) {
                    inst.at.fail("integer conversion needs integer types");
                } else {
                    bool narrower = inst.op == "trunc";
                    if (narrower ? !(inst.width < in) : !(inst.width > in))
                        inst.at.fail(inst.op + " result " + width_name(inst.width) +
                                     " does not differ from operand " + width_name(in) +
                                     (narrower ? " in the narrowing direction"
                                               : " in the widening direction"));
                }
            } else if (inst.op == "load") {
                if (inst.args.size() != 1) inst.at.fail("load takes exactly one operand");
                if (!inst.width) inst.at.fail("load needs a result type");
                if (value(inst.args[0], kPtrWidth) != kPtrWidth)
                    inst.at.fail("load operand must be ptr");
            } else if (inst.op == "vload") {
                if (inst.args.size() != 1) inst.at.fail("vload takes exactly one operand");
                if (!inst.width) inst.at.fail("vload needs a result type");
                if (value(inst.args[0], kPtrWidth) != kPtrWidth)
                    inst.at.fail("vload operand must be ptr");
            } else if (inst.op == "store" || inst.op == "vstore") {
                if (inst.args.size() != 2)
                    inst.at.fail(inst.op + " takes a pointer and a value");
                if (value(inst.args[0], kPtrWidth) != kPtrWidth)
                    inst.at.fail(inst.op + " target must be ptr");
                inst.width = value(inst.args[1], inst.width);
            } else if (inst.op == "addr") {
                if (inst.args.size() != 2 && inst.args.size() != 3)
                    inst.at.fail("addr takes a pointer and an offset, plus an optional scale");
                if (value(inst.args[0], kPtrWidth) != kPtrWidth)
                    inst.at.fail("addr base must be ptr");
                if (value(inst.args[1]) == kPtrWidth)
                    inst.at.fail("addr offset must be an integer");
                if (inst.args.size() == 3) {
                    // C4: `addr base, index, scale` is `base + index*scale` — an
                    // element index that keeps its scaling multiply out of the
                    // program (one address computation instead of two). Only LAIR
                    // has the form: the optimizer introduces it, and AIR 4 keeps
                    // the byte-offset spelling the front end emits.
                    if (!low)
                        inst.at.fail("air addr takes a pointer and a byte offset");
                    const auto& scale = inst.args[2];
                    if (scale.text.starts_with('%'))
                        inst.at.fail("addr scale must be a literal element size");
                    uint64_t n = 0;
                    auto r = std::from_chars(scale.text.data(),
                                             scale.text.data() + scale.text.size(), n);
                    if (r.ec != std::errc{} || r.ptr != scale.text.data() + scale.text.size() ||
                        n < 1 || n > 4096)
                        inst.at.fail("addr scale must be 1..4096");
                }
                if (inst.width && inst.width != kPtrWidth)
                    inst.at.fail("addr result must be ptr");
                inst.width = kPtrWidth;
            } else if (inst.op == "gptr") {
                if (inst.args.size() != 1) inst.at.fail("gptr takes one storage operand");
                if (!inst.args[0].text.starts_with('@'))
                    inst.at.fail("gptr operand must be a global");
                if (!globals.contains(inst.args[0].text))
                    inst.at.fail("unknown global " + inst.args[0].text);
                if (inst.width && inst.width != kPtrWidth)
                    inst.at.fail("gptr result must be ptr");
                inst.width = kPtrWidth;
            } else if (inst.op == "asm") {
                asm_check(inst);
            } else if (inst.op == "fnptr") {
                if (inst.args.size() != 1) inst.at.fail("fnptr takes one function operand");
                if (!inst.args[0].text.starts_with('@'))
                    inst.at.fail("fnptr operand must be a function");
                if (signatures.find(inst.args[0].text) == signatures.end())
                    inst.at.fail("unknown function " + inst.args[0].text);
                if (inst.width && inst.width != kPtrWidth)
                    inst.at.fail("fnptr result must be ptr");
                inst.width = kPtrWidth;
            } else if (inst.op == "calli") {
                if (inst.args.empty()) inst.at.fail("calli needs a code pointer operand");
                if (value(inst.args[0], kPtrWidth) != kPtrWidth)
                    inst.at.fail("calli target must be ptr");
                if (!inst.width) inst.at.fail("calli needs a result type");
                for (size_t i = 1; i < inst.args.size(); ++i) value(inst.args[i]);
            } else if (inst.op == "stack") {
                if (inst.args.size() != 1)
                    inst.at.fail("stack takes exactly one operand");
                if (value(inst.args[0]) == kPtrWidth)
                    inst.at.fail("stack size must be an integer");
                if (inst.width && inst.width != kPtrWidth)
                    inst.at.fail("stack result must be ptr");
                inst.width = kPtrWidth;
            } else if (inst.op == "select") {
                // C13: `select cond, a, b` chooses a value, so it is total and
                // effect-free like any primitive — but nothing is computed that
                // the branch it replaces would not have computed: both
                // alternatives are already-computed values. The condition is
                // i1, the canonical boolean both surfaces already use for `if`
                // and `br` (`Binding::result()`), and the alternatives share the
                // binding's width, which LAIR annotates and AIR infers from the
                // first alternative.
                if (inst.args.size() != 3)
                    inst.at.fail("select takes a condition and two alternatives");
                value(inst.args[0], 1);
                unsigned w = inst.width ? inst.width : value(inst.args[1]);
                inst.width = w;
                value(inst.args[1], w);
                value(inst.args[2], w);
            } else if (inst.op == "fdiv" || inst.op == "feq" || inst.op == "flt" ||
                       inst.op == "fle") {
                // AIR binary bindings carry no annotation; LAIR's does. The
                // operand decides the width either way.
                unsigned w = value(inst.args[0], inst.width);
                if (!is_float_width(w)) {
                    inst.at.fail("float operation needs an f32 or f64 width");
                } else {
                    inst.width = w;
                    value(inst.args[1], w);
                }
            } else {
                if ((inst.op == "ult" || inst.op == "slt") && is_float_width(inst.width))
                    inst.at.fail("ult/slt order values of integer width, not floats");
                if ((inst.op == "and" || inst.op == "or" || inst.op == "xor" ||
                     inst.op == "shl" || inst.op == "sar" || inst.op == "shr") &&
                    is_float_width(inst.width))
                    inst.at.fail("bitwise/shift operations need integer widths, not floats");
                inst.width = value(inst.args[0], inst.width);
                value(inst.args[1], inst.width);
            }
            define(inst.at, inst.name, inst.result());
            for (const auto& extra : inst.extras)
                define(inst.at, extra, inst.width);
        }
    }
    // `asm "template", "constraints", (operands) : T` — the constraint
    // string is `outputs : inputs [: clobbers]` in GCC operand order. Each
    // output binding carries a result; a `+` (read-write) output also takes
    // its incoming value as an operand, so the operand list is the `+`
    // values in output order followed by the input values.
    void asm_check(const Binding& inst) const {
        auto quoted = [](const Value& v) {
            return v.text.size() >= 2 && v.text.front() == '"' && v.text.back() == '"';
        };
        if (inst.args.size() < 2) inst.at.fail("asm needs a template and a constraint string");
        if (!quoted(inst.args[0])) inst.at.fail("asm template must be a string");
        if (!quoted(inst.args[1])) inst.at.fail("asm constraints must be a string");
        if (!inst.width) inst.at.fail("asm needs a result type");
        string spec = inst.args[1].text.substr(1, inst.args[1].text.size() - 2);
        auto trim = [](std::string_view t) {
            size_t b = t.find_first_not_of(" \t");
            if (b == std::string_view::npos) return string();
            return string(t.substr(b, t.find_last_not_of(" \t") - b + 1));
        };
        vector<string> fields;
        size_t colon = 0;
        for (;;) {
            size_t next = spec.find(':', colon);
            fields.push_back(trim(std::string_view(spec).substr(colon, next - colon)));
            if (next == std::string_view::npos) break;
            colon = next + 1;
        }
        if (fields.empty() || fields.size() > 3)
            inst.at.fail("asm constraints are 'outputs : inputs [: clobbers]'");
        auto split = [&](const string& field) {
            vector<string> items;
            size_t start = 0;
            for (;;) {
                size_t comma = field.find(',', start);
                auto item = trim(std::string_view(field).substr(start, comma - start));
                if (!item.empty()) items.push_back(std::move(item));
                if (comma == string::npos) break;
                start = comma + 1;
            }
            return items;
        };
        auto outputs = split(fields[0]);
        auto inputs = fields.size() >= 2 ? split(fields[1]) : vector<string>{};
        size_t read_write = 0;
        for (const auto& c : outputs) {
            if (c.starts_with('+'))
                ++read_write;
            else if (!c.starts_with('='))
                inst.at.fail("unsupported asm output constraint " + c);
        }
        if (inst.args.size() != 2 + inputs.size() + read_write)
            inst.at.fail("asm operand count does not match its constraints");
        size_t index = 2;
        for (size_t i = 0; i < read_write; ++i)
            value(inst.args[index++], inst.width);
        for (size_t i = 0; i < inputs.size(); ++i)
            value(inst.args[index++]);
    }
    const Params& target(Location at, const string& label) const {
        auto it = targets.find(label);
        if (it == targets.end()) at.fail("unknown or out-of-scope destination " + label);
        return *it->second;
    }
    void transfers(const End& e) const {
        for (const auto& edge : e.edges) arguments(e.at, edge.args, target(e.at, edge.label));
    }
    void air(size_t i, const Params& params) {
        auto& b = f.blocks[i];
        bind(b.at, params);
        bindings(b);
        const auto& e = b.end;
        switch (e.kind) {
        case Kind::Cut:
            if (e.dest == f.exit) value(e.value, f.result);
            else {
                const auto& p = target(e.at, e.dest);
                if (p.size() != 1) e.at.fail("cut needs a unary destination");
                value(e.value, p[0].width);
            }
            break;
        case Kind::Join:
            if (e.dest == f.exit || !labels.insert(e.dest).second) e.at.fail("duplicate join " + e.dest);
            targets.emplace(e.dest, &e.params);
            air(e.first, e.params);
            air(e.second, {});
            targets.erase(e.dest);
            break;
        case Kind::If:
            value(e.value, 1);
            air(e.first, {});
            air(e.second, {});
            break;
        case Kind::Jump: transfers(e); break;
        case Kind::Trap: break;
        default: throw std::logic_error("LAIR transfer in AIR");
        }
        leave(params, b);
    }
    void lair() {
        low = true;
        Flow flow(f);
        auto children = flow.dominator_tree();
        for (const auto& b : f.blocks) targets.emplace(b.label, &b.params);
        bind(f.at, f.params);
        // Entering a dominator exposes its definitions. Leaving hides them
        // before visiting siblings. Treat each unreachable block as a root.
        vector<bool> reached(f.blocks.size());
        for (size_t i : flow.order) reached[i] = true;
        vector<std::pair<size_t, bool>> stack;
        for (size_t i = 1; i < reached.size(); ++i) if (!reached[i]) stack.emplace_back(i, false);
        stack.emplace_back(0, false);
        while (!stack.empty()) {
            auto [i, leaving] = stack.back();
            stack.pop_back();
            auto& b = f.blocks[i];
            if (leaving) { leave(b.params, b); continue; }
            bind(b.at, b.params);
            bindings(b);
            const auto& e = b.end;
            if (e.kind == Kind::Branch) value(e.value, 1);
            if (e.kind == Kind::Return) value(e.value, f.result);
            transfers(e);
            stack.emplace_back(i, true);
            for (size_t child : children[i]) stack.emplace_back(child, false);
        }
    }
};
} // namespace
void verify(Module& m) {
    Signatures signatures;
    for (const auto& f : m.functions)
        if (!signatures.emplace(f.name, &f).second) f.at.fail("duplicate function " + f.name);
    Globals globals;
    for (const auto& g : m.globals) {
        if (!globals.emplace(g.name, &g).second) g.at.fail("duplicate global " + g.name);
        if (signatures.contains(g.name))
            g.at.fail("global name shadows function " + g.name);
        if (g.is_extern)
            continue; // storage lives elsewhere; no initializer to check
        if (g.blob) {
            // A byte blob fills its storage with the string's bytes: the
            // element type is u8, and an empty string cannot carry the NUL
            // terminator that every blob is written with.
            if (g.width != 8) g.at.fail("byte blob needs a u8 element type");
            if (g.init.width != g.width)
                g.at.fail("initializer type does not match global type " + width_name(g.width));
            if (g.bytes.empty()) g.at.fail("byte blob without bytes");
            continue;
        }
        if (g.init.text.empty()) g.at.fail("global without an initializer");
        if (g.init.width != g.width)
            g.at.fail("initializer type does not match global type " + width_name(g.width));
        // Range-check the literal against the declared width.
        if (g.init.text.find('.') != std::string_view::npos) {
            if (!is_float_width(g.width)) g.at.fail("decimal initializer needs a float width");
        } else {
            uint64_t bits = 0;
            auto r = std::from_chars(g.init.text.data(), g.init.text.data() + g.init.text.size(),
                                     bits);
            if (r.ec != std::errc{} || r.ptr != g.init.text.data() + g.init.text.size())
                g.at.fail("initializer is not a decimal");
            if (is_int_width(g.width) && g.width < 64 && bits >= (uint64_t{1} << g.width))
                g.at.fail("initializer out of range for " + width_name(g.width));
        }
    }
    for (auto& f : m.functions) {
        if (f.is_extern) continue; // signature only — nothing to check
        Checker checker(signatures, globals, f);
        if (m.low) checker.lair();
        else checker.air(0, f.params);
    }
}
} // namespace air4
