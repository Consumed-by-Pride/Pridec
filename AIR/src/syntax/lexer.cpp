#include "lexer.hpp"

namespace air4::syntax {
namespace {
// Avoid locale-dependent ctype classifications of raw UTF-8 bytes.
bool letter(char c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_'; }
bool digit(char c) { return c >= '0' && c <= '9'; }
bool name_part(char c) { return letter(c) || digit(c) || c == '.'; }
bool line_end(char c) { return c == '\r' || c == '\n'; }
bool space(char c) { return c == ' ' || c == '\t'; }
} // namespace

void Lexer::emit(Tag tag, size_t begin) { result = {tag, {begin, offset}}; }

void Lexer::bad(size_t begin, string_view code, string message, std::optional<Fix> fix) {
    source.report(code, {begin, offset}, std::move(message), {}, std::move(fix));
    emit(Tag::Bad, begin);
}

void Lexer::newline() {
    const size_t begin = offset;
    offset += remaining().starts_with("\r\n") ? 2 : 1;
    source.newline(offset);
    emit(Tag::Newline, begin);
}

void Lexer::comment() {
    size_t begin = offset;
    offset += 2;
    while (offset < input.size() && !line_end(peek())) {
        if (!peek()) {
            source.report("L001", {offset, offset + 1}, "embedded NUL in comment");
            ++offset;
        } else if (static_cast<unsigned char>(peek()) < 128) {
            ++offset;
        } else {
            size_t n = scalar_size(remaining());
            if (n == 0) {
                source.report("L002", {offset, offset + 1},
                              utf8_error(remaining()) + " in comment");
                ++offset;
            } else {
                offset += n;
            }
        }
    }
    emit(Tag::Comment, begin);
}

void Lexer::identifier(Tag tag) {
    size_t begin = offset++;
    if (letter(peek())) {
        while (name_part(peek()))
            ++offset;
        emit(tag, begin);
        return;
    }
    if (space(peek())) {
        size_t gap = offset;
        while (space(peek()))
            ++offset;
        if (letter(peek())) {
            bad(begin, "L004", "a sigil and its name must be adjacent", Fix{{gap, offset}, ""});
            return;
        }
    }
    while (name_part(peek()))
        ++offset;
    bad(begin, "L003", "expected name after sigil; start with an ASCII letter or '_'");
}

void Lexer::keyword() {
    size_t begin = offset++;
    while (letter(peek()) || digit(peek()))
        ++offset;
    emit(classify(input.substr(begin, offset - begin)), begin);
}

void Lexer::number() {
    size_t begin = offset;
    while (digit(peek()))
        ++offset;
    if (peek() == '.') {
        ++offset;
        size_t fraction = offset;
        while (digit(peek()))
            ++offset;
        if (offset == fraction || peek() == '.' || letter(peek())) {
            while (name_part(peek()))
                ++offset;
            bad(begin, "L005", "expected a version such as 4.0, without a suffix");
        } else {
            // Retain the exact bytes: a version is never a floating point value.
            emit(Tag::Version, begin);
        }
        return;
    }
    if (letter(peek())) {
        while (name_part(peek()))
            ++offset;
        bad(begin, "L006", "unsigned decimal literal cannot have a suffix");
        return;
    }
    if (offset - begin > 1 && input[begin] == '0') {
        size_t zeros = begin;
        while (zeros + 1 < offset && input[zeros] == '0')
            ++zeros;
        bad(begin, "L007", "leading zero in unsigned decimal literal", Fix{{begin, zeros}, ""});
        return;
    }
    // Width is context-dependent in LAIR. Do not narrow to a host integer here.
    emit(Tag::Integer, begin);
}

void Lexer::non_ascii() {
    size_t begin = offset;
    size_t n = scalar_size(remaining());
    if (!n) {
        ++offset;
        bad(begin, "L002", utf8_error(input.substr(begin)));
        return;
    }
    auto scalar = input.substr(begin, n);
    offset += n;
    if (scalar == "⟨" || scalar == "⟩") {
        emit(scalar == "⟨" ? Tag::CutOpen : Tag::CutClose, begin);
        return;
    }
    if (scalar == "\xef\xbb\xbf" && begin == 0) {
        bad(begin, "L008", "unexpected UTF-8 BOM before header", Fix{{begin, offset}, ""});
        return;
    }
    // Do not normalize potentially different operators without user consent.
    constexpr std::pair<string_view, string_view> substitutions[] = {
        {"→", "->"}, {"⇒", "->"}, {"〈", "⟨"}, {"〉", "⟩"},     {"∣", "|"},    {"｜", "|"},
        {"：", ":"}, {"；", ";"}, {"，", ","}, {"\u00a0", " "}, {"\u200b", ""}};
    for (auto [wrong, right] : substitutions) {
        if (wrong == scalar) {
            bad(begin, "L009", "unexpected " + unicode_description(scalar),
                Fix{{begin, offset}, string(right)});
            return;
        }
    }
    bad(begin, "L010",
        "unexpected " + unicode_description(scalar) +
            "; only AIR cut brackets may be non-ASCII outside comments");
}

// A string is a run of bytes between double quotes. The escapes are a backslash
// before a quote, a backslash, n, t, r or 0; 0 is the NUL byte a byte-blob global
// needs for its terminator. Asm templates and constraint lists use the first five.
// Strings never span lines; the writer re-escapes on output so read∘write
// round-trips byte for byte.
void Lexer::string_literal() {
    const size_t begin = offset++;
    for (;;) {
        if (offset >= input.size()) {
            bad(begin, "L016", "unterminated string");
            return;
        }
        char c = peek();
        if (c == '"') {
            ++offset;
            emit(Tag::String, begin);
            return;
        }
        if (line_end(c)) {
            bad(begin, "L016", "a string does not span lines");
            return;
        }
        if (c == '\0') {
            bad(begin, "L001", "embedded NUL is not end of input");
            return;
        }
        if (c == '\\') {
            ++offset;
            char escape = peek();
            if (escape == '"' || escape == '\\' || escape == 'n' || escape == 't' ||
                escape == 'r' || escape == '0') {
                ++offset;
                continue;
            }
            bad(begin, "L017",
                escape == '\0' ? "unterminated string escape"
                               : "unknown string escape; expected \\\" \\\\ \\n \\t or \\r");
            return;
        }
        if (static_cast<unsigned char>(c) >= 128) {
            size_t n = scalar_size(remaining());
            if (!n) {
                auto message = utf8_error(remaining()) + " in string";
                ++offset;
                bad(begin, "L002", std::move(message));
                return;
            }
            offset += n;
            continue;
        }
        ++offset;
    }
}

void Lexer::punctuation_or_error() {
    size_t begin = offset;
    for (auto [word, tag] : punctuation) {
        if (remaining().starts_with(word)) {
            offset += word.size();
            emit(tag, begin);
            return;
        }
    }
    char c = input[offset++];
    switch (c) {
    case '\0':
        bad(begin, "L001", "embedded NUL is not end of input");
        break;
    case '/':
        bad(begin, "L011", "expected '//' for a line comment");
        break;
    case '-':
        if (digit(peek())) {
            while (digit(peek()))
                ++offset;
            bad(begin, "L012", "expected unsigned decimal literal; write the unsigned bit pattern");
        } else {
            bad(begin, "L013", "expected '->' with no intervening space");
        }
        break;
    case '`':
        bad(begin, "L014", "the core grammar has no quoted identifiers");
        break;
    default:
        bad(begin, "L015", "unrecognized byte " + escape_byte(c));
        break;
    }
}

void Lexer::scan() {
    char c = peek();
    if (letter(c))
        return keyword();
    if (digit(c))
        return number();
    if (line_end(c))
        return newline();
    if (space(c)) {
        size_t begin = offset;
        do {
            ++offset;
        } while (space(peek()));
        emit(Tag::Space, begin);
        return;
    }
    if (c == '%')
        return identifier(Tag::Local);
    if (c == '@')
        return identifier(Tag::Global);
    if (c == '^')
        return identifier(Tag::Destination);
    if (c == '"')
        return string_literal();
    if (remaining().starts_with("//"))
        return comment();
    if (static_cast<unsigned char>(c) >= 128)
        return non_ascii();
    punctuation_or_error();
}

Token Lexer::next() {
    if (offset == input.size())
        return {Tag::Eof, {offset, offset}};
    auto before = offset;
    scan();
    if (offset <= before || result.span.begin != before || result.span.end != offset)
        throw std::logic_error("lexer failed to partition input");
    return result;
}

vector<Token> Lexer::collect() {
    vector<Token> tokens;
    do {
        tokens.push_back(next());
    } while (tokens.back().tag != Tag::Eof);
    return tokens;
}
} // namespace air4::syntax
