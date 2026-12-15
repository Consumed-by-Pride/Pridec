#include "diff.hpp"
#include "lexer.hpp"
#include <algorithm>
#include <map>

namespace air4::syntax {
namespace {
// Token streams partition the input, including trivia, so a token edit maps
// directly to a byte range. Whitespace can split or merge between texts; a
// token that differs in content is one change, and a run of changes collapses
// to one hunk covering the shortest enclosing token span.
struct Text {
    string_view bytes;
    vector<Token> tokens;
    explicit Text(string_view source) : bytes(source) {
        Source region(source);
        tokens = Lexer(region).collect();
        if (tokens.back().tag == Tag::Eof)
            tokens.pop_back();
    }
    size_t size() const { return tokens.size(); }
    bool same(size_t a, size_t b) const {
        const auto& x = tokens[a];
        const auto& y = tokens[b];
        return x.tag == y.tag && bytes.substr(x.span.begin, x.span.size()) ==
                                     bytes.substr(y.span.begin, y.span.size());
    }
    Span span(size_t i) const { return tokens[i].span; }
};
struct Limits {
    // Distance rows are bounded: above the cap the diff degrades to one hunk.
    static constexpr size_t max_tokens = 4096;
    static constexpr size_t max_distance = 512;
};
bool same(const Text& x, size_t i, const Text& y, size_t j) {
    const auto& a = x.tokens[i];
    const auto& b = y.tokens[j];
    return a.tag == b.tag && x.bytes.substr(a.span.begin, a.span.size()) ==
                                 y.bytes.substr(b.span.begin, b.span.size());
}
// The JSON form carries removed/inserted text as strings, so inputs must be
// well-formed UTF-8 to reconstruct byte-for-byte. Reject otherwise rather
// than silently substituting replacement characters.
void require_utf8(string_view text, string_view label) {
    size_t i = 0;
    while (i < text.size()) {
        size_t n = scalar_size(text.substr(i));
        if (!n)
            throw std::invalid_argument(std::string(label) + ": invalid UTF-8 at byte " +
                                        std::to_string(i));
        i += n;
    }
}
} // namespace

Difference compare_text(string_view before, string_view after) {
    Difference out;
    require_utf8(before, "before");
    require_utf8(after, "after");
    if (before == after)
        return out;
    Text a(before), b(after);
    if (a.size() > Limits::max_tokens || b.size() > Limits::max_tokens) {
        out.limited = true;
        out.edits.push_back({{0, before.size()}, {0, after.size()}});
        out.distance = 1;
        return out;
    }
    // Myers-style greedy forward pass over token equality. Prefix and suffix
    // matches are trimmed first, which keeps the common case linear and the
    // distance small for localized edits.
    size_t prefix = 0;
    while (prefix < a.size() && prefix < b.size() && same(a, prefix, b, prefix))
        ++prefix;
    size_t suffix = 0;
    auto max_suffix = std::min(a.size(), b.size()) - prefix;
    while (suffix < max_suffix && same(a, a.size() - 1 - suffix, b, b.size() - 1 - suffix))
        ++suffix;
    size_t na = a.size() - prefix - suffix;
    size_t nb = b.size() - prefix - suffix;
    if (na == 0 && nb == 0)
        return out;
    // Bounded dynamic programming for the differing middle when small enough.
    if (na * nb <= Limits::max_distance * Limits::max_distance / 4 && na <= 256 && nb <= 256) {
        vector<vector<size_t>> lcs(na + 1, vector<size_t>(nb + 1));
        for (size_t i = na; i-- > 0;)
            for (size_t j = nb; j-- > 0;)
                lcs[i][j] = same(a, prefix + i, b, prefix + j)
                                ? lcs[i + 1][j + 1] + 1
                                : std::max(lcs[i + 1][j], lcs[i][j + 1]);
        size_t i = 0, j = 0;
        size_t changes = 0;
        auto emit = [&](size_t a0, size_t a1, size_t b0, size_t b1) {
            if (a0 == a1 && b0 == b1)
                return;
            Span left{0, 0}, right{0, 0};
            if (a0 < a1) {
                left.begin = a.span(prefix + a0).begin;
                left.end = a.span(prefix + a1 - 1).end;
            } else {
                // Pure insertion: anchor at the byte before a0 in the before
                // text, which is the end of the preceding retained token.
                left.begin = left.end = prefix + a0 == 0 ? 0 : a.span(prefix + a0 - 1).end;
            }
            if (b0 < b1) {
                right.begin = b.span(prefix + b0).begin;
                right.end = b.span(prefix + b1 - 1).end;
            } else {
                right.begin = right.end = prefix + b0 == 0 ? 0 : b.span(prefix + b0 - 1).end;
            }
            out.edits.push_back({left, right});
            changes += std::max(a1 - a0, b1 - b0);
        };
        size_t run_a = 0, run_b = 0;
        while (i < na || j < nb) {
            if (i < na && j < nb && same(a, prefix + i, b, prefix + j)) {
                emit(run_a, i, run_b, j);
                run_a = i + 1;
                run_b = j + 1;
                ++i;
                ++j;
            } else if (j >= nb || (i < na && lcs[i + 1][j] >= lcs[i][j + 1]))
                ++i;
            else
                ++j;
        }
        emit(run_a, na, run_b, nb);
        out.distance = changes;
        return out;
    }
    // Larger differing middles: one replacement hunk is exact and ordered.
    // Either side may be empty (a pure insertion or deletion); anchor the
    // empty range at the byte after the retained prefix.
    auto hunk = [](const Text& text, size_t count, size_t prefix) {
        if (count)
            return Span{text.span(prefix).begin, text.span(prefix + count - 1).end};
        size_t at = prefix == 0 ? 0 : text.span(prefix - 1).end;
        return Span{at, at};
    };
    Span left = hunk(a, na, prefix);
    Span right = hunk(b, nb, prefix);
    out.edits.push_back({left, right});
    out.distance = std::max(na, nb);
    if (std::max(na, nb) > Limits::max_distance)
        out.limited = true;
    return out;
}

string diff_json(string_view before, string_view after) {
    auto result = compare_text(before, after);
    string out = "{\"limited\":";
    out += result.limited ? "true" : "false";
    out += ",\"distance\":" + std::to_string(result.distance);
    out += ",\"edits\":[";
    for (size_t i = 0; i < result.edits.size(); ++i) {
        if (i)
            out += ',';
        auto& e = result.edits[i];
        out += "{\"before\":" + range_json(e.before) +
               ",\"removed\":" + json_string(before.substr(e.before.begin, e.before.size())) +
               ",\"inserted\":" + json_string(after.substr(e.after.begin, e.after.size())) + "}";
    }
    return out + "]}\n";
}

namespace {
bool overlaps(const Edit& x, const Edit& y) {
    const Span a = x.before, b = y.before;
    if (a.empty() && b.empty())
        return a.begin == b.begin;
    if (a.empty())
        return b.begin < a.begin && a.begin < b.end;
    if (b.empty())
        return a.begin < b.begin && b.begin < a.end;
    return std::max(a.begin, b.begin) < std::min(a.end, b.end);
}
struct Piece {
    Edit edit;
    bool theirs;
};
string_view inserted(const Edit& edit, string_view base, string_view ours, string_view theirs,
                     bool from_theirs) {
    (void)base;
    auto& side = from_theirs ? theirs : ours;
    return side.substr(edit.after.begin, edit.after.size());
}
bool identical(const Edit& x, const Edit& y, string_view ours, string_view theirs) {
    return x.before.begin == y.before.begin && x.before.end == y.before.end &&
           ours.substr(x.after.begin, x.after.size()) ==
               theirs.substr(y.after.begin, y.after.size());
}
} // namespace

Merge merge_text(string_view base, string_view ours, string_view theirs) {
    Merge out;
    require_utf8(base, "base");
    require_utf8(ours, "ours");
    require_utf8(theirs, "theirs");
    if (ours == theirs) {
        out.clean = true;
        out.text = string(ours);
        return out;
    }
    if (base == ours) {
        out.clean = true;
        out.text = string(theirs);
        return out;
    }
    if (base == theirs) {
        out.clean = true;
        out.text = string(ours);
        return out;
    }
    auto left = compare_text(base, ours);
    auto right = compare_text(base, theirs);
    if (left.limited || right.limited) {
        // An exhaustive edit script is unavailable, so no clean merge can be
        // claimed. Report whole-file conflict instead of guessing.
        out.limited = true;
        out.conflicts.push_back({0, base.size()});
        out.text = string(base);
        return out;
    }
    vector<Piece> combined;
    size_t i = 0, j = 0;
    while (i < left.edits.size() || j < right.edits.size()) {
        if (i == left.edits.size()) {
            combined.push_back({right.edits[j++], true});
            continue;
        }
        if (j == right.edits.size()) {
            combined.push_back({left.edits[i++], false});
            continue;
        }
        const auto& a = left.edits[i];
        const auto& b = right.edits[j];
        if (!overlaps(a, b)) {
            // Emit the earlier edit; tied insertions at distinct anchors are
            // ordered deterministically by the base offset.
            if (a.before.begin <= b.before.begin) {
                combined.push_back({a, false});
                ++i;
            } else {
                combined.push_back({b, true});
                ++j;
            }
            continue;
        }
        if (identical(a, b, ours, theirs)) {
            combined.push_back({a, false});
            ++i;
            ++j;
            continue;
        }
        out.conflicts.push_back(
            {std::min(a.before.begin, b.before.begin), std::max(a.before.end, b.before.end)});
        // Keep one side's edit through the conflict region so the edits
        // still describe a deterministic candidate, then skip both.
        combined.push_back({a, false});
        ++i;
        ++j;
    }
    std::ranges::stable_sort(combined, [](const Piece& x, const Piece& y) {
        return x.edit.before.begin != y.edit.before.begin
                   ? x.edit.before.begin < y.edit.before.begin
                   : x.edit.before.end < y.edit.before.end;
    });
    string text;
    size_t cursor = 0;
    for (const auto& piece : combined) {
        const auto& edit = piece.edit;
        if (edit.before.begin < cursor)
            continue;
        text.append(base.substr(cursor, edit.before.begin - cursor));
        auto replacement = inserted(edit, base, ours, theirs, piece.theirs);
        text.append(replacement);
        cursor = edit.before.end;
        out.edits.push_back({edit.before, string(replacement)});
    }
    text.append(base.substr(cursor));
    out.clean = out.conflicts.empty();
    out.text = std::move(text);
    return out;
}

string merge_json(string_view base, string_view ours, string_view theirs) {
    auto result = merge_text(base, ours, theirs);
    string out = "{\"clean\":";
    out += result.clean ? "true" : "false";
    out += ",\"limited\":";
    out += result.limited ? "true" : "false";
    out += ",\"conflicts\":[";
    for (size_t i = 0; i < result.conflicts.size(); ++i) {
        if (i)
            out += ',';
        out += range_json(result.conflicts[i]);
    }
    out += "],\"edits\":[";
    for (size_t i = 0; i < result.edits.size(); ++i) {
        if (i)
            out += ',';
        auto& e = result.edits[i];
        out += "{\"before\":" + range_json(e.before) + ",\"inserted\":" + json_string(e.inserted) +
               "}";
    }
    out += "],\"text\":" + json_string(result.text) + "}\n";
    return out;
}
} // namespace air4::syntax
