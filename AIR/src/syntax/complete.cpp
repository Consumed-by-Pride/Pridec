#include "names.hpp"
#include <algorithm>

namespace air4::syntax {
namespace {
struct Site {
    size_t token;
    Span replace;
    string_view prefix;
    bool comment = false;
};

bool word_like(Tag tag) {
    switch (tag) {
    case Tag::Word:
    case Tag::Local:
    case Tag::Global:
    case Tag::Destination:
    case Tag::Type:
    case Tag::Integer:
    case Tag::Version:
    case Tag::Bad:
        return true;
    default:
        return category(tag) == "keyword" || primitive(tag) ||
               conversion(tag) || memory(tag);
    }
}

Site site(const Snapshot& doc, size_t byte) {
    auto i = doc.locate(byte);
    auto current = doc.tokens()[i];
    if (current.span.begin == byte && i) {
        const auto& prev = doc.tokens()[i - 1];
        if (prev.tag == Tag::Comment)
            return {i - 1, {byte, byte}, {}, true};
        if (prev.tag == Tag::Word || prev.tag == Tag::Bad) {
            --i;
            current = prev;
        }
    }
    if (current.tag == Tag::Comment && byte > current.span.begin)
        return {i, {byte, byte}, {}, true};
    if (word_like(current.tag) && byte > current.span.begin)
        return {i, current.span, doc.text().substr(current.span.begin, byte - current.span.begin)};
    return {i, {byte, byte}, {}};
}

// Completion edits need to preserve token boundaries. In particular the
// natural spelling of a version after "air" would otherwise become air4.0.
bool ascii_word(char c) {
    return c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

bool needs_gap(char left, char right) {
    if ((ascii_word(left) || left == '.') && ascii_word(right))
        return true;
    if ((left == '@' || left == '%' || left == '^') && ascii_word(right))
        return true;
    if (left == '-' && right == '>')
        return true;
    return left == '/' && right == '/';
}

string insertion(const Snapshot& doc, Span range, string_view text) {
    auto bytes = doc.text();
    string result;
    if (range.begin > 0 && needs_gap(bytes[range.begin - 1], text.front()))
        result += ' ';
    result += text;
    if (range.end < bytes.size() && needs_gap(text.back(), bytes[range.end]))
        result += ' ';
    return result;
}

enum class Fit { Conflict, Partial, Full };
struct Score {
    Fit fit;
    size_t shifted;
};

// Probe the suffix on a copy of the prefix continuation. Do not reject
// useful suggestions because of a second typo, just rank a better fit first.
class Suffix {
    const Snapshot& doc;
    const Prediction& prefix;
    vector<size_t> significant;
    static constexpr size_t window = 32;
    static constexpr size_t trivia_budget = 256;

  public:
    Suffix(const Snapshot& doc, const Prediction& state, const Site& site)
        : doc(doc), prefix(state) {
        auto i = site.token;
        if (!site.replace.empty())
            ++i;
        auto start = i;
        for (; i < doc.tokens().size(); ++i) {
            if (significant.size() == window || i - start >= window + trivia_budget)
                break;
            if (!trivia(doc.tokens()[i].tag))
                significant.push_back(i);
        }
    }
    Score probe(Expectation expected, string_view text) const {
        Prediction continuation = prefix;
        if (!continuation.accept(expected.tag, text))
            throw std::logic_error("proposal not allowed by prefix");
        size_t shifted = 0;
        for (auto i : significant) {
            auto tag = doc.tokens()[i].tag;
            if (tag == Tag::Eof) {
                return {continuation.complete() ? Fit::Full : Fit::Partial, shifted};
            }
            if (!continuation.accept(tag, doc.lexeme(i)))
                return {Fit::Conflict, shifted};
            ++shifted;
        }
        return {Fit::Partial, shifted};
    }
};

struct Candidate {
    string_view text;
    string_view kind;
    Score score;
    std::optional<size_t> definition;
};

string_view fit_name(Fit fit) {
    switch (fit) {
    case Fit::Full:
        return "complete";
    case Fit::Partial:
        return "prefix";
    case Fit::Conflict:
        return "conflict";
    }
    throw std::logic_error("unrecognized completion score");
}

bool rank(const Candidate& a, const Candidate& b) {
    if (a.score.fit != b.score.fit)
        return a.score.fit > b.score.fit;
    if (a.score.shifted != b.score.shifted)
        return a.score.shifted > b.score.shifted;
    // Keep source order among declarations and grammar order among literals.
    return a.definition.has_value() && !b.definition;
}

class Proposals {
    const Snapshot& doc;
    const Site& where;
    const Names& names;
    Suffix suffix;
    static constexpr size_t max_names = 64;
    vector<Candidate> items;
    bool limited = false;

    void append(Expectation option, string_view text, std::optional<size_t> declaration = {}) {
        if (text.empty() || !text.starts_with(where.prefix))
            return;
        auto score = suffix.probe(option, text);
        items.push_back({text, option.label(), score, declaration});
    }

    void references(Expectation expected) {
        auto matches = names.candidates(expected.role, where.token, where.prefix, max_names + 1);
        if (matches.size() > max_names) {
            matches.resize(max_names);
            limited = true;
        }
        for (auto token : matches)
            append(expected, doc.lexeme(token), token);
    }

    string render(const Candidate& item) const {
        string result = "{\"text\":" + json_string(item.text);
        result += ",\"insert\":" + json_string(insertion(doc, where.replace, item.text));
        result += ",\"kind\":" + json_string(item.kind);
        result += ",\"suffix\":" + json_string(fit_name(item.score.fit));
        result += ",\"shifted\":" + std::to_string(item.score.shifted);
        if (item.definition) {
            auto token = *item.definition;
            result += ",\"declaration\":" + std::to_string(token);
            auto def = names.definition(token);
            if (def && def->arity)
                result += ",\"arity\":" + std::to_string(*def->arity);
        }
        return result + "}";
    }

  public:
    Proposals(const Snapshot& doc, const Site& site, const Prediction& state, const Names& names)
        : doc(doc), where(site), names(names), suffix(doc, state, site) {}
    void add(Expectation expected) {
        switch (expected.role) {
        case Role::Operand:
        case Role::Callee:
        case Role::Receiver:
        case Role::JumpTarget:
        case Role::EdgeTarget:
            references(expected);
            return;
        default:
            break;
        }
        if (expected.tag == Tag::Type) {
            for (auto [text, width] : widths)
                append(expected, text);
        } else if (expected.tag == Tag::Integer) {
            append(expected, "0");
            append(expected, "1");
        } else if (expected.role == Role::Decimal) {
            // A value-position version token is a decimal literal.
            append(expected, "1.5");
        } else {
            append(expected, expected.literal());
            if (expected.tag == Tag::CutOpen)
                append(expected, "<");
            if (expected.tag == Tag::CutClose)
                append(expected, ">");
        }
    }
    string finish() {
        std::stable_sort(items.begin(), items.end(), rank);
        string out = ",\"items\":[";
        for (auto& item : items) {
            if (&item != &items.front())
                out += ',';
            out += render(item);
        }
        out += "],\"limited\":";
        out += limited ? "true" : "false";
        return out;
    }
};

bool typed_reference(const Snapshot& doc, size_t previous, const Names& names) {
    auto tag = doc.tokens()[previous].tag;
    if (tag != Tag::Local && tag != Tag::Global && tag != Tag::Destination)
        return false;
    // Existing references are complete. An unresolved spelling at a right
    // edge might be an unfinished reference, but never rewrite a binder.
    if (names.definition(previous))
        return false;
    auto role = doc.leaf(previous).role;
    return role == "value-use" || role == "callee" || role == "edge-target" ||
           role == "consumer-use";
}

Prefix prefix_at(const Snapshot& doc, Site& where, const Names& names) {
    auto prefix = predict(doc, where.token);
    if (!where.token || where.comment || !where.prefix.empty())
        return prefix;
    auto previous = where.token - 1;
    auto token = doc.tokens()[previous];
    if (token.span.end != where.replace.begin)
        return prefix;
    bool partial = prefix.blocked && prefix.stop == previous && word_like(token.tag);
    if (partial || (!prefix.blocked && typed_reference(doc, previous, names))) {
        where.token = previous;
        where.replace = token.span;
        where.prefix = doc.lexeme(previous);
        if (partial)
            prefix.blocked = false;
        else
            prefix = predict(doc, previous);
    }
    return prefix;
}

bool can_end(const Snapshot& doc, size_t byte, const Site& site, const Prefix& prefix) {
    if (prefix.blocked || !site.prefix.empty() || !prefix.state.complete())
        return false;
    for (auto& error : doc.input().diagnostics()) {
        if (error.span.begin >= byte)
            break;
        if (error.code.starts_with('L'))
            return false;
    }
    return true;
}
} // namespace

string complete(const Snapshot& doc, size_t offset) {
    auto where = site(doc, offset);
    Names names(doc);
    auto prefix = prefix_at(doc, where, names);
    string out = "{\"replace\":" + range_json(where.replace);
    out += ",\"prefix\":" + json_string(where.prefix);
    out += ",\"comment\":";
    out += where.comment ? "true" : "false";
    if (prefix.blocked)
        out += ",\"blockedAt\":" + range_json(doc.tokens()[prefix.stop].span);
    out += ",\"canEnd\":";
    out += can_end(doc, offset, where, prefix) ? "true" : "false";
    out += ",\"signature\":";
    out += where.comment ? "null" : signature_help(doc, names, where.token);
    out += ",\"expected\":[";
    Proposals options(doc, where, prefix.state, names);
    bool first = true;
    if (!where.comment) {
        for (auto expected : prefix.state.expected()) {
            if (!first)
                out += ',';
            first = false;
            out += "{\"kind\":" + json_string(expected.label());
            if (!expected.literal().empty())
                out += ",\"literal\":" + json_string(expected.literal());
            out += '}';
            if (!prefix.blocked)
                options.add(expected);
        }
    }
    out += ']';
    out += options.finish();
    return out + "}\n";
}
} // namespace air4::syntax
