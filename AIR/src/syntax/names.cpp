#include "names.hpp"

namespace air4::syntax {
namespace {
bool definition_role(string_view role) {
    return role == "function-name" || role == "parameter-name" || role == "result-name" ||
           role == "consumer-name" || role == "join-name" || role == "block-name";
}
bool reference_role(string_view role) {
    return role == "value-use" || role == "callee" || role == "consumer-use" ||
           role == "edge-target";
}
} // namespace

Names::Names(const Snapshot& document) : doc(document) {
    // Two passes permit forward calls and block edges. Global functions are
    // indexed separately from the module, which is not a callable name.
    for (size_t i = 0; i < doc.tokens().size(); ++i) {
        if (definition_role(doc.leaf(i).role))
            declare(i);
    }
    for (size_t i = 0; i < doc.tokens().size(); ++i) {
        if (reference_role(doc.leaf(i).role))
            use(i);
    }
}

Names::Key Names::key(size_t token) const {
    auto f = doc.tokens()[token].tag == Tag::Global ? 0 : doc.function_at(token).value_or(0);
    // The sigil is part of the key. %f, ^f and @f never collide.
    return {f, doc.lexeme(token)};
}

std::optional<size_t> Names::arity(size_t owner) const {
    auto params = doc.child(owner, "parameters");
    if (!params)
        return {};
    size_t count = 0;
    const auto& nodes = doc.nodes();
    for (size_t i = *params + 1; i < nodes[*params].subtree_end; i = nodes[i].subtree_end) {
        if (nodes[i].kind != "parameter" || !doc.child(i, "type"))
            return {};
        ++count;
    }
    return count;
}

void Names::declare(size_t token) {
    const auto& nodes = doc.nodes();
    auto function = doc.function_at(token);
    if (!function)
        return;
    auto leaf = doc.leaf(token);
    auto owner = leaf.owner;
    Declaration d{token, owner, function, function, {}, 0, {}};
    if (leaf.role == "function-name") {
        d.construct = *function;
        d.scope.reset();
        d.arity = arity(owner);
    } else if (leaf.role == "consumer-name") {
        d.arity = 1;
    } else if (leaf.role == "result-name") {
        d.available = nodes[owner].limit;
        // A failed binding may end just before the missing operand, not at
        // a completed instruction. Its result must not complete its own RHS.
        if (doc.tokens()[d.available - 1].tag != Tag::Semicolon)
            return;
        if (!doc.low())
            d.scope = doc.ancestor(owner, "air.body");
    } else if (leaf.role == "join-name") {
        // The join itself is recursive in both arms, unlike its arguments.
        d.scope = owner;
        d.arity = arity(owner);
    } else if (leaf.role == "block-name") {
        if (nodes[owner].kind == "lair.entry")
            d.arity = 0;
        else
            d.arity = arity(owner);
    } else if (leaf.role == "parameter-name") {
        auto params = doc.branch(owner).parent;
        if (!params)
            return;
        auto container = doc.branch(*params).parent;
        if (!container)
            return;
        d.available = nodes[*params].limit;
        if (nodes[*container].kind == "join") {
            auto continuation = doc.child(*container, "continuation");
            if (!continuation)
                return;
            d.scope = *continuation;
        }
    }
    auto id = declarations.size();
    by_spelling[key(token)].push_back(id);
    by_token.emplace(token, id);
    declarations.push_back(std::move(d));
}

bool Names::in_scope(size_t node, size_t token) const {
    const auto& n = doc.nodes()[node];
    if (token < n.first)
        return false;
    if (token < n.limit)
        return true;
    if (doc.valid())
        return false;
    // A body ending at the insertion point may be missing its closing
    // brace. Permit its trailing trivia, but never cross another token.
    if (doc.tokens()[n.limit - 1].tag == Tag::RightBrace)
        return false;
    for (size_t i = n.limit; i < token; ++i) {
        if (!trivia(doc.tokens()[i].tag))
            return false;
    }
    return true;
}

bool Names::visible(const Declaration& d, size_t token) const {
    if (!d.scope)
        return true;
    if (!in_scope(*d.scope, token))
        return false;
    if (!doc.low())
        return d.available <= token;
    // Across LAIR blocks text order is NOT dominance. Only exclude later
    // definitions in the same block. The verifier decides graph availability.
    if (d.available <= token)
        return true;
    auto local = doc.ancestor(d.construct, "lair.block");
    if (!local)
        local = doc.ancestor(d.construct, "lair.entry");
    return local && !in_scope(*local, token);
}

bool Names::eligible(const Declaration& d, Role role, size_t token) const {
    auto name = doc.leaf(d.token).role;
    switch (role) {
    case Role::Callee:
        return name == "function-name";
    case Role::Operand:
        if (name != "parameter-name" && name != "result-name")
            return false;
        break;
    case Role::Receiver:
        if (name != "consumer-name" && name != "join-name")
            return false;
        if (d.arity && *d.arity != 1)
            return false;
        break;
    case Role::JumpTarget:
        if (name != "join-name")
            return false;
        break;
    case Role::EdgeTarget:
        if (name != "block-name" || doc.lexeme(d.token) == "^entry")
            return false;
        break;
    default:
        return false;
    }
    return visible(d, token);
}

void Names::use(size_t token) {
    auto found = by_spelling.find(key(token));
    if (found == by_spelling.end() || found->second.size() != 1) {
        unresolved.push_back(token);
        return;
    }
    size_t id = found->second.front();
    auto& d = declarations[id];
    if (!visible(d, token)) {
        unresolved.push_back(token);
        return;
    }
    by_token.emplace(token, id);
    d.references.push_back(token);
}

const Declaration* Names::definition(size_t token) const {
    auto found = by_token.find(token);
    return found == by_token.end() ? nullptr : &declarations[found->second];
}

vector<size_t> Names::candidates(Role role, size_t token, string_view prefix, size_t max) const {
    vector<size_t> result;
    for (const auto& d : declarations) {
        if (result.size() == max)
            break;
        if (!doc.lexeme(d.token).starts_with(prefix))
            continue;
        if (eligible(d, role, token))
            result.push_back(d.token);
    }
    return result;
}

string Names::outline() const {
    string output = "{\"declarations\":[";
    for (const auto& d : declarations) {
        if (&d != &declarations.front())
            output += ',';
        output += "{\"token\":" + std::to_string(d.token);
        output += ",\"name\":" + json_string(doc.lexeme(d.token));
        output += ",\"role\":" + json_string(doc.leaf(d.token).role);
        output += ",\"range\":" + range_json(doc.tokens()[d.token].span);
        output += ",\"construct\":" + std::to_string(d.construct);
        output += ",\"function\":" + std::to_string(*d.function);
        if (d.scope)
            output += ",\"scope\":" + std::to_string(*d.scope);
        if (d.arity)
            output += ",\"arity\":" + std::to_string(*d.arity);
        if (by_spelling.at(key(d.token)).size() > 1)
            output += ",\"duplicate\":true";
        output += ",\"uses\":[";
        for (auto ref : d.references) {
            if (ref != d.references.front())
                output += ',';
            output += std::to_string(ref);
        }
        output += "]}";
    }
    output += "],\"unresolved\":[";
    for (size_t i = 0; i < unresolved.size(); ++i) {
        if (i)
            output += ',';
        output += std::to_string(unresolved[i]);
    }
    return output + "]}";
}
} // namespace air4::syntax
