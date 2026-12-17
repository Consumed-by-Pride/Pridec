#include "repair.hpp"
#include "parser.hpp"
#include "predict.hpp"
#include <algorithm>

namespace air4::syntax {
bool punctuation_only(Tag tag) {
    switch (tag) {
    case Tag::Comma:
    case Tag::Colon:
    case Tag::Equal:
    case Tag::Arrow:
    case Tag::Bar:
    case Tag::LeftParen:
    case Tag::RightParen:
    case Tag::LeftBrace:
    case Tag::RightBrace:
    case Tag::CutOpen:
    case Tag::CutClose:
    case Tag::Semicolon:
        return true;
    default:
        return false;
    }
}

namespace {
// Work is bounded by candidate count AND total bytes passed through the
// real parser. Do not repeatedly parse huge modules to speculate on a typo.
constexpr size_t max_attempts = 48;
constexpr size_t byte_limit = 32 * 1024 * 1024;
constexpr size_t max_successes = 6;
constexpr size_t max_edits = 32;

bool same(const Fix& a, const Fix& b) {
    return a.span.begin == b.span.begin && a.span.end == b.span.end && a.text == b.text;
}

bool normalize(vector<Fix>& fixes, size_t limit) {
    if (fixes.empty() || fixes.size() > max_edits)
        return false;
    std::stable_sort(fixes.begin(), fixes.end(),
                     [](const Fix& a, const Fix& b) { return a.span.begin < b.span.begin; });
    size_t cursor = 0;
    for (const auto& fix : fixes) {
        if (fix.span.begin < cursor || fix.span.begin > fix.span.end || fix.span.end > limit)
            return false;
        cursor = fix.span.end;
    }
    return true;
}

string apply_plan(string_view source, const vector<Fix>& edits) {
    string result;
    result.reserve(source.size());
    size_t cursor = 0;
    for (auto& edit : edits) {
        result.append(source.substr(cursor, edit.span.begin - cursor));
        result.append(edit.text);
        cursor = edit.span.end;
    }
    result.append(source.substr(cursor));
    return result;
}

bool closing(Tag tag) {
    return tag == Tag::RightBrace || tag == Tag::RightParen || tag == Tag::CutClose ||
           tag == Tag::Semicolon;
}

string_view preferred(const Snapshot& doc, size_t i, Tag tag) {
    if (tag != Tag::CutClose)
        return spelling(tag);
    while (i > 0) {
        --i;
        auto actual = doc.tokens()[i].tag;
        if (actual == Tag::CutOpen)
            return doc.lexeme(i) == "<" ? ">" : "⟩";
        if (actual == Tag::LeftBrace || actual == Tag::RightBrace)
            break;
    }
    return spelling(tag);
}

size_t previous_end(const Snapshot& doc, size_t i) {
    while (i && trivia(doc.tokens()[i - 1].tag))
        --i;
    return i ? doc.tokens()[i - 1].span.end : 0;
}

bool header_damaged(const Snapshot& doc) {
    // Never invent a language selection or upgrade a file to a different
    // format. A missing semicolon after an exact 4.0 is still repairable.
    bool language = false;
    for (size_t i = 0; i < doc.tokens().size(); ++i) {
        auto tag = doc.tokens()[i].tag;
        if (trivia(tag))
            continue;
        if (!language) {
            if (tag != Tag::Air && tag != Tag::Lair)
                return true;
            language = true;
        } else
            return tag != Tag::Version || doc.lexeme(i) != "4.0";
    }
    return true;
}

string edits_json(const vector<Fix>& edits) {
    string result = "[";
    for (auto& edit : edits) {
        if (&edit != &edits.front())
            result += ',';
        result += "{\"range\":" + range_json(edit.span);
        result += ",\"text\":" + json_string(edit.text) + "}";
    }
    return result + "]";
}
} // namespace

bool Repair::try_plan(Proposal plan) {
    if (limited)
        return false;
    if (!normalize(plan.edits, doc.text().size()))
        return false;
    for (auto& previous : tested) {
        if (std::equal(previous.edits.begin(), previous.edits.end(), plan.edits.begin(),
                       plan.edits.end(), same))
            return false;
    }
    if (attempts >= max_attempts || successful.size() >= max_successes ||
        doc.text().size() > remaining_bytes) {
        limited = true;
        return false;
    }
    auto changed = apply_plan(doc.text(), plan.edits);
    if (changed.size() > remaining_bytes) {
        limited = true;
        return false;
    }
    if (changed == doc.text())
        return false;
    remaining_bytes -= changed.size();
    ++attempts;
    tested.push_back(std::move(plan));
    Source trial(changed);
    Parser(trial, Product::SyntaxOnly).module();
    if (trial.failed())
        return false;
    successful.push_back(tested.size() - 1);
    return true;
}

void Repair::reported() {
    vector<Fix> all;
    for (const auto& error : doc.input().diagnostics()) {
        if (error.fix)
            all.push_back(*error.fix);
    }
    if (all.empty())
        return;
    // A single typo can cascade into many inaccurate suggestions. Try
    // singles, the combined batch, and leave-one-out subsets. All edits are
    // expressed in original byte coordinates, even equal-offset insertions.
    if (all.size() == 1) {
        try_plan({all, "diagnostic"});
        return;
    }
    try_plan({all, "batch"});
    for (const auto& fix : all) {
        if (limited)
            return;
        if (try_plan({{fix}, "diagnostic"}))
            return;
    }
    if (!successful.empty() || all.size() < 3)
        return;
    for (size_t i = 0; i < all.size() && !limited; ++i) {
        auto subset = all;
        subset.erase(subset.begin() + i);
        if (try_plan({std::move(subset), "subset"}))
            break;
    }
}

void Repair::predicted() {
    size_t eof = doc.tokens().size() - 1;
    auto prefix = predict(doc, eof);
    auto i = prefix.stop;
    auto found = doc.tokens()[i];
    auto gap = previous_end(doc, i);
    if (punctuation_only(found.tag))
        try_plan({{{found.span, ""}}, "remove"});
    for (auto expected : prefix.state.expected()) {
        if (!punctuation_only(expected.tag))
            continue;
        auto word = preferred(doc, i, expected.tag);
        try_plan({{{{gap, gap}, string(word)}}, "insert"});
        if (found.tag == Tag::Eof || !punctuation_only(found.tag))
            continue;
        try_plan({{{found.span, string(word)}}, "replace"});
    }
    // The first mismatching token can be either half of a transposition.
    if (!punctuation_only(found.tag))
        return;
    size_t next = i + 1;
    while (next < eof && trivia(doc.tokens()[next].tag))
        ++next;
    if (next < eof && punctuation_only(doc.tokens()[next].tag)) {
        try_plan({{{found.span, string(doc.lexeme(next))},
                   {doc.tokens()[next].span, string(doc.lexeme(i))}},
                  "transpose"});
    }
    size_t prior = i;
    while (prior && trivia(doc.tokens()[prior - 1].tag))
        --prior;
    if (!prior)
        return;
    --prior;
    auto left = doc.tokens()[prior];
    if (!punctuation_only(left.tag))
        return;
    try_plan({{{left.span, string(doc.lexeme(i))}, {found.span, string(doc.lexeme(prior))}},
              "transpose"});
}

void Repair::closing_sequence() {
    // Finish a truncated prefix only when a unique sequence of punctuation
    // can close it. No new operands, branches, operations or names.
    const auto eof = doc.tokens().size() - 1;
    auto prefix = predict(doc, eof);
    if (prefix.blocked)
        return;
    string text;
    for (size_t i = 0; i < max_edits && !prefix.state.complete(); ++i) {
        std::optional<Tag> candidate;
        for (auto expected : prefix.state.expected()) {
            if (!closing(expected.tag))
                continue;
            if (candidate)
                return;
            candidate = expected.tag;
        }
        if (!candidate)
            return;
        auto word = preferred(doc, eof, *candidate);
        if (!prefix.state.accept(*candidate, word))
            return;
        text += word;
    }
    if (text.empty() || !prefix.state.complete())
        return;
    auto offset = previous_end(doc, eof);
    try_plan({{{{offset, offset}, text}}, "close-prefix"});
}

string Repair::render() const {
    string result = "{\"syntaxValid\":";
    result += doc.valid() ? "true" : "false";
    result += ",\"attempts\":" + std::to_string(attempts);
    result += ",\"limited\":";
    result += limited ? "true" : "false";
    result += ",\"plans\":[";
    for (auto id : successful) {
        auto& plan = tested[id];
        if (id != successful.front())
            result += ',';
        result += "{\"origin\":" + json_string(plan.origin);
        result += ",\"edits\":" + edits_json(plan.edits) + "}";
    }
    return result + "]}\n";
}

string Repair::run() {
    if (doc.valid() || header_damaged(doc))
        return render();
    remaining_bytes = byte_limit;
    if (doc.text().size() > byte_limit || doc.input().full()) {
        limited = true;
        return render();
    }
    // For an unfinished prefix prefer a single insertion over several
    // independent zero-width fixes at the same offset.
    closing_sequence();
    if (!limited && successful.empty())
        reported();
    if (!limited && successful.empty())
        predicted();
    if (!limited && successful.empty())
        search();
    return render();
}
} // namespace air4::syntax
