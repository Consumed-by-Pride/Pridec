#include "parser.hpp"

namespace air4::syntax {
namespace {
bool closing(Tag tag) {
    return tag == Tag::RightBrace || tag == Tag::RightParen || tag == Tag::CutClose;
}
string_view closer(Tag t, string_view opening) {
    // Prefer the author's spelling for a missing cut bracket.
    if (t == Tag::CutClose && opening == "<")
        return ">";
    return spelling(t);
}
} // namespace

bool Parser::list_follower(bool params) const {
    if (at(Tag::RightBrace) || function_start(tag()))
        return true;
    if (params) {
        // End of function signature, AIR join or LAIR block label.
        return at(Tag::Arrow) || at(Tag::LeftBrace) || (low && at(Tag::Colon));
    }
    return at(Tag::Semicolon) || (low && at(Tag::Colon));
}

bool Parser::recover_item() {
    Rule skipped(*this, "error");
    // A nested expression is illegal but may contain commas. Do not treat
    // those as separators of the outer call or swallow a following binding.
    size_t depth = 0;
    while (!done()) {
        if (at_boundary() || at(Tag::Semicolon) || at(Tag::LeftBrace) || at(Tag::Arrow))
            return false;
        switch (tag()) {
        case Tag::RightParen:
            if (depth == 0)
                return true;
            --depth;
            break;
        case Tag::LeftParen:
            ++depth;
            break;
        case Tag::Comma:
            if (depth == 0)
                return true;
            break;
        case Tag::CutClose:
        case Tag::Bar:
            return false;
        default:
            break;
        }
        take();
    }
    return true;
}

bool Parser::can_insert_close(Tag t) {
    // Insert only on a plausible transition to the enclosing production.
    // Unlike throwing to the statement boundary, this preserves the next
    // production, notably the body of a malformed function signature.
    switch (t) {
    case Tag::RightParen:
        if (list_follower(true) || list_follower(false))
            return true;
        if (low && at(Tag::Comma) && lookahead() == Tag::Destination)
            return true;
        return at(Tag::Eof);
    case Tag::RightBrace:
        return at(Tag::Eof) || function_start(tag()) || at(Tag::Else) || at(Tag::In);
    case Tag::CutClose:
        return at(Tag::RightBrace) || at(Tag::Else) || at(Tag::In) || at(Tag::Eof);
    default:
        throw std::logic_error("not a closing delimiter");
    }
}

void Parser::expect_close(Tag t, const Token& opener) {
    if (eat(t))
        return;
    string expected_text(closer(t, source.text(opener.span)));
    string message = "expected '" + expected_text + "'";
    Related related{opener.span, "opening delimiter here"};
    if (can_insert_close(t)) {
        size_t offset = input.previous_end();
        Span insertion{offset, offset};
        source.report("P004", insertion, message, related, Fix{insertion, expected_text});
        return;
    }
    if (closing(tag())) {
        auto unexpected = take();
        if (at(t)) {
            source.report("P060", unexpected.span,
                          "extra closing delimiter before '" + expected_text + "'", related,
                          Fix{unexpected.span, ""});
            take();
        } else {
            source.report("P061", unexpected.span, "mismatched delimiter; " + message, related,
                          Fix{unexpected.span, expected_text});
        }
        return;
    }
    // A stray comma may occur after a cut consumer or final command.
    if (lookahead() == t && at(Tag::Comma)) {
        auto extra = take();
        source.report("P062", extra.span, "unexpected comma before '" + expected_text + "'",
                      related, Fix{extra.span, ""});
        take();
        return;
    }
    error("P004", message, related);
}
} // namespace air4::syntax
