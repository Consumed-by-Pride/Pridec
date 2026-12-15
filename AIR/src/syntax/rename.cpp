#include "rename.hpp"
#include "lexer.hpp"
#include "names.hpp"
#include "parser.hpp"
#include <algorithm>
namespace air4::syntax {
namespace {
bool declaration_role(string_view role) {
    return role == "function-name" || role == "parameter-name" || role == "result-name" ||
           role == "consumer-name" || role == "join-name" || role == "block-name";
}
bool same_tree(const Snapshot& a, const Snapshot& b) {
    if (a.tokens().size() != b.tokens().size() || a.nodes().size() != b.nodes().size())
        return false;
    for (size_t i = 0; i < a.tokens().size(); ++i) {
        if (a.tokens()[i].tag != b.tokens()[i].tag)
            return false;
    }
    for (size_t i = 0; i < a.nodes().size(); ++i) {
        const auto& x = a.nodes()[i];
        const auto& y = b.nodes()[i];
        if (x.kind != y.kind || x.first != y.first || x.limit != y.limit ||
            x.subtree_end != y.subtree_end)
            return false;
    }
    return true;
}
// The replacement must be one lexical token with the same sigil kind and no
// surrounding trivia. No implicit sigil insertion or second token is allowed.
void check_spelling(Tag tag, string_view name) {
    if (name.empty() || name.size() > 1024)
        throw std::invalid_argument("replacement name must contain 1 to 1024 bytes");
    Source input(name);
    Lexer lexer(input);
    auto token = lexer.next();
    if (token.tag != tag)
        throw std::invalid_argument("replacement must be a single " + string(category(tag)) +
                                    " token");
    if (token.span.begin != 0 || token.span.end != name.size())
        throw std::invalid_argument("replacement contains extra characters or trivia");
    if (lexer.next().tag != Tag::Eof)
        throw std::invalid_argument("replacement must be exactly one token");
    if (input.failed())
        throw std::invalid_argument("replacement is not lexically valid");
}
struct Target {
    size_t declaration;
    vector<size_t> tokens;
};
Target find_target(const Snapshot& doc, const Names& names, size_t byte) {
    if (!doc.valid())
        throw std::invalid_argument("rename requires valid syntax");
    auto token = doc.locate(byte);
    auto role = doc.leaf(token).role;
    auto declaration = names.definition(token);
    if (!declaration) {
        if (declaration_role(role))
            throw std::invalid_argument("this declaration is ambiguous; resolve duplicates first");
        if (role.empty())
            throw std::invalid_argument("rename target is not a bound name");
        throw std::invalid_argument("rename target is not a declaration or bound use");
    }
    if (!declaration_role(doc.leaf(declaration->token).role))
        throw std::logic_error("bound non-declaration in name index");
    vector<size_t> tokens{declaration->token};
    for (auto ref : declaration->references)
        tokens.push_back(ref);
    std::ranges::sort(tokens);
    if (std::ranges::adjacent_find(tokens) != tokens.end())
        throw std::logic_error("duplicate rename token");
    return {declaration->token, std::move(tokens)};
}
// Renaming must not change which declarations exist or which declaration any
// use resolves to. Compare the complete name index, not just spelling counts.
void verify_index(const Snapshot& old, const Snapshot& changed, const Target& target,
                  string_view replacement) {
    if (!changed.valid())
        throw std::invalid_argument("renamed file no longer parses");
    if (!same_tree(old, changed))
        throw std::invalid_argument("renaming changed syntax structure");
    Names before(old), after(changed);
    auto& old_decls = before.declarations_list();
    auto& new_decls = after.declarations_list();
    if (old_decls.size() != new_decls.size())
        throw std::invalid_argument("renaming changes the number of declarations");
    if (before.unresolved_list() != after.unresolved_list())
        throw std::invalid_argument(
            "renaming creates an ambiguous name or changes an existing use");
    for (size_t i = 0; i < old_decls.size(); ++i) {
        auto x = old_decls[i].token, y = new_decls[i].token;
        if (x != y)
            throw std::invalid_argument("renaming changes declaration order");
        if (old.leaf(x).role != changed.leaf(y).role)
            throw std::logic_error("declaration role changed");
        if (old_decls[i].references != new_decls[i].references)
            throw std::invalid_argument("renaming changes bound references of " +
                                        string(old.lexeme(x)));
        if (x == target.declaration) {
            if (changed.lexeme(y) != replacement)
                throw std::logic_error("renamed declaration has wrong spelling");
        } else if (old.lexeme(x) != changed.lexeme(y)) {
            throw std::invalid_argument("renaming alters another declaration's spelling");
        }
    }
}
} // namespace
string rename_symbol(const Snapshot& doc, size_t byte, string_view replacement) {
    Names names(doc);
    auto target = find_target(doc, names, byte);
    auto declaration = doc.tokens()[target.declaration];
    check_spelling(declaration.tag, replacement);
    auto old_name = doc.lexeme(target.declaration);
    if (old_name == replacement)
        throw std::invalid_argument("replacement is identical to the current name");
    string changed;
    size_t length = doc.text().size();
    for (auto token : target.tokens) {
        auto& span = doc.tokens()[token].span;
        if (span.size() > length)
            throw std::logic_error("rename token exceeds text");
        length -= span.size();
        if (replacement.size() > 32 * 1024 * 1024 - length)
            throw std::invalid_argument("renamed file exceeds 32 MiB");
        length += replacement.size();
    }
    changed.reserve(length);
    size_t cursor = 0;
    for (auto token : target.tokens) {
        auto& span = doc.tokens()[token].span;
        changed.append(doc.text().substr(cursor, span.begin - cursor));
        changed.append(replacement);
        cursor = span.end;
    }
    changed.append(doc.text().substr(cursor));
    auto reparsed = Snapshot::parse(string(changed));
    verify_index(doc, *reparsed, target, replacement);
    string out = "{\"name\":" + json_string(old_name);
    out += ",\"replacement\":" + json_string(replacement);
    out += ",\"declaration\":" + range_json(declaration.span);
    out += ",\"tokens\":[";
    for (size_t i = 0; i < target.tokens.size(); ++i) {
        if (i)
            out += ',';
        out += std::to_string(target.tokens[i]);
    }
    out += "],\"edits\":[";
    for (size_t i = 0; i < target.tokens.size(); ++i) {
        if (i)
            out += ',';
        out += "{\"range\":" + range_json(doc.tokens()[target.tokens[i]].span) +
               ",\"text\":" + json_string(replacement) + "}";
    }
    out += "],\"text\":" + json_string(changed) + "}\n";
    return out;
}
} // namespace air4::syntax
