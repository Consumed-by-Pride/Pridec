#include "lr.hpp"
namespace air4::syntax::spec {
Id Rules::fresh(string name) {
    auto id = symbols();
    variables.push_back({std::move(name), {}, {}, false});
    return id;
}
void Rules::add(Id lhs, vector<Id> rhs) {
    variables.at(lhs - alphabet.size()).alternatives.push_back(productions.size());
    productions.push_back({lhs, std::move(rhs)});
}
Id Rules::symbol(Id id, string_view parent) {
    auto& e = book.expr(id);
    switch (e.form) {
    case Form::Literal:
        return alphabet.literal(e.value);
    case Form::Reference:
        if (lexical(e.value) && e.value != "dest")
            return alphabet.category(e.value);
        return names.at(e.value);
    case Form::Range:
        throw std::invalid_argument("a character range cannot be a parser symbol");
    case Form::Optional:
    case Form::Repeat:
    case Form::Sequence:
    case Form::Choice: {
        string suffix = e.form == Form::Repeat ? "*" : e.form == Form::Optional ? "?" : "()";
        auto nested = fresh(string(parent) + suffix + std::to_string(id));
        define(nested, id, parent);
        return nested;
    }
    }
    throw std::logic_error("unknown expression");
}
vector<Id> Rules::sequence(Id id, string_view parent) {
    auto& e = book.expr(id);
    if (e.form != Form::Sequence)
        return {symbol(id, parent)};
    vector<Id> rhs;
    for (auto child : e.children)
        rhs.push_back(symbol(child, parent));
    return rhs;
}
void Rules::define(Id lhs, Id id, string_view parent) {
    auto& e = book.expr(id);
    if (e.form == Form::Choice) {
        for (auto child : e.children)
            define(lhs, child, parent);
        return;
    }
    if (e.form == Form::Optional || e.form == Form::Repeat) {
        add(lhs, {});
        auto rhs = sequence(e.children.front(), parent);
        // Left recursion reduces each completed element immediately. This is
        // essential for wide functions and argument lists in the stream parser.
        if (e.form == Form::Repeat)
            rhs.insert(rhs.begin(), lhs);
        add(lhs, std::move(rhs));
        return;
    }
    add(lhs, sequence(id, parent));
}
Rules::Rules(const Alphabet& alphabet, const Book& source) : alphabet(alphabet), book(source) {
    auto root = fresh("$start");
    for (auto& d : book.definitions())
        if (!lexical(d.name))
            names.emplace(d.name, fresh(string(d.name)));
    add(root, {names.at("file")});
    // A reserved spelling is required by the entry production but remains
    // a destination token elsewhere. Whether it resolves is verifier work.
    auto dest = fresh("dest");
    names.emplace("dest", dest);
    add(dest, {alphabet.literal("^entry")});
    add(dest, {alphabet.category("dest")});
    for (auto& d : book.definitions())
        if (!lexical(d.name))
            define(names.at(d.name), d.root, d.name);
    first_sets();
}
void Rules::first_sets() {
    bool changed = true;
    while (changed) {
        changed = false;
        for (const auto& p : productions) {
            auto& lhs = variables[p.lhs - alphabet.size()];
            auto before = lhs.first.size();
            bool nullable = true;
            for (auto id : p.rhs) {
                if (terminal(id)) {
                    lhs.first.insert(id);
                    nullable = false;
                    break;
                }
                auto& v = variable(id);
                if (id != p.lhs)
                    lhs.first.insert(v.first.begin(), v.first.end());
                if (!v.nullable) {
                    nullable = false;
                    break;
                }
            }
            if (nullable && !lhs.nullable) {
                lhs.nullable = true;
                changed = true;
            }
            if (lhs.first.size() != before)
                changed = true;
        }
    }
}
std::set<Id> Rules::starts(std::span<const Id> sequence, Id fallback) const {
    std::set<Id> result;
    for (auto id : sequence) {
        if (terminal(id)) {
            result.insert(id);
            return result;
        }
        auto& v = variable(id);
        result.insert(v.first.begin(), v.first.end());
        if (!v.nullable)
            return result;
    }
    result.insert(fallback);
    return result;
}
string Rules::label(Id symbol) const {
    return terminal(symbol) ? alphabet.label(symbol) : variable(symbol).name;
}
string Rules::format(Id production, Id dot) const {
    auto& p = productions.at(production);
    string result = label(p.lhs) + " →";
    for (Id i = 0; i < p.rhs.size(); ++i) {
        if (i == dot)
            result += " •";
        result += " " + label(p.rhs[i]);
    }
    if (dot == p.rhs.size())
        result += " •";
    else if (p.rhs.empty())
        result += " ε";
    return result;
}
} // namespace air4::syntax::spec
