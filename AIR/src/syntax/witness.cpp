#include "witness.hpp"
#include <charconv>
#include <queue>
namespace air4::syntax::spec {
namespace {
// Saturation prevents a cyclic or exponential definition from wrapping
// a long candidate around to a spurious zero-token optimum.
Id plus(Id a, Id b) {
    if (a == absent || b >= absent - a)
        return absent;
    return a + b;
}
using Queue = std::priority_queue<std::pair<Id, Id>, vector<std::pair<Id, Id>>, std::greater<>>;
} // namespace
Witnesses::Witnesses(const Table& table)
    : grammar(table), shortest(table.rules.symbols()), context(table.rules.symbols()) {
    derive();
    enclose();
}
void Witnesses::derive() {
    auto& rules = grammar.rules;
    // Hyperedge relaxation: a rule can compete only when all RHS costs
    // are final. Record repeated uses separately, e.g. binary operands.
    vector<vector<Id>> consumers(rules.symbols());
    vector<Id> remaining(rules.size()), sum(rules.size());
    Queue ready;
    for (Id i = 0; i < grammar.alphabet.size(); ++i) {
        shortest[i].cost = 1;
        ready.emplace(1, i);
    }
    auto offer = [&](Id production) {
        auto cost = sum[production];
        auto symbol = rules[production].lhs;
        if (cost >= shortest[symbol].cost)
            return;
        shortest[symbol] = {cost, production, absent};
        ready.emplace(cost, symbol);
    };
    for (Id p = 0; p < rules.size(); ++p) {
        auto& rhs = rules[p].rhs;
        remaining[p] = rhs.size();
        for (auto symbol : rhs)
            consumers[symbol].push_back(p);
        if (rhs.empty())
            offer(p);
    }
    while (!ready.empty()) {
        auto [cost, symbol] = ready.top();
        ready.pop();
        if (cost != shortest[symbol].cost)
            continue;
        for (auto p : consumers[symbol]) {
            sum[p] = plus(sum[p], cost);
            if (!--remaining[p])
                offer(p);
        }
    }
    for (Id i = 0; i < shortest.size(); ++i)
        if (shortest[i].cost == absent)
            throw std::logic_error("no finite derivation of " + rules.label(i));
}
void Witnesses::enclose() {
    auto& rules = grammar.rules;
    auto root = rules[0].lhs;
    context[root].cost = 0;
    Queue pending;
    pending.emplace(0, root);
    while (!pending.empty()) {
        auto [cost, symbol] = pending.top();
        pending.pop();
        if (cost != context[symbol].cost)
            continue;
        for (auto p : rules.variable(symbol).alternatives) {
            auto& rhs = rules[p].rhs;
            Id total = cost;
            for (auto child : rhs)
                total = plus(total, shortest[child].cost);
            if (total == absent)
                continue;
            for (size_t i = 0; i < rhs.size(); ++i) {
                auto child = rhs[i];
                if (rules.terminal(child))
                    continue;
                auto outside = total - shortest[child].cost;
                if (outside >= context[child].cost)
                    continue;
                context[child] = {outside, p, i};
                pending.emplace(outside, child);
            }
        }
    }
    for (Id p = 0; p < rules.size(); ++p)
        if (context[rules[p].lhs].cost == absent)
            throw std::logic_error("unreachable production: " + rules.format(p));
}
void Witnesses::append(vector<Id>& out, Id symbol) const {
    vector<Id> todo{symbol};
    while (!todo.empty()) {
        auto next = todo.back();
        todo.pop_back();
        if (grammar.rules.terminal(next)) {
            if (out.size() >= 65536)
                throw std::length_error("witness exceeds token budget");
            out.push_back(next);
            continue;
        }
        auto& rhs = grammar.rules[shortest[next].rule].rhs;
        todo.insert(todo.end(), rhs.rbegin(), rhs.rend());
    }
}
vector<Id> Witnesses::terminals(Id production) const {
    auto& rules = grammar.rules;
    auto current = rules[production].lhs;
    vector<Path> path;
    while (context[current].rule != absent) {
        auto step = context[current];
        path.push_back(step);
        current = rules[step.rule].lhs;
    }
    vector<Id> result;
    for (auto step = path.rbegin(); step != path.rend(); ++step) {
        auto& rhs = rules[step->rule].rhs;
        for (size_t i = 0; i < step->slot; ++i)
            append(result, rhs[i]);
    }
    for (auto symbol : rules[production].rhs)
        append(result, symbol);
    for (auto step : path) {
        auto& rhs = rules[step.rule].rhs;
        for (size_t i = step.slot + 1; i < rhs.size(); ++i)
            append(result, rhs[i]);
    }
    return result;
}
string Witnesses::spell(std::span<const Id> tokens) const {
    string text;
    for (auto id : tokens) {
        if (!text.empty())
            text += ' ';
        text += grammar.alphabet[id].example;
    }
    return text;
}
string Witnesses::example(Id production) const { return spell(terminals(production)); }
string Witnesses::catalogue() const {
    auto& rules = grammar.rules;
    string result = "{\"dfaStates\":" + std::to_string(lexicon().machine.size());
    result += ",\"lrStates\":" + std::to_string(grammar.size());
    result += ",\"productions\":[";
    for (Id p = 0; p < rules.size(); ++p) {
        if (p)
            result += ',';
        auto text = example(p);
        Stream check;
        check.feed(text);
        check.finish();
        if (!check.valid() || (p && !check.reductions().at(p)))
            throw std::logic_error("ineffective witness for " + rules.format(p));
        auto& v = rules.variable(rules[p].lhs);
        result += "{\"id\":" + std::to_string(p) + ",\"rule\":" + json_string(rules.format(p));
        result += ",\"nullableLhs\":";
        result += v.nullable ? "true" : "false";
        result += ",\"firstLhs\":[";
        bool first = true;
        for (auto token : v.first) {
            if (!first)
                result += ',';
            first = false;
            result += json_string(grammar.alphabet.label(token));
        }
        result += "],\"example\":" + json_string(text) + "}";
    }
    return result + "]}\n";
}
string grammar_report(string_view dialect, string_view option) {
    if (dialect != "air" && dialect != "lair")
        throw std::invalid_argument("expected air or lair");
    auto& grammar = table(dialect == "lair");
    if (option.empty())
        return Witnesses(grammar).catalogue();
    size_t state;
    auto end = option.data() + option.size();
    auto parsed = std::from_chars(option.data(), end, state);
    if (parsed.ec != std::errc{} || parsed.ptr != end)
        throw std::invalid_argument("expected a state number");
    return grammar.inspect(state);
}
} // namespace air4::syntax::spec
