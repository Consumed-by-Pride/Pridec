#include "summary.hpp"
namespace air4::syntax {
namespace {
// A source-order projection of recovered syntax. Values are printed as their
// source spellings; no name resolution, typing or control-flow claim is made.
// Parse names come from validated node fields so rewrites keep the same JSON.
struct Project {
    const Snapshot& doc;
    size_t number = 0;
    std::optional<size_t> first_token(size_t node, string_view role) const {
        auto& n = doc.nodes()[node];
        size_t cursor = n.first;
        for (size_t child = node + 1; child < n.subtree_end;
             child = doc.nodes()[child].subtree_end) {
            const auto& c = doc.nodes()[child];
            for (size_t t = cursor; t < c.first; ++t)
                if (doc.leaf(t).role == role)
                    return t;
            cursor = c.limit;
        }
        for (size_t t = cursor; t < n.limit; ++t)
            if (doc.leaf(t).role == role)
                return t;
        return {};
    }
    std::optional<size_t> token_word(size_t child, string_view role) const {
        auto t = first_token(child, role);
        if (t)
            return t;
        // The token may belong to a direct child production, e.g. the type
        // node inside a parameter. Search only direct children's own tokens.
        for (size_t g = child + 1; g < doc.nodes()[child].subtree_end;
             g = doc.nodes()[g].subtree_end) {
            auto inner = first_token(g, role);
            if (inner)
                return inner;
        }
        return {};
    }
    string token_json(std::optional<size_t> t) const {
        return t ? json_string(doc.lexeme(*t)) : string("null");
    }
    string node_json(size_t node, string_view kind, string extra) const {
        return "{\"kind\":" + json_string(kind) + ",\"node\":" + std::to_string(node) +
               ",\"range\":" + range_json(doc.extent(node)) + extra + "}";
    }
    string params(size_t owner) const {
        string out = "[";
        auto params_node = doc.child(owner, "parameters");
        if (!params_node)
            return "[]";
        bool first = true;
        auto limit = doc.nodes()[*params_node].subtree_end;
        for (size_t p = *params_node + 1; p < limit; p = doc.nodes()[p].subtree_end) {
            if (doc.nodes()[p].kind != "parameter")
                continue;
            if (!first)
                out += ',';
            first = false;
            out += "{\"name\":" + token_json(token_word(p, "parameter-name"));
            out += ",\"type\":" + token_json(token_word(p, "width"));
            out += ",\"node\":" + std::to_string(p) + "}";
        }
        return out + "]";
    }
    string binding(size_t node) const {
        auto op = doc.child(node, "operation");
        string kind = "bind", operation = "null", arity = "0";
        if (op) {
            operation = json_string(doc.nodes()[*op].kind);
            if (doc.nodes()[*op].kind == "call") {
                kind = "call";
                if (auto args = doc.child(*op, "arguments")) {
                    size_t count = 0;
                    for (size_t a = *args + 1; a < doc.nodes()[*args].subtree_end;
                         a = doc.nodes()[a].subtree_end)
                        ++count;
                    arity = std::to_string(count);
                }
            } else {
                kind = "primitive";
                arity = "2";
            }
        }
        string extra = ",\"name\":" + token_json(token_word(node, "result-name"));
        extra += ",\"operation\":" + operation + ",\"arity\":" + arity;
        if (doc.low()) {
            auto type = doc.child(node, "instruction-type");
            extra +=
                ",\"type\":" +
                token_json(type ? std::optional<size_t>(doc.nodes()[*type].first) : std::nullopt);
        }
        return node_json(node, kind, extra);
    }
    string value(size_t node, string_view field) const {
        auto child = doc.child(node, field);
        if (!child)
            return "null";
        return token_json(doc.nodes()[*child].first < doc.nodes()[*child].limit
                              ? std::optional<size_t>(doc.nodes()[*child].first)
                              : std::nullopt);
    }
    string destination(size_t node, string_view field) const { return value(node, field); }
    string edge_target(size_t node, string_view slot) const {
        auto true_slot = doc.child(node, slot);
        if (!true_slot)
            return "null";
        return destination(*true_slot, "edge");
    }
    string terminator(size_t node) const {
        const auto& n = doc.nodes()[node];
        string extra;
        auto kind = n.kind;
        if (kind == "cut") {
            extra = ",\"value\":" + value(node, "value");
            extra += ",\"target\":" + value(node, "destination");
        } else if (kind == "if") {
            extra = ",\"condition\":" + value(node, "condition");
            auto then_body = doc.child(node, "then");
            auto else_body = doc.child(node, "else");
            extra += ",\"then\":" + body(then_body.value_or(node));
            extra += ",\"else\":" + body(else_body.value_or(node));
        } else if (kind == "join") {
            extra = ",\"label\":" + token_json(token_word(node, "join-name"));
            extra += ",\"parameters\":" + params(node);
            extra += ",\"continuation\":" + body(doc.child(node, "continuation").value_or(node));
            extra += ",\"initial\":" + body(doc.child(node, "initial").value_or(node));
        } else if (kind == "jump") {
            extra = ",\"target\":" + edge_target(node, "edge");
        } else if (kind == "branch") {
            extra = ",\"condition\":" + value(node, "condition");
            extra += ",\"true\":" + edge_target(node, "true-edge");
            extra += ",\"false\":" + edge_target(node, "false-edge");
        } else if (kind == "return")
            extra = ",\"value\":" + value(node, "value");
        return node_json(node, kind, extra);
    }
    string commands(size_t node) const {
        string out = "[";
        bool first = true;
        auto& n = doc.nodes()[node];
        for (size_t i = node + 1; i < n.subtree_end; i = doc.nodes()[i].subtree_end) {
            auto& child = doc.nodes()[i];
            string item;
            if (child.kind == "air.binding" || child.kind == "lair.binding")
                item = binding(i);
            else if (doc.branch(i).field == "terminator")
                item = terminator(i);
            if (item.empty())
                continue;
            if (!first)
                out += ',';
            first = false;
            out += item;
        }
        return out + "]";
    }
    string block(size_t node) const {
        string extra = ",\"label\":" + token_json(token_word(node, "block-name"));
        extra += ",\"parameters\":" + params(node);
        extra += ",\"statements\":" + commands(node);
        return node_json(node, doc.nodes()[node].kind, extra);
    }
    string body(size_t node) const {
        string out =
            "{\"node\":" + std::to_string(node) + ",\"range\":" + range_json(doc.extent(node));
        if (doc.nodes()[node].kind == "lair.cfg") {
            out += ",\"blocks\":[";
            bool first = true;
            for (size_t b = node + 1; b < doc.nodes()[node].subtree_end;
                 b = doc.nodes()[b].subtree_end) {
                auto k = doc.nodes()[b].kind;
                if (k != "lair.entry" && k != "lair.block")
                    continue;
                if (!first)
                    out += ',';
                first = false;
                out += block(b);
            }
            return out + "]}";
        }
        return out + ",\"statements\":" + commands(node) + "}";
    }
    string run() const {
        string out = "{\"syntaxValid\":";
        out += doc.valid() ? "true" : "false";
        out += ",\"language\":" + json_string(doc.low() ? "lair" : "air");
        out += ",\"functions\":[";
        bool any = false;
        auto& nodes = doc.nodes();
        for (size_t i = 1; i < nodes.size(); ++i) {
            auto k = nodes[i].kind;
            if (k != "air.function" && k != "lair.function")
                continue;
            if (any)
                out += ',';
            any = true;
            auto sig = doc.child(i, "signature");
            auto content = doc.child(i, "body");
            string result = (sig && doc.child(*sig, "result-type"))
                                ? std::to_string(doc.nodes()[*doc.child(*sig, "result-type")].first)
                                : string();
            string extra = ",\"name\":" + token_json(token_word(i, "function-name"));
            extra += ",\"parameters\":" + (sig ? params(*sig) : string("[]"));
            extra +=
                ",\"result\":" + (result.empty() ? string("null") : token_json(std::stoul(result)));
            extra += ",\"body\":" + (content ? body(*content) : string("null"));
            out += node_json(i, k, extra);
        }
        return out + "]}";
    }
};
} // namespace
string summarize(const Snapshot& doc) { return Project{doc}.run() + "\n"; }
} // namespace air4::syntax
