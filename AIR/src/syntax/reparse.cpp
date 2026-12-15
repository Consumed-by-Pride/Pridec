#include "document.hpp"
#include "parser.hpp"
#include "relex.hpp"
#include <algorithm>

namespace air4::syntax {
namespace {
// Offsets are unsigned. Translate suffixes relative to their old and new
// anchors rather than forming an underflowing size_t delta on deletion.
size_t shift(size_t index, size_t from, size_t to) {
    if (index < from)
        throw std::logic_error("invalid suffix rebase");
    return to + (index - from);
}

Impact replace(string_view text, std::span<const Change> edits, string& next) {
    if (edits.empty())
        throw std::invalid_argument("empty edit transaction");
    size_t cursor = 0;
    size_t length = text.size();
    for (const auto& edit : edits) {
        auto range = edit.range;
        if (range.begin > range.end || range.end > text.size())
            throw std::invalid_argument("edit outside document");
        if (range.begin < cursor)
            throw std::invalid_argument("unordered or overlapping edits");
        length -= range.size();
        if (edit.replacement.size() > next.max_size() - length)
            throw std::invalid_argument("edited document too large");
        length += edit.replacement.size();
        cursor = range.end;
    }
    next.reserve(length);
    cursor = 0;
    for (const auto& edit : edits) {
        next.append(text.substr(cursor, edit.range.begin - cursor));
        next.append(edit.replacement);
        cursor = edit.range.end;
    }
    auto start = edits.front().range.begin;
    Impact impact{{start, cursor}, {start, next.size()}};
    next.append(text.substr(cursor));
    return impact;
}

bool interchangeable(Tag before, Tag after) {
    // Do not generalize destinations: ^entry has a special grammar role.
    // Do not treat a version like a number: only the bytes 4.0 are legal.
    if (primitive(before))
        return primitive(after);
    if (before != after)
        return false;
    switch (before) {
    case Tag::Comment:
    case Tag::Space:
    case Tag::Newline:
    case Tag::Integer:
    case Tag::Type:
    case Tag::Global:
    case Tag::Local:
        return true;
    default:
        return false;
    }
}
} // namespace

bool reparse_boundary(string_view kind) {
    return kind == "parameters" || kind == "arguments" || kind == "cut" || kind == "air.binding" ||
           kind == "lair.binding" || kind == "air.body" || kind == "lair.cfg" ||
           kind == "air.function" || kind == "lair.function";
}

class Reparse {
    const Snapshot& old;
    Snapshot& next;
    Impact change;

    Span translate(Span span) const {
        return {span.begin, shift(span.end, change.before.end, change.after.end)};
    }

    // When both edges of a token survive lexing, the grammar can often
    // reuse the whole trace. Check both neighbours too: a new slash might
    // start a comment or a changed line ending might consolidate CRLF.
    bool leaf_edit(size_t id) {
        const auto& list = old.stream;
        auto token = list[id];
        if (token.tag == Tag::Eof || change.before.end > token.span.end)
            return false;
        auto after = translate(token.span);
        if (after.empty())
            return false;
        size_t first = id ? id - 1 : 0;
        size_t limit = std::min(id + 2, list.size() - 1);
        size_t start = list[first].span.begin;
        size_t end = translate(list[limit - 1].span).end;
        Source region(next.text().substr(start, end - start));
        Lexer lexer(region);
        auto new_tag = token.tag;
        for (size_t i = first; i < limit; ++i) {
            auto scan = lexer.next();
            auto expected = list[i].span;
            if (i == id) {
                if (!interchangeable(token.tag, scan.tag))
                    return false;
                expected = after;
                new_tag = scan.tag;
            } else {
                if (scan.tag != list[i].tag)
                    return false;
                if (i > id)
                    expected = move_suffix(expected);
            }
            if (scan.span.begin + start != expected.begin || scan.span.end + start != expected.end)
                return false;
        }
        if (region.failed() || lexer.next().tag != Tag::Eof)
            return false;
        next.stream = list;
        next.stream[id] = {new_tag, after};
        for (size_t i = id + 1; i < list.size(); ++i)
            next.stream[i].span = move_suffix(list[i].span);
        next.trace.nodes = old.trace.nodes;
        next.update = {"token", {token.span, after}, list.size() - 1, old.nodes().size()};
        return true;
    }

    Span move_suffix(Span s) const {
        return {shift(s.begin, change.before.end, change.after.end),
                shift(s.end, change.before.end, change.after.end)};
    }

    std::optional<size_t> select(size_t token) const {
        std::optional<size_t> current = old.leaf(token).owner;
        while (current) {
            const auto& node = old.nodes()[*current];
            if (reparse_boundary(node.kind)) {
                // Exclude overlap with either exterior token. For a binding
                // or function the first keyword/name must remain intact.
                auto first = old.stream[node.first].span;
                auto last = old.stream[node.limit - 1].span;
                if (first.end <= change.before.begin && change.before.end <= last.begin)
                    return current;
            }
            current = old.branch(*current).parent;
        }
        return {};
    }

    size_t depth(size_t node) const {
        size_t n = 0;
        auto parent = old.branch(node).parent;
        while (parent) {
            if (old.nodes()[*parent].kind == "air.body")
                ++n;
            parent = old.branch(*parent).parent;
        }
        return n;
    }

    bool stable_edges(const Node& replaced, const vector<Token>& replacement, Span after) const {
        if (replacement.size() < 3 || replacement.back().tag != Tag::Eof)
            return false;
        const Token& start = replacement.front();
        const Token& end = replacement[replacement.size() - 2];
        const auto& first = old.stream[replaced.first];
        const auto& last = old.stream[replaced.limit - 1];
        return start.tag == first.tag && start.span.begin == 0 &&
               start.span.size() == first.span.size() && end.tag == last.tag &&
               end.span.size() == last.span.size() && end.span.end == after.size();
    }

    void splice_tokens(const Node& n, Span after, const vector<Token>& fragment) {
        auto& out = next.stream;
        const auto& list = old.stream;
        out.reserve(list.size() - (n.limit - n.first) + fragment.size() - 1);
        out.insert(out.end(), list.begin(), list.begin() + n.first);
        for (Token token : fragment) {
            if (token.tag == Tag::Eof)
                break;
            token.span.begin += after.begin;
            token.span.end += after.begin;
            out.push_back(token);
        }
        for (size_t i = n.limit; i < list.size(); ++i)
            out.push_back({list[i].tag, move_suffix(list[i].span)});
    }

    void splice_nodes(size_t id, const Trace& fragment) {
        const auto& list = old.trace.nodes;
        auto& out = next.trace.nodes;
        auto& n = list[id];
        size_t token_limit = n.first + fragment.all().front().limit;
        size_t node_limit = id + fragment.all().size();
        out.reserve(list.size() - n.subtree_end + node_limit);
        for (size_t i = 0; i < id; ++i) {
            Node copy = list[i];
            // Preorder ensures that any earlier node straddling this index
            // is an ancestor, never a partially intersecting sibling.
            if (copy.subtree_end > id) {
                copy.subtree_end = shift(copy.subtree_end, n.subtree_end, node_limit);
                copy.limit = shift(copy.limit, n.limit, token_limit);
            }
            out.push_back(copy);
        }
        for (Node copy : fragment.all()) {
            copy.first += n.first;
            copy.limit += n.first;
            copy.subtree_end += id;
            out.push_back(copy);
        }
        for (size_t i = n.subtree_end; i < list.size(); ++i) {
            Node copy = list[i];
            copy.first = shift(copy.first, n.limit, token_limit);
            copy.limit = shift(copy.limit, n.limit, token_limit);
            copy.subtree_end = shift(copy.subtree_end, n.subtree_end, node_limit);
            out.push_back(copy);
        }
    }

    bool subtree(size_t id) {
        auto& node = old.nodes()[id];
        auto before = old.extent(id);
        auto after = translate(before);
        Source local(next.source.text(after));
        Trace fragment;
        vector<Token> tokens;
        Parser parser(local, Product::SyntaxOnly, &fragment, &tokens);
        if (!parser.fragment(node.kind, old.low(), depth(id)))
            return false;
        if (!stable_edges(node, tokens, after))
            return false;
        splice_tokens(node, after, tokens);
        splice_nodes(id, fragment);
        next.update = {node.kind,
                       {before, after},
                       old.stream.size() - (node.limit - node.first),
                       old.nodes().size() - (node.subtree_end - id)};
        return true;
    }

    void lines() {
        size_t cursor = 0;
        for (const auto& token : next.stream) {
            if (token.span.begin != cursor || token.span.end > next.bytes.size())
                throw std::logic_error("bad incremental token partition");
            cursor = token.span.end;
            if (token.tag == Tag::Newline)
                next.source.newline(cursor);
        }
    }

  public:
    Reparse(const Snapshot& base, Snapshot& target, Impact edit)
        : old(base), next(target), change(edit) {}
    void run(std::span<const Change> edits) {
        // Damaged files have non-local recovery state and diagnostic budgets.
        // Never splice across one, even if all diagnostics lie outside the edit.
        if (old.valid()) {
            auto token = old.locate(change.before.begin);
            bool success = leaf_edit(token);
            if (!success && edits.size() > 1)
                success = next.batch(old, edits);
            if (!success) {
                if (auto id = select(token))
                    success = subtree(*id);
            }
            if (success) {
                lines();
                next.finish();
                return;
            }
        }
        Relex replay(old, next.source, change);
        Parser(next.source, Product::SyntaxOnly, &next.trace, &next.stream, &replay).module();
        next.update = replay.summary();
        next.finish();
    }
};

std::unique_ptr<Snapshot> Snapshot::edit(std::span<const Change> edits) const {
    string changed;
    Impact impact = replace(bytes, edits, changed);
    auto result = std::unique_ptr<Snapshot>(new Snapshot(std::move(changed)));
    Reparse(*this, *result, impact).run(edits);
    return result;
}
} // namespace air4::syntax
