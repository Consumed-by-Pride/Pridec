#include "names.hpp"

namespace air4::syntax {
namespace {
// A cursor can be in a list whose last argument or closer doesn't exist
// yet. Inspect the token prefix, not the range of a successful arguments
// node. Never search past an earlier statement to invent a call site.
struct ArgumentSite {
    size_t target;
    size_t opener;
    size_t argument;
};

std::optional<size_t> previous(const Snapshot& doc, size_t before) {
    while (before) {
        --before;
        if (!trivia(doc.tokens()[before].tag))
            return before;
    }
    return {};
}

bool target_position(const Snapshot& doc, size_t token) {
    const auto& list = doc.tokens();
    auto before = previous(doc, token);
    if (!before)
        return false;
    if (list[token].tag == Tag::Global)
        return list[*before].tag == Tag::Call;
    if (list[token].tag != Tag::Destination)
        return false;
    if (list[*before].tag == Tag::Jump)
        return true;
    if (!doc.low() || list[*before].tag != Tag::Comma)
        return false;
    // A destination after a comma is an edge only on a br terminator.
    while (auto earlier = previous(doc, *before)) {
        switch (list[*earlier].tag) {
        case Tag::Branch:
            return true;
        case Tag::LeftBrace:
        case Tag::RightBrace:
        case Tag::Semicolon:
        case Tag::Colon:
            return false;
        default:
            before = earlier;
        }
    }
    return false;
}

std::optional<ArgumentSite> argument_site(const Snapshot& doc, size_t before) {
    const auto& list = doc.tokens();
    size_t active = 0;
    while (auto token = previous(doc, before)) {
        switch (list[*token].tag) {
        case Tag::LeftParen: {
            auto name = previous(doc, *token);
            if (!name || !target_position(doc, *name))
                return {};
            return ArgumentSite{*name, *token, active};
        }
        case Tag::Comma:
            ++active;
            break;
        case Tag::Colon:
            if (doc.low())
                return {};
            break;
        case Tag::Local:
        case Tag::Integer:
        case Tag::Type:
        case Tag::Word:
        case Tag::Bad:
            break;
        default:
            return {};
        }
        before = *token;
    }
    return {};
}

std::optional<size_t> signature_node(const Snapshot& doc, const Declaration& decl) {
    auto role = doc.leaf(decl.token).role;
    if (role == "function-name")
        return doc.child(decl.construct, "signature");
    if (role == "join-name" || role == "block-name")
        return decl.construct;
    return {};
}

struct ParameterSite {
    size_t token;
    size_t width;
};

std::optional<ParameterSite> parameter_site(const Snapshot& doc, size_t node) {
    auto type = doc.child(node, "type");
    if (!type)
        return {};
    auto name = doc.nodes()[node].first;
    auto token = doc.nodes()[*type].first;
    if (doc.tokens()[name].tag != Tag::Local || doc.tokens()[token].tag != Tag::Type)
        return {};
    return ParameterSite{name, token};
}

string parameter_json(const Snapshot& doc, ParameterSite parameter, bool active) {
    string result = "{\"name\":" + json_string(doc.lexeme(parameter.token));
    result += ",\"type\":" + json_string(doc.lexeme(parameter.width));
    result += ",\"active\":";
    result += active ? "true" : "false";
    result += ",\"range\":" + range_json({doc.tokens()[parameter.token].span.begin,
                                          doc.tokens()[parameter.width].span.end});
    return result + "}";
}
} // namespace

string signature_help(const Snapshot& doc, const Names& names, size_t before) {
    auto site = argument_site(doc, before);
    if (!site)
        return "null";
    auto declaration = names.definition(site->target);
    if (!declaration || !declaration->arity)
        return "null";
    auto node = signature_node(doc, *declaration);
    if (!node)
        return "null";
    auto params = doc.child(*node, "parameters");
    if (!params)
        return "null";
    string result = "{\"name\":" + json_string(doc.lexeme(site->target));
    result += ",\"opener\":" + std::to_string(site->opener);
    result += ",\"declaration\":" + std::to_string(declaration->token);
    result += ",\"argument\":" + std::to_string(site->argument);
    result += ",\"arity\":" + std::to_string(*declaration->arity);
    if (auto type = doc.child(*node, "result-type")) {
        auto token = doc.nodes()[*type].first;
        result += ",\"result\":" + json_string(doc.lexeme(token));
    }
    result += ",\"parameters\":[";
    size_t ordinal = 0;
    auto& nodes = doc.nodes();
    for (size_t child = *params + 1; child < nodes[*params].subtree_end;
         child = nodes[child].subtree_end) {
        auto parameter = parameter_site(doc, child);
        if (!parameter)
            return "null";
        if (ordinal)
            result += ',';
        result += parameter_json(doc, *parameter, ordinal == site->argument);
        ++ordinal;
    }
    return result + "]}";
}
} // namespace air4::syntax
