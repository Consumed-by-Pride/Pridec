#pragma once
#include "automaton.hpp"
namespace air4::syntax::spec {
struct Production {
    Id lhs;
    vector<Id> rhs;
};
struct Variable {
    string name;
    vector<Id> alternatives;
    std::set<Id> first;
    bool nullable = false;
};
class Rules {
    const Alphabet& alphabet;
    const Book& book;
    std::map<string_view, Id> names;
    vector<Variable> variables;
    vector<Production> productions;
    Id fresh(string name);
    Id symbol(Id expr, string_view parent);
    vector<Id> sequence(Id expr, string_view parent);
    void define(Id lhs, Id expr, string_view parent);
    void add(Id lhs, vector<Id> rhs);
    void first_sets();

  public:
    Rules(const Alphabet& alphabet, const Book& source);
    bool terminal(Id id) const { return id < alphabet.size(); }
    const Variable& variable(Id id) const { return variables.at(id - alphabet.size()); }
    const Production& operator[](Id i) const { return productions.at(i); }
    size_t size() const { return productions.size(); }
    size_t symbols() const { return alphabet.size() + variables.size(); }
    string label(Id symbol) const;
    string format(Id production, Id dot = absent) const;
    std::set<Id> starts(std::span<const Id> sequence, Id fallback) const;
};
struct Item {
    Id production, dot, lookahead;
    auto operator<=>(const Item&) const = default;
};
enum class ActionKind { Shift, Reduce, Accept };
struct Action {
    ActionKind kind;
    Id target;
    bool operator==(const Action&) const = default;
};
struct Row {
    std::map<Id, Action> actions;
    std::map<Id, Id> jumps;
};
class Table {
    using Kernel = std::set<Item>;
    vector<Row> rows;
    vector<Kernel> kernels;
    Kernel closure(const Kernel& kernel) const;
    void install(Id state, Id token, Action action);
    void construct();
    string action_label(Action action) const;

  public:
    const Alphabet& alphabet;
    Rules rules;
    Table(const Alphabet& lexicon, const Book& book);
    const Row& operator[](Id state) const { return rows.at(state); }
    size_t size() const { return rows.size(); }
    string inspect(Id state) const;
};
const Table& table(bool low);
} // namespace air4::syntax::spec
