#pragma once
#include "stream.hpp"
namespace air4::syntax::spec {
// A proof of reachability consists of a finite derivation of every child
// plus a path of enclosing productions from the augmented start symbol.
class Witnesses {
    const Table& grammar;
    struct Path {
        Id cost = absent, rule = absent, slot = absent;
    };
    vector<Path> shortest, context;
    void derive();
    void enclose();
    void append(vector<Id>& out, Id symbol) const;
    vector<Id> terminals(Id production) const;
    string spell(std::span<const Id> tokens) const;

  public:
    explicit Witnesses(const Table& table);
    string example(Id production) const;
    string catalogue() const;
};
string grammar_report(string_view dialect, string_view option);
} // namespace air4::syntax::spec
