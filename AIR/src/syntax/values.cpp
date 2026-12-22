#include "parser.hpp"

namespace air4::syntax {
// Lists accept empty parentheses, but neither empty elements nor trailing
// commas. Recover inside the list only while its delimiter is unambiguous.
template <class Item> void Parser::list(bool params, Item parse_item) {
    if (!at(Tag::LeftParen) && list_follower(params)) {
        // The surrounding punctuation already starts the next production.
        // Diagnose omitted parentheses without guessing any list elements.
        auto offset = input.previous_end();
        Span gap{offset, offset};
        string what = params ? "parameter" : "argument";
        source.report("P026", gap, "expected " + what + " list, even when empty", {},
                      Fix{gap, "()"});
        return;
    }
    auto left = need(Tag::LeftParen);
    if (eat(Tag::RightParen))
        return;
    while (!done()) {
        if (list_follower(params))
            break;
        if (at(Tag::Comma)) {
            auto extra = take();
            source.report("P027", extra.span, params ? "missing parameter" : "missing argument",
                          Related{left.span, "list begins here"}, Fix{extra.span, ""});
            if (eat(Tag::RightParen))
                return;
            continue;
        }
        try {
            parse_item();
        } catch (Recover&) {
            if (!recover_item())
                throw;
        }
        if (eat(Tag::RightParen))
            return;
        if (low && !params && at(Tag::Comma) && lookahead() == Tag::Destination) {
            // The next branch slot must not be swallowed as another operand.
            break;
        }
        if (at(Tag::Semicolon) &&
            (lookahead() == Tag::Local || (!params && lookahead() == Tag::Integer))) {
            auto extra = take();
            source.report("P028", extra.span, "list elements are separated by commas",
                          Related{left.span, "list begins here"}, Fix{extra.span, ","});
            continue;
        }
        if (at(Tag::Comma)) {
            auto comma = take();
            if (at(Tag::RightParen)) {
                source.report("P020", comma.span, "trailing comma is not permitted",
                              Related{left.span, "list begins here"}, Fix{comma.span, ""});
                take();
                return;
            }
            if (params && at(Tag::Ellipsis)) {
                // `(a, ...)` — the variadic marker closes the fixed prefix.
                take();
                last_variadic = true;
                expect_close(Tag::RightParen, left);
                return;
            }
        } else if (at(Tag::Local) || (!params && at(Tag::Integer))) {
            missing(Tag::Comma, params ? "between parameters" : "between arguments");
        } else
            break;
    }
    expect_close(Tag::RightParen, left);
}
Params Parser::parameters() {
    Rule scope(*this, "parameters");
    last_variadic = false;
    Params result;
    list(true, [&] {
        Rule item(*this, "parameter");
        auto local = name(Tag::Local, "parameter");
        separator(Tag::Colon, "before parameter type");
        auto width = type();
        if (build_ir)
            result.push_back({std::move(local), width});
    });
    return result;
}
Value Parser::value() {
    Value v{position(), {}};
    if (at(Tag::Local)) {
        Rule scope(*this, "reference");
        v.text = name(Tag::Local, "value");
        if (!low && at(Tag::Colon))
            error("P021", "AIR local references carry no type annotation");
        return v;
    }
    if (primitive(tag()) || at(Tag::Call))
        error("P022", "nested operation is not a value; bind its result first");
    // `1.5` is a decimal literal; its annotation decides the float width.
    if (!at(Tag::Integer) && !at(Tag::Version))
        error("P024", "expected local or numeric literal");
    Rule scope(*this, "literal");
    v.text = take_text();
    if (!low) {
        separator(Tag::Colon, "before AIR literal type");
        v.width = type();
    }
    return v;
}
vector<Value> Parser::arguments() {
    Rule scope(*this, "arguments");
    vector<Value> result;
    list(false, [&] {
        auto v = value();
        if (build_ir)
            result.push_back(std::move(v));
    });
    return result;
}
Edge Parser::edge() {
    Rule scope(*this, "edge");
    auto label = name(Tag::Destination, "edge target");
    if (!at(Tag::LeftParen)) {
        if (at(Tag::Semicolon) || at(Tag::Comma)) {
            auto end = input.previous_end();
            error("P025", "edge requires an argument list even when empty", {},
                  Fix{{end, end}, "()"});
        }
        expected(Tag::LeftParen);
    }
    return {std::move(label), arguments()};
}
} // namespace air4::syntax
