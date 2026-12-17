#include "names.hpp"

namespace air4::syntax {
namespace {
string token_json(const Snapshot& doc, size_t index) {
    auto token = doc.tokens()[index];
    auto& info = doc.leaf(index);
    string result = "{\"index\":" + std::to_string(index);
    result += ",\"range\":" + range_json(token.span);
    result += ",\"category\":" + json_string(category(token.tag));
    result += ",\"text\":" + json_string(doc.lexeme(index));
    if (!info.role.empty())
        result += ",\"role\":" + json_string(info.role);
    if (info.partner)
        result += ",\"match\":" + range_json(doc.tokens()[*info.partner].span);
    return result + "}";
}

string path_json(const Snapshot& doc, size_t owner) {
    // Innermost first. Equal spans are meaningful, e.g. a branch slot
    // and its edge are different semantic positions in the same bytes.
    string result = "[";
    std::optional<size_t> next = owner;
    while (next) {
        auto id = *next;
        const auto& branch = doc.branch(id);
        if (id != owner)
            result += ',';
        result += "{\"node\":" + std::to_string(id);
        result += ",\"kind\":" + json_string(doc.nodes()[id].kind);
        result += ",\"range\":" + range_json(doc.extent(id));
        if (branch.parent)
            result += ",\"field\":" + json_string(branch.field);
        result += '}';
        next = branch.parent;
    }
    return result + "]";
}

string related_json(const Snapshot& doc, size_t token) {
    Names names(doc);
    auto declaration = names.definition(token);
    if (!declaration)
        return "null";
    string result = "{\"definition\":" + range_json(doc.tokens()[declaration->token].span);
    result += ",\"uses\":[";
    bool first = true;
    for (auto ref : declaration->references) {
        if (!first)
            result += ',';
        first = false;
        result += range_json(doc.tokens()[ref].span);
    }
    return result + "]}";
}

string diagnostic_ids(const Snapshot& doc, size_t offset) {
    string list = "[";
    auto& diagnostics = doc.input().diagnostics();
    for (size_t i = 0; i < diagnostics.size(); ++i) {
        auto span = diagnostics[i].span;
        if (span.begin > offset)
            break;
        if (span.end <= offset && !span.empty())
            continue;
        if (list.size() > 1)
            list += ',';
        list += std::to_string(i);
    }
    return list + "]";
}

// Fold the interior, not the braces. Never infer a pair for an unmatched
// token in recovered text. Consecutive whole-line comments are a single fold.
class Folds {
    const Snapshot& doc;
    string list = "[";
    std::optional<Span> comment;
    bool clean = true;
    bool has_comment = false;

    void add(string_view kind, Span span) {
        auto& source = doc.input();
        if (source.position(span.begin).line == source.position(span.end).line)
            return;
        if (list.size() > 1)
            list += ',';
        list += "{\"kind\":" + json_string(kind) + ",\"range\":" + range_json(span) + "}";
    }
    void flush() {
        if (comment)
            add("comments", *comment);
        comment.reset();
    }
    void consume(size_t i) {
        const auto& t = doc.tokens()[i];
        if (t.tag == Tag::Space)
            return;
        if (t.tag == Tag::Newline) {
            if (!has_comment)
                flush();
            clean = true;
            has_comment = false;
            return;
        }
        if (t.tag == Tag::Comment && clean) {
            if (comment)
                comment->end = t.span.end;
            else
                comment = t.span;
            has_comment = true;
        } else {
            flush();
            if (auto mate = doc.leaf(i).partner; mate && *mate > i) {
                auto owner = doc.leaf(i).owner;
                add(doc.nodes()[owner].kind, {t.span.end, doc.tokens()[*mate].span.begin});
            }
        }
        clean = false;
    }

  public:
    explicit Folds(const Snapshot& doc) : doc(doc) {}
    string run() {
        for (size_t i = 0; i < doc.tokens().size(); ++i)
            consume(i);
        flush();
        return list + "]";
    }
};
} // namespace

string lookup(const Snapshot& doc, size_t offset) {
    auto id = doc.locate(offset);
    auto owner = doc.leaf(id).owner;
    string result = "{\"byte\":" + std::to_string(offset);
    result += ",\"utf16\":" + point_json(doc.point_at(offset));
    result += ",\"token\":" + token_json(doc, id);
    result += ",\"path\":" + path_json(doc, owner);
    result += ",\"diagnostics\":" + diagnostic_ids(doc, offset);
    if (!doc.leaf(id).role.empty())
        result += ",\"binding\":" + related_json(doc, id);
    return result + "}\n";
}

string structure(const Snapshot& doc) {
    string result = "{\"syntaxValid\":";
    result += doc.valid() ? "true" : "false";
    result += ",\"names\":" + Names(doc).outline();
    result += ",\"folds\":" + Folds(doc).run();
    return result + "}\n";
}
} // namespace air4::syntax
