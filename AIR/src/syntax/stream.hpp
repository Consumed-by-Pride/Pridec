#pragma once
#include "lr.hpp"
#include <functional>
namespace air4::syntax::spec {
struct Lexeme {
    Id symbol;
    Span bytes;
    Location at;
};
// The DFA need not retain text. A bounded carry stores only bytes read
// past a tentative accept (a partial scalar in a comment, for example).
class Scanner {
    const Lexicon& lex;
    Id state = 0;
    size_t start = 0, end = 0, accepted = 0;
    Id candidate = absent;
    Location position;
    string carry;
    using Sink = std::function<bool(Lexeme)>;
    bool emit(const Sink& sink);
    bool consume(unsigned char c, const Sink& sink);

  public:
    explicit Scanner(const Lexicon& lex) : lex(lex) {}
    bool feed(string_view chunk, const Sink& sink);
    bool finish(const Sink& sink);
    size_t pending() const { return end - start; }
};
struct Step {
    Id state;
    Id lookahead;
    Span range;
    Action action;
};
class Stack {
    const Table& grammar;
    vector<Id> states{0};
    vector<size_t> starts;
    size_t depth = 0;
    bool air;

  public:
    explicit Stack(bool low) : grammar(table(low)), air(!low) {}
    enum class Result { More, Done, Error, Depth };
    using Observer = std::function<void(const Step&)>;
    Result advance(Lexeme token, const Observer& watch = {});
    Id state() const { return states.back(); }
    size_t height() const { return states.size(); }
    vector<Id> expected() const;
};
struct Failure {
    Lexeme token;
    string_view reason;
    vector<Id> expected;
};
class Stream {
    const Lexicon& lex = lexicon();
    Scanner scanner{lex};
    std::optional<Stack> parser;
    std::optional<Failure> failure;
    bool low = false;
    bool finished = false;
    size_t bytes = 0, tokens = 0, ignored = 0, high_water = 0;
    size_t trace_limit;
    vector<Step> trace;
    vector<size_t> counts;
    size_t steps = 0;
    bool token(Lexeme token);
    void record(const Step& step);
    string error_json() const;
    string trace_json() const;

  public:
    explicit Stream(size_t limit = 0) : trace_limit(limit) {}
    void feed(string_view chunk);
    void finish();
    bool valid() const { return finished && !failure; }
    const std::optional<Failure>& issue() const { return failure; }
    const vector<size_t>& reductions() const { return counts; }
    string report() const;
};
string audit(string_view text);
} // namespace air4::syntax::spec
