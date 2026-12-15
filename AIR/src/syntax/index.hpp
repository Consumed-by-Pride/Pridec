#pragma once
#include "tree.hpp"

namespace air4::syntax {
// Navigation is optional. No per-token parent pointers on the compile path.
struct TokenInfo {
    size_t owner = 0;
    std::optional<size_t> partner;
    string_view role;
};
struct NodeInfo {
    std::optional<size_t> parent;
    string_view field;
};
class Index {
    vector<TokenInfo> leaves;
    vector<NodeInfo> branches;
    void delimiters(const vector<Token>& tokens, bool damaged);
    void parents(const vector<Node>& nodes);

  public:
    Index(const vector<Token>& tokens, const Trace& trace, bool damaged = false);
    const TokenInfo& token(size_t i) const { return leaves.at(i); }
    const NodeInfo& node(size_t i) const { return branches.at(i); }
};
} // namespace air4::syntax
