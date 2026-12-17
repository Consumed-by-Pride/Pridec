#pragma once
#include "source.hpp"

namespace air4::syntax {
// A flat, preorder concrete syntax tree. Children and token ranges use half-open
// intervals; a whole subtree can be skipped without recursively visiting it.
struct Node {
    string_view kind;
    size_t first;
    size_t limit;
    size_t subtree_end;
};

class Trace {
    friend class Reparse;
    friend class Snapshot;
    vector<Node> nodes;
    vector<size_t> active;

  public:
    size_t open(string_view kind, size_t first);
    void close(size_t index, size_t limit);
    const vector<Node>& all() const { return nodes; }
};

class Index;
// Borrowed views: callers retain the source and token storage through printing.
string dump_tokens(const Source& source, const vector<Token>& tokens);
string dump_tree(const Source& source, const vector<Token>& tokens, const Trace& trace,
                 bool recover = false, const Index* existing = nullptr);
string dump_diagnostics(const Source& source);
} // namespace air4::syntax
