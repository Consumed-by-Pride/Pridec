#include "equiv.hpp"
namespace air4::syntax {
namespace {
// Significant-token ordinal before each token: trivia boundaries may move,
// significant positions may not.
vector<size_t> ordinals(const vector<Token>& tokens) {
    vector<size_t> result(tokens.size() + 1, 0);
    for (size_t i = 0; i < tokens.size(); ++i)
        result[i + 1] = result[i] + (trivia(tokens[i].tag) ? 0 : 1);
    return result;
}
} // namespace
void check_equivalent(const Snapshot& doc, string_view candidate) {
    auto parsed = Snapshot::parse(string(candidate));
    if (!parsed->valid())
        throw std::logic_error("rewritten text no longer parses");
    auto before = ordinals(doc.tokens());
    auto after = ordinals(parsed->tokens());
    if (before.back() != after.back())
        throw std::logic_error("rewritten text changed the significant token count");
    size_t b = 0;
    for (size_t n = 0; n + 1 < before.size(); ++n) {
        if (trivia(doc.tokens()[n].tag))
            continue;
        while (trivia(parsed->tokens()[b].tag))
            ++b;
        const auto& x = doc.tokens()[n];
        const auto& y = parsed->tokens()[b];
        if (x.tag != y.tag || doc.lexeme(n) != parsed->lexeme(b))
            throw std::logic_error("rewritten text changed significant token " +
                                   std::to_string(before[n]));
        ++b;
    }
    const auto& old_nodes = doc.nodes();
    const auto& new_nodes = parsed->nodes();
    if (old_nodes.size() != new_nodes.size())
        throw std::logic_error("rewritten text changed the node count");
    for (size_t i = 0; i < old_nodes.size(); ++i) {
        const auto& x = old_nodes[i];
        const auto& y = new_nodes[i];
        if (x.kind != y.kind)
            throw std::logic_error("rewritten text changed node kind " + string(x.kind));
        if (before[x.first] != after[y.first] || before[x.limit] != after[y.limit])
            throw std::logic_error("rewritten text changed the token span of " + string(x.kind));
        if (doc.branch(i).field != parsed->branch(i).field)
            throw std::logic_error("rewritten text changed the field of " + string(x.kind));
        if (doc.branch(i).parent != parsed->branch(i).parent)
            throw std::logic_error("rewritten text changed the parent of " + string(x.kind));
    }
    // Significant-token ordinals map either token stream onto the other, so
    // a role attached to position k must match the role at position k.
    vector<size_t> before_token(before.back(), 0), after_token(after.back(), 0);
    for (size_t i = 0; i < doc.tokens().size(); ++i)
        if (!trivia(doc.tokens()[i].tag))
            before_token[before[i]] = i;
    for (size_t i = 0; i < parsed->tokens().size(); ++i)
        if (!trivia(parsed->tokens()[i].tag))
            after_token[after[i]] = i;
    for (size_t k = 0; k < before_token.size(); ++k) {
        auto old_index = before_token[k], new_index = after_token[k];
        if (doc.leaf(old_index).role != parsed->leaf(new_index).role)
            throw std::logic_error("rewritten text changed the role of token " +
                                   std::to_string(k));
        auto old_partner = doc.leaf(old_index).partner;
        auto new_partner = parsed->leaf(new_index).partner;
        if (old_partner.has_value() != new_partner.has_value() ||
            (old_partner && before[*old_partner] != after[*new_partner]))
            throw std::logic_error("rewritten text changed a delimiter pair at token " +
                                   std::to_string(k));
    }
}
} // namespace air4::syntax
