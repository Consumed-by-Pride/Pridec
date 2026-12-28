#include "ebnf.hpp"
#include "spec.inc"
#include <algorithm>

namespace air4::syntax::spec {
namespace {
enum class Mark {
    End,
    Name,
    Quoted,
    Assign,
    Stop,
    Comma,
    Or,
    Ellipsis,
    Open,
    Close,
    Maybe,
    EndMaybe,
    Many,
    EndMany
};
struct Part {
    Mark kind;
    string_view text;
    size_t line;
};
bool letter(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'; }
[[noreturn]] void fault(size_t line, string message) {
    throw std::invalid_argument("EBNF line " + std::to_string(line) + ": " + message);
}
class Scanner {
    string_view input;
    size_t line = 1;

  public:
    explicit Scanner(string_view text) : input(text) {}
    Part next() {
        while (!input.empty()) {
            char first = input.front();
            if (first == '\n')
                ++line;
            else if (first != ' ' && first != '\r' && first != '\t')
                break;
            input.remove_prefix(1);
        }
        if (input.empty())
            return {Mark::End, {}, line};
        auto start = input;
        char c = input.front();
        input.remove_prefix(1);
        if (letter(c)) {
            while (!input.empty() &&
                   (letter(input.front()) || (input.front() >= '0' && input.front() <= '9')))
                input.remove_prefix(1);
            return {Mark::Name, start.substr(0, start.size() - input.size()), line};
        }
        if (c == '"') {
            // A quoted terminal may contain `\"` and `\\` so the EBNF can
            // spell a double quote or a backslash — the string production
            // needs both as delimiters. The stored value keeps the source
            // spelling; only which terminals exist is normative.
            size_t n = 0;
            for (;;) {
                if (n >= input.size() || input[n] == '\r' || input[n] == '\n')
                    fault(line, "unterminated terminal");
                if (input[n] == '"')
                    break;
                if (input[n] == '\\') {
                    if (n + 1 >= input.size() ||
                        (input[n + 1] != '"' && input[n + 1] != '\\' &&
                         input[n + 1] != 'n' && input[n + 1] != 't' && input[n + 1] != 'r' &&
                         input[n + 1] != '0'))
                        fault(line, "unknown EBNF escape; only \\\" \\\\ \\n \\t \\r exist");
                    n += 2;
                    continue;
                }
                ++n;
            }
            if (!n)
                fault(line, "empty terminal");
            auto text = input.substr(0, n);
            input.remove_prefix(n + 1);
            return {Mark::Quoted, text, line};
        }
        if (start.starts_with("…")) {
            input = start.substr(string_view("…").size());
            return {Mark::Ellipsis, "…", line};
        }
        constexpr std::pair<char, Mark> operators[] = {
            {'=', Mark::Assign}, {';', Mark::Stop},   {',', Mark::Comma}, {'|', Mark::Or},
            {'(', Mark::Open},   {')', Mark::Close},  {'[', Mark::Maybe}, {']', Mark::EndMaybe},
            {'{', Mark::Many},   {'}', Mark::EndMany}};
        for (auto [symbol, kind] : operators)
            if (c == symbol)
                return {kind, start.substr(0, 1), line};
        fault(line, "unknown EBNF punctuation");
    }
};
} // namespace
class Reader {
    Book& book;
    Scanner scanner;
    Part current;
    Part take() {
        auto old = current;
        current = scanner.next();
        return old;
    }
    bool eat(Mark kind) {
        if (current.kind != kind)
            return false;
        take();
        return true;
    }
    Part need(Mark kind, string_view message) {
        if (current.kind != kind)
            fault(current.line, string(message));
        return take();
    }
    Id add(Form form, Part start, vector<Id> children = {}) {
        book.arena.push_back({form, start.text, std::move(children), start.line});
        return book.arena.size() - 1;
    }
    Id literal() {
        auto lower = take();
        if (!eat(Mark::Ellipsis))
            return add(Form::Literal, lower);
        auto upper = need(Mark::Quoted, "expected upper range bound");
        if (lower.text.size() != 1 || upper.text.size() != 1 ||
            lower.text.front() > upper.text.front())
            fault(lower.line, "expected ascending single-byte range");
        return add(Form::Range, lower, {add(Form::Literal, lower), add(Form::Literal, upper)});
    }
    Id atom(size_t depth) {
        if (depth > 64)
            fault(current.line, "excessive grouping");
        auto start = current;
        switch (start.kind) {
        case Mark::Name:
            return add(Form::Reference, take());
        case Mark::Quoted:
            return literal();
        case Mark::Open: {
            take();
            auto child = choice(depth + 1);
            need(Mark::Close, "expected ')'");
            return child;
        }
        case Mark::Many: {
            take();
            auto child = choice(depth + 1);
            need(Mark::EndMany, "expected '}'");
            return add(Form::Repeat, start, {child});
        }
        case Mark::Maybe: {
            take();
            auto child = choice(depth + 1);
            need(Mark::EndMaybe, "expected ']'");
            return add(Form::Optional, start, {child});
        }
        default:
            fault(current.line, "expected expression");
        }
    }
    Id sequence(size_t depth) {
        auto start = current;
        vector<Id> parts{atom(depth)};
        while (eat(Mark::Comma))
            parts.push_back(atom(depth));
        if (parts.size() == 1)
            return parts.front();
        return add(Form::Sequence, start, std::move(parts));
    }
    Id choice(size_t depth) {
        auto start = current;
        vector<Id> arms{sequence(depth)};
        while (eat(Mark::Or))
            arms.push_back(sequence(depth));
        if (arms.size() == 1)
            return arms.front();
        return add(Form::Choice, start, std::move(arms));
    }

  public:
    Reader(Book& b, string_view source) : book(b), scanner(source), current(scanner.next()) {}
    void parse() {
        while (current.kind != Mark::End) {
            auto name = need(Mark::Name, "expected rule name");
            if (!book.index.emplace(name.text, book.rules.size()).second)
                fault(name.line, "duplicate rule " + string(name.text));
            need(Mark::Assign, "expected '='");
            auto root = choice(0);
            need(Mark::Stop, "expected ';'");
            book.rules.push_back({name.text, root, name.line});
        }
    }
};
const Definition& Book::rule(string_view name) const {
    auto it = index.find(name);
    if (it == index.end())
        throw std::invalid_argument("unknown EBNF rule: " + string(name));
    return rules[it->second];
}
void Book::validate() const {
    for (auto& expression : arena)
        if (expression.form == Form::Reference && !index.contains(expression.value))
            fault(expression.line, "undefined rule " + string(expression.value));
    // Grammar recursion is legal. Require at least one finite derivation for
    // every rule, and a consuming iteration in every repetition.
    vector<bool> productive(arena.size()), nullable(arena.size());
    bool changed = true;
    while (changed) {
        changed = false;
        for (Id i = 0; i < arena.size(); ++i) {
            auto& e = arena[i];
            bool empty = false, finite = false;
            switch (e.form) {
            case Form::Literal:
            case Form::Range:
                finite = true;
                break;
            case Form::Reference: {
                auto target = rule(e.value).root;
                finite = productive[target];
                empty = nullable[target];
                break;
            }
            case Form::Repeat:
            case Form::Optional:
                empty = finite = true;
                break;
            case Form::Choice:
                for (auto child : e.children) {
                    finite |= productive[child];
                    empty |= nullable[child];
                }
                break;
            case Form::Sequence:
                finite = empty = true;
                for (auto child : e.children) {
                    finite &= productive[child];
                    empty &= nullable[child];
                }
                break;
            }
            if (finite != productive[i] || empty != nullable[i]) {
                productive[i] = finite;
                nullable[i] = empty;
                changed = true;
            }
        }
    }
    for (auto& d : rules)
        if (!productive[d.root])
            fault(d.line, "unproductive rule " + string(d.name));
    for (auto& e : arena)
        if (e.form == Form::Repeat && nullable[e.children.front()])
            fault(e.line, "nullable repetition");
}
Book::Book(string_view shared, string_view dialect) {
    Reader(*this, shared).parse();
    Reader(*this, dialect).parse();
    validate();
}
const Book& specification(bool low) {
    if (low) {
        static const Book lair(shared_ebnf, lair_ebnf);
        return lair;
    }
    static const Book air(shared_ebnf, air_ebnf);
    return air;
}
bool lexical(string_view name) {
    return name == "letter" || name == "digit" || name == "name" || name == "local" ||
           name == "global" || name == "dest" || name == "type" || name == "natural" ||
           name == "decimal" || name == "string" || name == "strchar" || name == "escape";
}
} // namespace air4::syntax::spec
