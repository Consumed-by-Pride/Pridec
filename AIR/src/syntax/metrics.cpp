#include "metrics.hpp"
namespace air4::syntax {
namespace {
struct Walker {
    const Snapshot& doc;
    Metrics value;
    void visit(size_t id, size_t depth) {
        const auto& n = doc.nodes()[id];
        auto kind = n.kind;
        ++value.nodes;
        value.max_depth = std::max(value.max_depth, depth);
        value.max_tokens_in_node = std::max(value.max_tokens_in_node, n.limit - n.first);
        if (kind == "air.binding" || kind == "lair.binding") {
            ++value.bindings;
            size_t body = 0;
            auto parent = doc.branch(id).parent;
            while (parent) {
                if (doc.nodes()[*parent].kind == "air.body" ||
                    doc.nodes()[*parent].kind == "lair.entry" ||
                    doc.nodes()[*parent].kind == "lair.block") {
                    ++body;
                    break;
                }
                parent = doc.branch(*parent).parent;
            }
            if (body)
                value.max_bindings_in_body = std::max(value.max_bindings_in_body, body);
        }
        if (kind == "call")
            ++value.calls;
        else if (kind == "binary" || kind == "conversion")
            ++value.primitives;
        if (kind == "lair.entry" || kind == "lair.block")
            ++value.blocks;
        if (kind == "air.body")
            ++value.bodies;
        if (kind == "air.function" || kind == "lair.function")
            ++value.declarations;
        if (kind == "error" || kind == "unparsed")
            ++value.errors;
        for (size_t child = id + 1; child < n.subtree_end; child = doc.nodes()[child].subtree_end)
            visit(child, depth + 1);
    }
    size_t bindings_in(size_t id) const {
        size_t count = 0;
        const auto& n = doc.nodes()[id];
        for (size_t i = id + 1; i < n.subtree_end; i = doc.nodes()[i].subtree_end) {
            auto k = doc.nodes()[i].kind;
            if (k == "air.binding" || k == "lair.binding")
                ++count;
        }
        return count;
    }
};
} // namespace
Metrics measure(const Snapshot& doc) {
    Metrics out;
    out.bytes = doc.text().size();
    out.tokens = doc.tokens().size();
    out.diagnostics = doc.input().diagnostics().size();
    for (size_t i = 0; i < doc.tokens().size(); ++i) {
        auto tag = doc.tokens()[i].tag;
        if (tag == Tag::Comment)
            ++out.comments;
        if (tag == Tag::Newline)
            ++out.newlines;
        if (!trivia(tag) && tag != Tag::Eof)
            ++out.significant;
    }
    // Walk explicit node ranges to reach each body's direct bindings, since
    // child skipping alone cannot count a body's depth without context.
    Walker walker{doc, out};
    if (!doc.nodes().empty())
        walker.visit(0, 0);
    out.nodes = walker.value.nodes;
    out.max_depth = walker.value.max_depth;
    out.max_tokens_in_node = walker.value.max_tokens_in_node;
    out.bindings = walker.value.bindings;
    out.blocks = walker.value.blocks;
    out.bodies = walker.value.bodies;
    out.declarations = walker.value.declarations;
    out.calls = walker.value.calls;
    out.primitives = walker.value.primitives;
    out.errors = walker.value.errors;
    for (size_t i = 0; i < doc.nodes().size(); ++i) {
        auto k = doc.nodes()[i].kind;
        if (k == "air.body" || k == "lair.entry" || k == "lair.block")
            out.max_bindings_in_body = std::max(out.max_bindings_in_body, walker.bindings_in(i));
        if (k == "cut" || k == "if" || k == "join" || k == "jump" || k == "trap" || k == "branch" ||
            k == "return")
            ++out.control_edges;
    }
    return out;
}
string metrics_json(const Snapshot& doc) {
    auto m = measure(doc);
    string out = "{\"bytes\":" + std::to_string(m.bytes);
    out += ",\"tokens\":" + std::to_string(m.tokens);
    out += ",\"significantTokens\":" + std::to_string(m.significant);
    out += ",\"comments\":" + std::to_string(m.comments);
    out += ",\"newlines\":" + std::to_string(m.newlines);
    out += ",\"nodes\":" + std::to_string(m.nodes);
    out += ",\"bindings\":" + std::to_string(m.bindings);
    out += ",\"declarations\":" + std::to_string(m.declarations);
    out += ",\"bodies\":" + std::to_string(m.bodies);
    out += ",\"blocks\":" + std::to_string(m.blocks);
    out += ",\"controlTerms\":" + std::to_string(m.control_edges);
    out += ",\"calls\":" + std::to_string(m.calls);
    out += ",\"primitives\":" + std::to_string(m.primitives);
    out += ",\"maxDepth\":" + std::to_string(m.max_depth);
    out += ",\"maxTokensInNode\":" + std::to_string(m.max_tokens_in_node);
    out += ",\"maxBindingsInBody\":" + std::to_string(m.max_bindings_in_body);
    out += ",\"diagnostics\":" + std::to_string(m.diagnostics);
    out += ",\"errorNodes\":" + std::to_string(m.errors);
    out += ",\"syntaxValid\":";
    out += doc.valid() ? "true" : "false";
    return out + "}\n";
}
} // namespace air4::syntax
