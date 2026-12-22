#include "automaton.hpp"
namespace air4::syntax::spec {
Id Alphabet::add(string_view name, bool literal, string_view example) {
    auto& table = literal ? literals : classes;
    auto [it, fresh] = table.emplace(name, terminals.size());
    if (fresh)
        terminals.push_back({name, literal, string(example)});
    return it->second;
}
void Alphabet::include(const Book& book, Id expr) {
    auto& e = book.expr(expr);
    if (e.form == Form::Literal)
        add(e.value, true, e.value);
    for (auto child : e.children)
        include(book, child);
}
Alphabet::Alphabet() {
    add("eof", false, "");
    for (bool low : {false, true}) {
        auto& book = specification(low);
        for (auto& d : book.definitions())
            if (!lexical(d.name))
                include(book, d.root);
    }
    // Priority for equal-length matches: ^entry before dest, type and
    // keywords before a bare word, natural before malformed digit runs.
    add("global", false, "@f");
    add("local", false, "%x");
    add("dest", false, "^k");
    add("type", false, "i8");
    add("natural", false, "0");
    add("decimal", false, "1.5");
    add("string", false, "\"s\"");
    add("space", false, " ");
    add("newline", false, "\n");
    add("comment", false, "//");
    add("word", false, "word");
    add("invalid", false, "00");
}
Id Alphabet::literal(string_view text) const {
    auto it = literals.find(text);
    if (it == literals.end())
        throw std::invalid_argument("unknown literal: " + string(text));
    return it->second;
}
Id Alphabet::category(string_view text) const {
    auto it = classes.find(text);
    if (it == classes.end())
        throw std::invalid_argument("unknown token class: " + string(text));
    return it->second;
}
string Alphabet::label(Id terminal) const {
    auto& t = terminals.at(terminal);
    if (t.literal)
        return "'" + string(t.name) + "'";
    return string(t.name);
}
const Lexicon& lexicon() {
    static const Lexicon compiled;
    return compiled;
}
} // namespace air4::syntax::spec
