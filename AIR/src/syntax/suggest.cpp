#include "parser.hpp"

namespace air4::syntax {
namespace {
// Only suggest unambiguous, single-edit repairs among terminals legal at
// the failure site. Never guess user-defined names, widths or versions.
bool deletion(string_view longer, string_view shorter) {
    size_t pos = 0;
    while (pos < shorter.size() && longer[pos] == shorter[pos])
        ++pos;
    return longer.substr(pos + 1) == shorter.substr(pos);
}

bool one_edit(string_view a, string_view b) {
    if (a.size() > b.size())
        return a.size() - b.size() == 1 && deletion(a, b);
    if (a.size() < b.size())
        return b.size() - a.size() == 1 && deletion(b, a);
    size_t i = 0;
    while (i < a.size() && a[i] == b[i])
        ++i;
    if (i == a.size())
        return false;
    if (a.substr(i + 1) == b.substr(i + 1))
        return true;
    return i + 1 < a.size() && a[i] == b[i + 1] && a[i + 1] == b[i] &&
           a.substr(i + 2) == b.substr(i + 2);
}

bool case_only(string_view word, string_view keyword) {
    if (word.size() != keyword.size())
        return false;
    for (size_t i = 0; i < word.size(); ++i) {
        char c = word[i];
        if (c >= 'A' && c <= 'Z')
            c += 'a' - 'A';
        if (c != keyword[i])
            return false;
    }
    return true;
}

string_view candidate(string_view input, std::initializer_list<Tag> choices) {
    if (input.empty() || input.size() > 16)
        return {};
    string_view match;
    bool ambiguous = false;
    for (auto tag : choices) {
        auto keyword = spelling(tag);
        if (keyword.empty() || keyword.front() < 'a' || keyword.front() > 'z')
            continue;
        if (case_only(input, keyword))
            return keyword;
        if (!one_edit(input, keyword))
            continue;
        if (!match.empty())
            ambiguous = true;
        match = keyword;
    }
    return ambiguous ? string_view{} : match;
}
} // namespace

void Parser::suggest(string_view code, string message, std::initializer_list<Tag> choices) {
    if (at(Tag::Word)) {
        auto guess = candidate(word(), choices);
        if (!guess.empty()) {
            message += "; did you mean '" + string(guess) + "'?";
            error(code, std::move(message), {}, Fix{here().span, string(guess)});
        }
    }
    error(code, std::move(message));
}

void Parser::expected(Tag t) {
    string message = "expected " + describe(t);
    if (at(Tag::Word))
        suggest("P001", std::move(message), {t});
    if (at(Tag::Semicolon) && lookahead() == t) {
        error("P008", "unexpected semicolon; " + message, {}, Fix{here().span, ""});
    }
    if (at(Tag::LeftBrace) && t == Tag::LeftParen) {
        error("P009", "expected a parenthesized list before the body");
    }
    error("P001", std::move(message));
}

void Parser::unknown_operation() {
    if (at(Tag::Integer) || at(Tag::Local))
        error("P032", "operation required; a value alone is not an instruction");
    suggest("P033", "unknown operation; expected an arithmetic, comparison, conversion, "
                    "memory or call instruction",
            {Tag::Add, Tag::Sub, Tag::Mul, Tag::Eq, Tag::Ult, Tag::Slt, Tag::And, Tag::Or, Tag::Xor, Tag::Shl, Tag::Sar, Tag::Shr, Tag::Trunc, Tag::Zext, Tag::Sext,
             Tag::Fdiv, Tag::Feq, Tag::Flt, Tag::Fle, Tag::Fpext, Tag::Fptrunc, Tag::Sitofp,
             Tag::Uitofp, Tag::Fptosi, Tag::Fptoui, Tag::Bitcast,
             Tag::Load, Tag::Store, Tag::Addr, Tag::Stack, Tag::VLoad, Tag::VStore,
             Tag::Fnptr, Tag::Calli, Tag::Call});
}

void Parser::unknown_end() {
    if (low) {
        suggest("P045", "expected LAIR terminator: ret, jump, br or trap",
                {Tag::Return, Tag::Jump, Tag::Branch, Tag::Trap});
    }
    suggest("P052", "expected AIR final command: cut, if, join, jump or trap",
            {Tag::If, Tag::Join, Tag::Jump, Tag::Trap, Tag::Let});
}
} // namespace air4::syntax
