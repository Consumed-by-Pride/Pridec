#include "parser.hpp"

namespace air4::syntax {
void Parser::header() {
    Rule scope(*this, "header");
    language = here().span;
    if (eat(Tag::Lair))
        low = true;
    else if (!eat(Tag::Air))
        suggest("P010", "expected header 'air 4.0;' or 'lair 4.0;'", {Tag::Air, Tag::Lair});
    if (!at(Tag::Version) || word() != "4.0") {
        error("P011", "expected exact version 4.0; other versions require their own reader");
    }
    take();
    semicolon();
}

Module Parser::module() {
    Module m;
    if (trace)
        trace->open("file", 0);
    try {
        header();
        m.low = low;
        if (at(Tag::Air) || at(Tag::Lair))
            error("P012", "second language header", Related{language, "first header here"});
        Rule scope(*this, "module");
        need(Tag::Module);
        m.name = name(Tag::Global, "module name");
        auto brace = need(Tag::LeftBrace);
        declarations(m);
        expect_close(Tag::RightBrace, brace);
        if (!at(Tag::Eof))
            error("P013", "unexpected trailing input after module");
    } catch (Recover&) {
        // There is only one module per file. Do not guess another grammar
        // when the header or module envelope is damaged.
    }
    finish_trace();
    if (source.failed() || !build_ir)
        return {};
    return m;
}
void Parser::finish_trace() {
    size_t remaining = input.index();
    size_t count = input.finish();
    if (trace) {
        if (remaining < count - 1) {
            auto tail = trace->open("unparsed", remaining);
            trace->close(tail, count - 1);
        }
        trace->close(0, count);
    }
}
void Parser::declarations(Module& m) {
    while (!done() && !at(Tag::RightBrace)) {
        size_t start = input.index();
        braces = 0; // relative to this declaration, excluding the module
        try {
            if (at_global_declaration()) {
                auto g = global_declaration();
                if (build_ir)
                    m.globals.push_back(std::move(g));
            } else {
                auto f = function();
                if (build_ir)
                    m.functions.push_back(std::move(f));
            }
        } catch (Recover&) {
            skip_function(start);
        }
    }
}
Function Parser::function() {
    Rule declaration(*this, low ? "lair.function" : "air.function");
    Function f;
    f.at = position();
    {
        Rule signature(*this, "signature");
        f.exported = eat(Tag::Public);
        // `extern def @name(params) -> type;` — an import: the signature
        // joins the module's call table, there is no consumer and no body.
        bool ext = false;
        if (at(Tag::Word) && word() == "extern") {
            ext = true;
            take();
        }
        if (low && at(Tag::Def))
            wrong_language("def", "fn");
        if (!low && at(Tag::Fn))
            wrong_language("fn", "def");
        need(low ? Tag::Fn : Tag::Def);
        f.name = name(Tag::Global, "function name");
        f.params = parameters();
        f.variadic = last_variadic;
        arrow();
        f.result = type();
        if (ext) {
            f.is_extern = true;
            semicolon();
            return f;
        }
        if (!low) {
            Rule consumer(*this, "return-consumer");
            if (!at(Tag::As))
                error("P014", "AIR requires an explicit 'as ^destination' return consumer");
            take();
            f.exit = name(Tag::Destination, "return consumer");
        } else if (at(Tag::As))
            wrong_language("as ^destination", "ret inside the block");
    }
    if (low)
        blocks(f);
    else
        body(f);
    return f;
}
bool Parser::at_global_declaration() {
    if (at(Tag::GlobalDecl))
        return true;
    if (at(Tag::Public) && lookahead() == Tag::GlobalDecl)
        return true;
    // `extern global @g : T;` — the extern word selects the shape, the
    // next token decides between `def` and `global`.
    return at(Tag::Word) && word() == "extern" && lookahead() == Tag::GlobalDecl;
}

// `global @g : T = init;` / `extern global @g : T;` — module storage.
// `pub` names an exported definition; extern storage is never published
// from this module.
Global Parser::global_declaration() {
    Rule declaration(*this, low ? "lair.global" : "air.global");
    Global g;
    g.at = position();
    bool ext = false;
    if (at(Tag::Word) && word() == "extern") {
        ext = true;
        take();
    } else
        g.exported = eat(Tag::Public);
    need(Tag::GlobalDecl);
    g.name = name(Tag::Global, "global name");
    separator(Tag::Colon, "before global type");
    g.width = type();
    if (ext) {
        g.is_extern = true;
        semicolon();
        return g;
    }
    separator(Tag::Equal, "before global initializer");
    // The initializer is a literal: AIR annotates it, LAIR takes the
    // width from the declaration (text.md's value model).
    if (!at(Tag::Integer) && !at(Tag::Version) && !at(Tag::String))
        error("P036", "global initializer must be a literal or a byte string");
    Rule literal(*this, "literal");
    Value init{position(), {}};
    const bool blob = at(Tag::String);
    init.text = take_text();
    if (blob && build_ir) {
        // Decode the string: the lexer has already checked every escape.
        const std::string& raw = init.text;
        for (size_t k = 1; k + 1 < raw.size(); ++k) {
            char c = raw[k];
            if (c == '\\' && k + 2 < raw.size()) {
                char e = raw[++k];
                c = e == 'n' ? '\n' : e == 't' ? '\t' : e == 'r' ? '\r' : e == '0' ? '\0' : e;
            }
            g.bytes.push_back(c);
        }
        g.blob = true;
    }
    if (!low) {
        separator(Tag::Colon, "before initializer type");
        init.width = type();
    } else
        init.width = g.width;
    if (build_ir)
        g.init = std::move(init);
    semicolon();
    return g;
}

unsigned Parser::type() {
    Rule scope(*this, "integer-type");
    if (!at(Tag::Type))
        error("P015", "expected integer type: " + describe(Tag::Type));
    unsigned width = width_of(word());
    take();
    return width;
}
} // namespace air4::syntax
