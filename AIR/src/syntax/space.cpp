#include "space.hpp"
#include "equiv.hpp"
namespace air4::syntax {
namespace {
// Desired horizontal layout between two adjacent significant tokens on the
// same line. Newlines and comments are never crossed, so this only replaces
// a run of spaces/tabs with either nothing or one space. The rules mirror
// the project's preferred spelling; they are a layout service, never a
// language rule.
class Rules {
    const Snapshot& doc;
    SpaceOptions options;

    bool belongs_to(size_t token, string_view kind) const {
        return doc.nodes()[doc.leaf(token).owner].kind == kind;
    }
    // The colon has four roles: literal annotation (tight), parameter and
    // block label (tight left, space right), and the LAIR instruction type
    // (spaces on both sides).
    bool colon_before(size_t colon) const {
        return belongs_to(colon, "lair.binding") || !options.tight_colons;
    }
    bool colon_after(size_t colon) const {
        return !belongs_to(colon, "literal") || !options.tight_colons;
    }

  public:
    Rules(const Snapshot& doc, SpaceOptions options) : doc(doc), options(options) {}

    bool space(size_t left, size_t right) const {
        auto lt = doc.tokens()[left].tag;
        auto rt = doc.tokens()[right].tag;
        if (rt == Tag::Comma || rt == Tag::Semicolon || rt == Tag::RightParen ||
            rt == Tag::CutClose)
            return false;
        if (rt == Tag::Colon)
            return colon_before(right);
        if (rt == Tag::LeftParen)
            return false;
        if (rt == Tag::CutOpen)
            return !(lt == Tag::LeftParen || lt == Tag::CutOpen);
        if (rt == Tag::LeftBrace)
            return !(lt == Tag::LeftBrace || lt == Tag::LeftParen || lt == Tag::CutOpen);
        if (rt == Tag::RightBrace)
            return !(lt == Tag::LeftBrace || lt == Tag::RightBrace || lt == Tag::RightParen);
        if (rt == Tag::Arrow)
            return options.around_arrows;
        if (rt == Tag::Equal)
            return options.around_equal;
        if (rt == Tag::Bar)
            return options.around_bar;
        // The right token is word-like now.
        if (lt == Tag::LeftParen || lt == Tag::CutOpen)
            return false;
        if (lt == Tag::LeftBrace)
            return true;
        if (lt == Tag::Comma)
            return options.space_after_commas;
        if (lt == Tag::Semicolon)
            return true;
        if (lt == Tag::Colon)
            return colon_after(left);
        if (lt == Tag::Arrow)
            return options.around_arrows;
        if (lt == Tag::Equal)
            return options.around_equal;
        if (lt == Tag::Bar)
            return options.around_bar;
        if (lt == Tag::RightBrace)
            return true;
        // Keywords, names, literals and types that sit next to one another
        // need one separating space to remain distinct tokens.
        return true;
    }
};
} // namespace
SpaceReport normalize_space(const Snapshot& doc, const SpaceOptions& options) {
    if (!doc.valid())
        throw std::invalid_argument("spacing normalization requires valid syntax");
    if (doc.text().size() > options.limit)
        throw std::invalid_argument("spacing input exceeds byte limit");
    SpaceReport report;
    Rules rules(doc, options);
    const auto& tokens = doc.tokens();
    const auto& text = doc.text();
    string out;
    out.reserve(text.size() + 256);
    size_t cursor = 0;
    for (size_t i = 0; i < tokens.size(); ++i) {
        if (trivia(tokens[i].tag) || tokens[i].tag == Tag::Eof)
            continue;
        size_t j = i + 1;
        while (j < tokens.size() && tokens[j].tag == Tag::Space)
            ++j;
        if (j >= tokens.size() || tokens[j].tag == Tag::Eof)
            continue;
        if (tokens[j].tag == Tag::Comment || tokens[j].tag == Tag::Newline) {
            ++report.skipped;
            continue;
        }
        if (trivia(tokens[j].tag))
            continue;
        // tokens[i] and tokens[j] are the ends of one same-line gap.
        Span gap{tokens[i].span.end, tokens[j].span.begin};
        string desired = rules.space(i, j) ? " " : "";
        if (gap.slice(text) != desired) {
            out.append(text.substr(cursor, gap.begin - cursor));
            out.append(desired);
            cursor = gap.end;
            report.edits.push_back({gap, desired});
        }
        i = j - 1;
    }
    if (report.edits.empty()) {
        report.text = string(text);
        return report;
    }
    out.append(text.substr(cursor));
    check_equivalent(doc, out);
    report.text = std::move(out);
    return report;
}
string space_report_json(const Snapshot& doc, const SpaceOptions& options) {
    auto report = normalize_space(doc, options);
    string out = "{\"changed\":" + std::to_string(report.edits.size());
    out += ",\"skipped\":" + std::to_string(report.skipped);
    out += ",\"edits\":[";
    for (size_t i = 0; i < report.edits.size(); ++i) {
        if (i)
            out += ',';
        auto& edit = report.edits[i];
        out += "{\"range\":" + range_json(edit.range) + ",\"text\":" + json_string(edit.text) + "}";
    }
    out += "],\"text\":" + json_string(report.text) + "}\n";
    return out;
}
} // namespace air4::syntax
