#pragma once
#include "document.hpp"
#include <array>
#include <bitset>

namespace air4::syntax {
// A predictive cursor accepts incomplete token prefixes without running
// recovery or building speculative IR. Named terminals with the same token
// class may have different uses (e.g. binding a destination vs jumping to it).
enum class Role {
    Plain,
    Module,
    Function,
    Parameter,
    Consumer,
    Join,
    Result,
    Entry,
    Block,
    Callee,
    Operand,
    Receiver,
    JumpTarget,
    EdgeTarget,
    Decimal,
    Extern,
    Storage
};
struct Expectation {
    Tag tag;
    Role role;
    bool matches(Tag tag, string_view word) const;
    string_view literal() const;
    string_view label() const;
};

// These nonterminals are continuations, not AST node kinds. Factoring
// optional lists and declaration tails allows one-token prefix prediction.
enum class RuleId {
    File,
    Envelope,
    AirFunctions,
    LairFunctions,
    Visibility,
    Signature,
    Params,
    MaybeParam,
    Param,
    MoreParams,
    Primitive,
    Conversion,
    AirBody,
    AirCommand,
    AirOperation,
    AirValue,
    AirArguments,
    AirFirst,
    AirMore,
    LairBody,
    LairBlocks,
    LairCommand,
    LairOperation,
    LairValue,
    LairArguments,
    LairFirst,
    LairMore,
    // C4/C13: `addr %p, %i, 8` and `select %c, %a, %b` take a third operand.
    // Arity cannot be predicted from `Primitive` (all operators share it), so
    // both spellings factor the tail and `select` sits outside `Primitive`.
    LairScale,
    Edge,
    // Rung 28: declaration tails factor visibility from the keyword that
    // follows it (`pub def` vs `pub global` needs one token past `pub`),
    // asm bindings take several result names, parameters take a trailing
    // `...`, and a global initializer is a literal in both languages.
    AirDeclBody,
    ExternDeclBody,
    LairDeclBody,
    LairExternDeclBody,
    GInit,
    LairGInit,
    ParamTail,
    LetNames,
    MoreNames,
    Count
};

struct Symbol {
    RuleId rule;
    Expectation terminal;
    Symbol(RuleId id) : rule(id), terminal{Tag::Bad, Role::Plain} {}
    Symbol(Tag tag, Role use = Role::Plain) : rule(RuleId::Count), terminal{tag, use} {}
    bool is_terminal() const { return rule == RuleId::Count; }
};

class Grammar {
    static constexpr size_t tag_count = static_cast<size_t>(Tag::Select) + 1;
    static constexpr size_t rule_count = static_cast<size_t>(RuleId::Count);
    using Set = std::bitset<tag_count>;
    struct Starts {
        Set tags;
        bool nullable = false;
    };
    struct Production {
        RuleId lhs;
        vector<Symbol> rhs;
    };
    struct Row {
        Starts first;
        Set follow;
        // Zero denotes a missing transition; production numbers start at 1.
        std::array<size_t, tag_count> transition{};
    };
    vector<Production> rules;
    std::array<Row, rule_count> rows{};
    Row& row(RuleId r) { return rows.at(static_cast<size_t>(r)); }
    const Row& row(RuleId r) const { return rows.at(static_cast<size_t>(r)); }
    void add(RuleId id, std::initializer_list<Symbol> rhs);
    void common();
    void air();
    void lair();
    void first_sets();
    void follow_sets();
    Starts starts(std::span<const Symbol> sequence) const;
    void build_table();
    Grammar();

  public:
    static const Grammar& get();
    const vector<Symbol>* select(RuleId id, Tag lookahead) const;
    vector<Tag> possible(std::span<const Symbol> stack) const;
};

struct Expansion {
    RuleId rule;
    const vector<Symbol>* rhs;
};

class Prediction {
    const Grammar* grammar;
    vector<Symbol> stack;
    size_t bodies = 0;
    bool low = false;
    bool step(Tag tag, string_view word, Expectation* output, vector<Expansion>* trace = nullptr);

  public:
    Prediction();
    // Failure leaves this cursor stopped at the first bad token. The client
    // uses expected() on the pre-transition state for repair suggestions.
    bool accept(Tag tag, string_view word);
    vector<Expectation> expected() const;
    bool complete() const;
    bool expand(Expectation option, vector<Expansion>& trace);
    const vector<Symbol>& continuation() const { return stack; }
};

struct Prefix {
    Prediction state;
    size_t stop;
    bool blocked;
};
Prefix predict(const Snapshot& doc, size_t limit);
string explain(const Snapshot& doc, size_t offset);
string complete(const Snapshot& doc, size_t offset);
} // namespace air4::syntax
