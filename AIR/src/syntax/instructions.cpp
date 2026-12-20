#include "parser.hpp"

namespace air4::syntax {
void Parser::bindings(Block& block) {
    while (!done()) {
        size_t start = input.index();
        try {
            if (low) {
                if (at(Tag::Let))
                    wrong_language("let", "%result = instruction");
                if (!at(Tag::Local))
                    break;
            } else if (!at(Tag::Let)) {
                if (at(Tag::Local) && lookahead() == Tag::Equal) {
                    auto offset = here().span.begin;
                    source.report("P030", here().span, "expected 'let' before AIR binding", {},
                                  Fix{{offset, offset}, "let "});
                } else
                    break;
            }
            auto inst = binding();
            if (build_ir)
                block.bindings.push_back(std::move(inst));
        } catch (Recover&) {
            skip_binding(start);
        }
    }
}
Binding Parser::binding() {
    Rule scope(*this, low ? "lair.binding" : "air.binding");
    if (!low)
        eat(Tag::Let);
    Binding b;
    b.at = position();
    b.name = name(Tag::Local, "operation result");
    separator(Tag::Equal, "before operation");
    operation(b);
    if (low) {
        separator(Tag::Colon, "before LAIR instruction type");
        b.width = type();
    } else if (at(Tag::Colon)) {
        wrong_language("instruction-level annotation", "types on literal operands");
    }
    semicolon();
    return b;
}
void Parser::operation(Binding& inst) {
    if (at(Tag::Call)) {
        Rule call(*this, "call");
        take();
        inst.op = name(Tag::Global, "direct callee");
        inst.args = arguments();
        return;
    }
    if (at(Tag::Global)) {
        auto start = here().span.begin;
        error("P031", "direct invocation requires 'call'", {}, Fix{{start, start}, "call "});
    }
    if (conversion(tag()) || at(Tag::Load) || at(Tag::Stack) || at(Tag::VLoad)) {
        // A conversion, `load`, `stack` and `vload` are the annotated unary
        // bindings: the annotation is the result type, the operand carries
        // its own width.
        Rule convert(*this, at(Tag::Load) ? "load" : at(Tag::Stack) ? "stack"
                                : at(Tag::VLoad) ? "vload" : "conversion");
        inst.op = take_text();
        if (build_ir)
            inst.args.reserve(1);
        auto operand = [&] {
            auto arg = value();
            if (build_ir)
                inst.args.push_back(std::move(arg));
        };
        if (low) {
            if (at(Tag::LeftParen))
                wrong_language("parenthesized operand", "cvt operand : type");
            operand();
            return;
        }
        auto left = need(Tag::LeftParen);
        operand();
        expect_close(Tag::RightParen, left);
        separator(Tag::Colon, inst.op == "conversion" || inst.op == "trunc" ||
                                      inst.op == "zext" || inst.op == "sext" ||
                                      inst.op == "fpext" || inst.op == "fptrunc" ||
                                      inst.op == "sitofp" || inst.op == "uitofp" ||
                                      inst.op == "fptosi" || inst.op == "fptoui" ||
                                      inst.op == "bitcast"
                                  ? "before conversion result type"
                                  : "before " + inst.op + " result type");
        inst.width = type();
        return;
    }
    if (at(Tag::Fnptr)) {
        // `fnptr(@f) : ptr` names a module function's code address; the
        // global rides the operand slot so the index can resolve it. LAIR
        // spells it without the operand parentheses — `fnptr @f : ptr` —
        // and takes the result type from the binding, like every LAIR op.
        Rule fnptr(*this, "fnptr");
        take();
        inst.op = "fnptr";
        if (low) {
            // LAIR: `fnptr @f : ptr` — bare global, binding supplies the type.
            Value g{position(), {}};
            g.text = name(Tag::Global, "function operand");
            if (build_ir) inst.args.push_back(std::move(g));
            return;
        }
        // AIR: `fnptr(@f) : ptr` carries its own annotation.
        auto left = need(Tag::LeftParen);
        Value g{position(), {}};
        g.text = name(Tag::Global, "function operand");
        if (build_ir) inst.args.push_back(std::move(g));
        expect_close(Tag::RightParen, left);
        separator(Tag::Colon, "before fnptr result type");
        inst.width = type();
        return;
    }
    if (at(Tag::Calli)) {
        // `calli(%fp, args...) : T` calls through a code pointer; the
        // annotation names the result because no signature carries it.
        // LAIR keeps the parentheses, matching its direct `call`, and the
        // binding supplies the type.
        Rule calli(*this, "calli");
        take();
        inst.op = "calli";
        if (build_ir) inst.args = arguments();
        else arguments();
        if (low)
            return;
        separator(Tag::Colon, "before calli result type");
        inst.width = type();
        return;
    }
    // `store` and `addr` are operations too: binary operands, comma-separated
    // in both surfaces.
    if (!primitive(tag()) && !memory(tag()))
        unknown_operation();
    Rule binary(*this, "binary");
    inst.op = take_text();
    if (build_ir)
        inst.args.reserve(2);
    auto operand = [&] {
        auto arg = value();
        if (build_ir)
            inst.args.push_back(std::move(arg));
    };
    if (low) {
        if (at(Tag::LeftParen))
            wrong_language("parenthesized binary operands", "op lhs, rhs : type");
        operand();
        if (at(Tag::Colon))
            error("P034", "expected ',' before second operand; annotate the instruction once");
        separator(Tag::Comma, "between binary operands");
        operand();
        if (at(Tag::Comma))
            error("P035", "binary instruction takes exactly two operands");
        return;
    }
    auto left = need(Tag::LeftParen);
    operand();
    separator(Tag::Comma, "between binary operands");
    operand();
    if (at(Tag::Comma))
        error("P035", "binary operation takes exactly two operands");
    expect_close(Tag::RightParen, left);
}
void Parser::transfer(End& e) {
    if (at(Tag::Jump)) {
        Rule jump(*this, "jump");
        take();
        e.kind = Kind::Jump;
        e.edges.push_back(edge());
        semicolon();
    } else {
        Rule trap(*this, "trap");
        need(Tag::Trap);
        e.kind = Kind::Trap;
        semicolon();
    }
}
} // namespace air4::syntax
