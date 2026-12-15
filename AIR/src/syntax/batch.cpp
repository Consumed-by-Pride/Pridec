#include "document.hpp"
#include "parser.hpp"
#include <algorithm>
namespace air4::syntax {
namespace {
// Each island covers complete edits in one supported production. Two
// adjacent islands may touch, but neither changes its boundary tokens.
struct Island {
    size_t id;
    Span before, after;
    size_t depth;
    Trace fragment;
    vector<Token> tokens;
};
struct Offset {
    size_t from, to;
    size_t operator()(size_t n) const {
        if (n < from)
            throw std::logic_error("incremental range crosses an island");
        return to + (n - from);
    }
};
struct Checkpoint {
    size_t original;
    Offset tokens, nodes;
};
class Batch {
    const Snapshot& old;
    string_view text;
    vector<Island> islands;
    vector<Checkpoint> checkpoints{{0, {0, 0}, {0, 0}}};
    size_t retained_tokens, retained_nodes;
    bool candidate(size_t i, Span edit) const {
        const auto& n = old.nodes()[i];
        if (!reparse_boundary(n.kind))
            return false;
        auto left = old.tokens()[n.first].span;
        auto right = old.tokens()[n.limit - 1].span;
        return left.end <= edit.begin && edit.end <= right.begin;
    }
    bool select(Span edit) {
        auto token = old.locate(edit.begin);
        if (!islands.empty() && candidate(islands.back().id, edit))
            return true;
        std::optional<size_t> node = old.leaf(token).owner;
        while (node && !candidate(*node, edit))
            node = old.branch(*node).parent;
        if (!node)
            return false;
        // A later edit may select an enclosing production that already
        // contains an earlier island. Its subtree has larger preorder
        // indices, so pop those islands and replay them as one range.
        while (!islands.empty() && islands.back().id >= *node)
            islands.pop_back();
        size_t depth = 0;
        auto up = old.branch(*node).parent;
        while (up) {
            if (old.nodes()[*up].kind == "air.body")
                ++depth;
            up = old.branch(*up).parent;
        }
        islands.push_back({*node, old.extent(*node), {}, depth, {}, {}});
        return true;
    }
    bool parse(Island& part) {
        Source region(part.after.slice(text));
        auto& n = old.nodes()[part.id];
        Parser reader(region, Product::SyntaxOnly, &part.fragment, &part.tokens);
        if (!reader.fragment(n.kind, old.low(), part.depth))
            return false;
        part.tokens.pop_back();
        if (part.tokens.size() < 2)
            return false;
        auto& first = part.tokens.front();
        auto& last = part.tokens.back();
        auto& left = old.tokens()[n.first];
        auto& right = old.tokens()[n.limit - 1];
        if (first.tag != left.tag || first.span.begin || first.span.size() != left.span.size())
            return false;
        if (last.tag != right.tag || last.span.end != part.after.size() ||
            last.span.size() != right.span.size())
            return false;
        return true;
    }
    void checkpoint(const Island& part) {
        auto& n = old.nodes()[part.id];
        auto previous = checkpoints.back();
        auto end_token = previous.tokens(n.first) + part.tokens.size();
        auto end_node = previous.nodes(part.id) + part.fragment.all().size();
        checkpoints.push_back({n.subtree_end, {n.limit, end_token}, {n.subtree_end, end_node}});
        retained_tokens -= n.limit - n.first;
        retained_nodes -= n.subtree_end - part.id;
    }
    const Checkpoint& at(size_t original) const {
        auto it =
            std::upper_bound(checkpoints.begin(), checkpoints.end(), original,
                             [](size_t id, const Checkpoint& cp) { return id < cp.original; });
        return *std::prev(it);
    }
    void copy_nodes(vector<Node>& out, size_t start, size_t end, const Checkpoint& base) const {
        for (size_t i = start; i < end; ++i) {
            auto copy = old.nodes()[i];
            // An ancestor's opening token can precede all edits while its closing
            // token follows several islands. Translate the two ends independently.
            auto& finish = copy.subtree_end <= end ? base : at(copy.subtree_end);
            copy.first = base.tokens(copy.first);
            copy.limit = finish.tokens(copy.limit);
            copy.subtree_end = finish.nodes(copy.subtree_end);
            out.push_back(copy);
        }
    }
    void copy_tokens(vector<Token>& out, size_t start, size_t end, Offset bytes) const {
        for (size_t i = start; i < end; ++i) {
            auto token = old.tokens()[i];
            token.span = {bytes(token.span.begin), bytes(token.span.end)};
            out.push_back(token);
        }
    }

  public:
    Batch(const Snapshot& base, string_view changed)
        : old(base), text(changed), retained_tokens(base.tokens().size()),
          retained_nodes(base.nodes().size()) {}
    bool prepare(std::span<const Change> edits) {
        for (auto& edit : edits)
            if (!select(edit.range))
                return false;
        if (islands.size() < 2)
            return false;
        size_t i = 0;
        Offset bytes{0, 0};
        for (auto& part : islands) {
            part.after.begin = bytes(part.before.begin);
            auto start = i;
            while (i < edits.size() && edits[i].range.begin < part.before.end) {
                auto& edit = edits[i++];
                if (!candidate(part.id, edit.range))
                    return false;
                bytes = {edit.range.end, bytes(edit.range.begin) + edit.replacement.size()};
            }
            if (i == start)
                return false;
            part.after.end = bytes(part.before.end);
            if (!parse(part))
                return false;
            checkpoint(part);
        }
        return i == edits.size();
    }
    Update splice(vector<Token>& tokens, vector<Node>& nodes) const {
        auto& last = checkpoints.back();
        tokens.reserve(last.tokens(old.tokens().size()));
        nodes.reserve(last.nodes(old.nodes().size()));
        Offset bytes{0, 0};
        for (size_t i = 0; i < islands.size(); ++i) {
            auto& part = islands[i];
            auto& base = checkpoints[i];
            auto& n = old.nodes()[part.id];
            copy_tokens(tokens, base.tokens.from, n.first, bytes);
            copy_nodes(nodes, base.nodes.from, part.id, base);
            auto token_base = tokens.size(), node_base = nodes.size();
            for (auto token : part.tokens) {
                token.span.begin += part.after.begin;
                token.span.end += part.after.begin;
                tokens.push_back(token);
            }
            for (auto node : part.fragment.all()) {
                node.first += token_base;
                node.limit += token_base;
                node.subtree_end += node_base;
                nodes.push_back(node);
            }
            bytes = {part.before.end, part.after.end};
        }
        copy_tokens(tokens, last.tokens.from, old.tokens().size(), bytes);
        copy_nodes(nodes, last.nodes.from, old.nodes().size(), last);
        auto& a = islands.front();
        auto& b = islands.back();
        return {"batch",
                {{a.before.begin, b.before.end}, {a.after.begin, b.after.end}},
                retained_tokens,
                retained_nodes};
    }
};
} // namespace
bool Snapshot::batch(const Snapshot& base, std::span<const Change> edits) {
    Batch builder(base, bytes);
    if (!builder.prepare(edits))
        return false;
    update = builder.splice(stream, trace.nodes);
    return true;
}
} // namespace air4::syntax
