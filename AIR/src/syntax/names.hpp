#pragma once
#include "predict.hpp"
#include <map>

namespace air4::syntax {
// This is a spelling index over the recovered syntax tree, not the IR
// verifier. Keep duplicate binders visible: navigation must not silently
// pick a definition for malformed input.
struct Declaration {
    size_t token;
    size_t construct;
    std::optional<size_t> function;
    std::optional<size_t> scope;
    std::optional<size_t> arity;
    size_t available;
    vector<size_t> references;
};

class Names {
    const Snapshot& doc;
    vector<Declaration> declarations;
    using Key = std::pair<size_t, string_view>;
    std::map<Key, vector<size_t>> by_spelling;
    std::map<size_t, size_t> by_token;
    vector<size_t> unresolved;
    Key key(size_t token) const;
    std::optional<size_t> arity(size_t owner) const;
    void declare(size_t token);
    void use(size_t token);
    bool visible(const Declaration& d, size_t token) const;
    bool eligible(const Declaration& d, Role role, size_t token) const;
    bool in_scope(size_t node, size_t token) const;

  public:
    explicit Names(const Snapshot& doc);
    const Declaration* definition(size_t token) const;
    const vector<Declaration>& declarations_list() const { return declarations; }
    const vector<size_t>& unresolved_list() const { return unresolved; }
    vector<size_t> candidates(Role role, size_t token, string_view prefix, size_t max) const;
    string outline() const;
};

string signature_help(const Snapshot& doc, const Names& names, size_t before);
string lookup(const Snapshot& doc, size_t offset);
string structure(const Snapshot& doc);
} // namespace air4::syntax
