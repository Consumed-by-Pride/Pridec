#include "parser.hpp"

namespace air4::syntax {
Parser::Parser(Source& s, Product product, Trace* events, vector<Token>* archive, Relex* replay)
    : source(s), input(s, archive, replay), build_ir(product == Product::Module), trace(events) {
    if (trace && !archive)
        throw std::logic_error("trace requires token archive");
}

size_t Parser::open(string_view kind) { return trace ? trace->open(kind, input.index()) : 0; }
void Parser::close(size_t node) {
    if (trace)
        trace->close(node, input.consumed());
}
Token Parser::take() {
    auto token = input.advance();
    if (token.tag == Tag::LeftBrace)
        ++braces;
    if (token.tag == Tag::RightBrace && braces)
        --braces;
    return token;
}
// A syntax-only query never needs to copy a name or potentially huge
// decimal out of the caller's buffer. The tree already has its exact span.
string Parser::take_text() {
    auto t = take();
    return build_ir ? string(source.text(t.span)) : string{};
}
bool Parser::eat(Tag t) {
    if (!at(t))
        return false;
    take();
    return true;
}
Token Parser::need(Tag t) {
    if (!at(t))
        expected(t);
    return take();
}
void Parser::error(string_view code, string message, std::optional<Related> note,
                   std::optional<Fix> fix) {
    // A bad token already carries an exact lexical diagnosis.
    if (!at(Tag::Bad)) {
        if (!message.ends_with('?'))
            message += "; found " + source.excerpt(here().span);
        source.report(code, here().span, std::move(message), std::move(note), std::move(fix));
    }
    throw Recover{};
}
void Parser::wrong_language(string_view construct, string_view replacement) {
    error("P002",
          string(construct) + " belongs to " + (low ? "AIR" : "LAIR") + "; use " +
              string(replacement) + " here",
          Related{language, "language selected here"});
}
void Parser::missing(Tag t, string_view reason) {
    // Put inserted punctuation before any comment following the last token.
    size_t offset = input.consumed() ? input.previous_end() : here().span.begin;
    Span gap{offset, offset};
    source.report("P003", gap, "expected " + describe(t) + " " + string(reason), {},
                  Fix{gap, string(spelling(t))});
}
void Parser::semicolon() {
    if (eat(Tag::Semicolon))
        return;
    if (at_boundary() || at(Tag::Module)) {
        missing(Tag::Semicolon, "after statement");
        return;
    }
    expected(Tag::Semicolon);
}
void Parser::arrow() {
    if (eat(Tag::Arrow))
        return;
    if (at(Tag::Colon)) {
        error("P005", "expected '->' before function result", {}, Fix{here().span, "->"});
    }
    if (at(Tag::Type)) {
        missing(Tag::Arrow, "before function result");
        return;
    }
    expected(Tag::Arrow);
}
void Parser::separator(Tag t, string_view context) {
    if (eat(t))
        return;
    bool insert = false;
    switch (t) {
    case Tag::Comma:
        insert = at(Tag::Local) || at(Tag::Integer) || at(Tag::Destination);
        break;
    case Tag::Colon:
        insert = at(Tag::Type) || (low && (at(Tag::Local) || lair_end(tag())));
        break;
    case Tag::Equal:
        insert = primitive(tag()) || conversion(tag()) || memory(tag()) ||
                 at(Tag::Call);
        break;
    case Tag::Bar:
        insert = at(Tag::Destination);
        break;
    default:
        break;
    }
    if (insert)
        missing(t, context);
    else
        error("P006", "expected " + describe(t) + " " + string(context));
}
string Parser::name(Tag t, string_view role) {
    if (!at(t)) {
        std::optional<Fix> fix;
        char sigil = t == Tag::Global ? '@' : t == Tag::Local ? '%' : '^';
        size_t start = here().span.begin;
        if (at(Tag::Global) || at(Tag::Local) || at(Tag::Destination))
            fix = Fix{{start, start + 1}, string(1, sigil)};
        else if (at(Tag::Word))
            fix = Fix{{start, start}, string(1, sigil)};
        error("P007", "expected " + describe(t) + " for " + string(role), {}, fix);
    }
    return take_text();
}

bool Parser::at_boundary() {
    if (done() || function_start(tag()) || at(Tag::RightBrace))
        return true;
    if (low)
        return lair_end(tag()) || at(Tag::Destination) ||
               (at(Tag::Local) && lookahead() == Tag::Equal);
    return air_end(tag()) || at(Tag::Let) || at(Tag::Else) || at(Tag::In);
}
void Parser::skip_binding(size_t start) {
    Rule skipped(*this, "error");
    // Never confuse the RHS of a failed instruction with the next result.
    while (!done()) {
        if (input.index() > start && at_boundary())
            return;
        if (eat(Tag::Semicolon))
            return;
        take();
    }
}
void Parser::skip_block(size_t start) {
    Rule skipped(*this, "error");
    while (!done() && !at(Tag::RightBrace) && !function_start(tag())) {
        if (input.index() > start && at(Tag::Destination)) {
            // Edges take unannotated operands; a block has typed parameters
            // or an empty list followed by a colon. Never buffer an entire
            // argument list just to locate a synchronization point.
            if (lookahead() == Tag::Colon)
                return;
            if (lookahead() == Tag::LeftParen) {
                auto first = input.ahead(2);
                if ((first == Tag::RightParen || first == Tag::Local) &&
                    input.ahead(3) == Tag::Colon)
                    return;
            }
        }
        take();
    }
}
void Parser::skip_function(size_t start) {
    Rule skipped(*this, "error");
    while (!done()) {
        // Global declarations start with `global`, `pub global` or the
        // `extern` word — none of which function_start can see (any word
        // lexes as Tag::Word).
        if (input.index() > start &&
            (function_start(tag()) ||
             (at(Tag::Word) && word() == "extern") ||
             (at(Tag::Public) && lookahead() == Tag::GlobalDecl)))
            return;
        if (at(Tag::RightBrace) && !braces)
            return;
        take();
    }
}
} // namespace air4::syntax
