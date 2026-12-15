#pragma once
#include "source.hpp"
#include <map>
#include <set>

namespace air4::syntax::spec {
// Parsed expressions point into the embedded specification. A rule index is
// stable even when the expression arena grows while reading another rule.
enum class Form { Reference, Literal, Range, Sequence, Choice, Optional, Repeat };
using Id = size_t;
constexpr Id absent = static_cast<Id>(-1);
struct Expression {
    Form form;
    string_view value;
    vector<Id> children;
    size_t line;
};
struct Definition {
    string_view name;
    Id root;
    size_t line;
};
class Book {
    vector<Expression> arena;
    vector<Definition> rules;
    std::map<string_view, Id> index;
    friend class Reader;
    void validate() const;

  public:
    Book(string_view shared, string_view dialect);
    const Expression& expr(Id index) const { return arena.at(index); }
    const Definition& rule(string_view name) const;
    const vector<Definition>& definitions() const { return rules; }
};
const Book& specification(bool low);
bool lexical(string_view name);
} // namespace air4::syntax::spec
