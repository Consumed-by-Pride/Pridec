#include "lr.hpp"
namespace air4::syntax::spec {
Table::Kernel Table::closure(const Kernel& kernel) const {
    Kernel result = kernel;
    vector<Item> agenda(kernel.begin(), kernel.end());
    while (!agenda.empty()) {
        auto item = agenda.back();
        agenda.pop_back();
        auto& p = rules[item.production];
        if (item.dot == p.rhs.size())
            continue;
        auto symbol = p.rhs[item.dot];
        if (rules.terminal(symbol))
            continue;
        auto suffix = std::span(p.rhs).subspan(item.dot + 1);
        // LR(1) lookaheads come from this item's actual continuation, not
        // the union of every caller's FOLLOW set.
        auto starts = rules.starts(suffix, item.lookahead);
        for (auto alternative : rules.variable(symbol).alternatives)
            for (auto lookahead : starts) {
                Item added{alternative, 0, lookahead};
                if (result.insert(added).second)
                    agenda.push_back(added);
            }
    }
    return result;
}
string Table::action_label(Action action) const {
    switch (action.kind) {
    case ActionKind::Accept:
        return "accept";
    case ActionKind::Shift:
        return "shift " + std::to_string(action.target);
    case ActionKind::Reduce:
        return "reduce " + rules.format(action.target);
    }
    throw std::logic_error("unknown LR action");
}
void Table::install(Id state, Id token, Action action) {
    auto [it, fresh] = rows[state].actions.emplace(token, action);
    if (fresh || it->second == action)
        return;
    throw std::invalid_argument("LR(1) conflict in state " + std::to_string(state) + " on " +
                                alphabet.label(token) + ": " + action_label(it->second) +
                                " versus " + action_label(action));
}
void Table::construct() {
    std::map<Kernel, Id> ids;
    auto intern = [&](Kernel kernel) {
        auto [it, fresh] = ids.emplace(kernel, ids.size());
        if (fresh) {
            kernels.push_back(std::move(kernel));
            rows.emplace_back();
        }
        return it->second;
    };
    intern({{0, 0, alphabet.category("eof")}});
    for (Id state = 0; state < kernels.size(); ++state) {
        std::map<Id, Kernel> edges;
        for (auto item : closure(kernels[state])) {
            const auto& p = rules[item.production];
            if (item.dot == p.rhs.size()) {
                if (item.production == 0)
                    install(state, item.lookahead, {ActionKind::Accept, 0});
                else
                    install(state, item.lookahead, {ActionKind::Reduce, item.production});
            } else {
                auto symbol = p.rhs[item.dot++];
                edges[symbol].insert(item);
            }
        }
        for (auto& [symbol, target] : edges) {
            Id successor = intern(std::move(target));
            if (rules.terminal(symbol))
                install(state, symbol, {ActionKind::Shift, successor});
            else
                rows[state].jumps.emplace(symbol, successor);
        }
    }
}
Table::Table(const Alphabet& lexicon, const Book& book) : alphabet(lexicon), rules(lexicon, book) {
    construct();
}
string Table::inspect(Id state) const {
    if (state >= rows.size())
        throw std::invalid_argument("state outside parse table");
    auto& row = rows[state];
    string result = "{\"state\":" + std::to_string(state) + ",\"items\":[";
    bool first = true;
    for (auto item : closure(kernels[state])) {
        if (!first)
            result += ',';
        first = false;
        result += "{\"rule\":" + json_string(rules.format(item.production, item.dot)) +
                  ",\"lookahead\":" + json_string(alphabet.label(item.lookahead)) + "}";
    }
    result += "],\"actions\":{";
    first = true;
    for (auto [token, action] : row.actions) {
        if (!first)
            result += ',';
        first = false;
        result += json_string(alphabet.label(token)) + ":" + json_string(action_label(action));
    }
    result += "},\"goto\":{";
    first = true;
    for (auto [symbol, target] : row.jumps) {
        if (!first)
            result += ',';
        first = false;
        result += json_string(rules.label(symbol)) + ":" + std::to_string(target);
    }
    return result + "}}\n";
}
const Table& table(bool low) {
    if (low) {
        static const Table lair(lexicon().alphabet, specification(true));
        return lair;
    }
    static const Table air(lexicon().alphabet, specification(false));
    return air;
}
} // namespace air4::syntax::spec
