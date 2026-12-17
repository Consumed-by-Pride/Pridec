#pragma once
#include "document.hpp"
#include <map>
namespace air4::syntax::pattern {
// Template tokens are separate from AIR tokens: '$' is never accepted by
// an ordinary module or fragment parser. Names are local to one query.
enum class Sort {
    Value,
    Local,
    Global,
    Destination,
    Number,
    Type,
    Opcode,
    Arguments,
    Parameters,
    Body,
    Edge,
    Operation
};
struct Piece {
    Span source;
    string_view text;
    bool hole;
    std::optional<Sort> sort;
};
vector<Piece> scan(string_view source);
string_view sort_name(Sort sort);
[[noreturn]] void invalid(size_t position, string message);
struct Variable {
    string_view name;
    Sort sort;
};
struct Atom {
    Tag tag;
    string word;
    std::optional<size_t> variable;
};
struct Program {
    string_view production;
    vector<Variable> variables;
    vector<Atom> code;
    string_view root;
    bool low;
    std::optional<size_t> id(string_view name) const;
    Program(string_view production, string_view text);
};
// Token intervals are half-open and exclude exterior trivia. A capture
// retains interior comments and whitespace verbatim for source edits.
struct Interval {
    size_t first, limit;
};
struct Match {
    size_t node;
    Interval range;
    vector<std::optional<Interval>> captures;
};
struct Results {
    vector<Match> matches;
    bool limited = false;
};
class Matcher {
    const Snapshot& doc;
    const Program& program;
    vector<size_t> next;
    size_t remaining = 8000000;
    bool charge(size_t cost = 1);
    bool same(Interval a, Interval b);
    bool literal(const Atom& atom, size_t token);
    std::optional<Interval> capture(Sort sort, size_t start) const;
    bool bind(Match& match, size_t id, Interval value);
    std::optional<Interval> target(size_t node) const;
    bool execute(Match& match);

  public:
    Matcher(const Snapshot& input, const Program& pattern);
    Results search();
};
Span bytes(const Snapshot& doc, Interval span);
string query(const Snapshot& doc, string_view production, string_view source,
             std::optional<string_view> replacement);
} // namespace air4::syntax::pattern
