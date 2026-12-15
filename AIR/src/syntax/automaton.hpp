#pragma once
#include "ebnf.hpp"
#include <array>
#include <span>
namespace air4::syntax::spec {
// Terminal IDs are shared by both dialects. Nonterminals begin after the
// alphabet. Exact strings and named token classes have distinct namespaces.
struct Terminal {
    string_view name;
    bool literal;
    string example;
};
class Alphabet {
    std::map<string_view, Id> literals, classes;
    vector<Terminal> terminals;
    void include(const Book& book, Id expr);
    Id add(string_view name, bool literal, string_view example);

  public:
    Alphabet();
    Id literal(string_view text) const;
    Id category(string_view text) const;
    const Terminal& operator[](Id i) const { return terminals.at(i); }
    size_t size() const { return terminals.size(); }
    string label(Id terminal) const;
};
struct State {
    std::array<Id, 256> edges;
    Id accept = absent;
    State() { edges.fill(absent); }
};
class Machine {
    vector<State> states;
    void minimize();

  public:
    explicit Machine(const Alphabet& alphabet);
    const State& operator[](Id i) const { return states.at(i); }
    size_t size() const { return states.size(); }
};
struct Lexicon {
    Alphabet alphabet;
    Machine machine;
    Lexicon() : machine(alphabet) {}
};
const Lexicon& lexicon();
} // namespace air4::syntax::spec
