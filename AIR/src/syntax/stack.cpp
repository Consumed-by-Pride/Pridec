#include "stream.hpp"
namespace air4::syntax::spec {
Stack::Result Stack::advance(Lexeme token, const Observer& watch) {
    for (;;) {
        auto current = state();
        const auto& row = grammar[current];
        auto it = row.actions.find(token.symbol);
        if (it == row.actions.end())
            return Result::Error;
        auto action = it->second;
        switch (action.kind) {
        case ActionKind::Shift: {
            if (air) {
                auto& entry = grammar.alphabet[token.symbol];
                if (entry.literal && entry.name == "{") {
                    // The outermost pair belongs to the module, not a body.
                    if (depth == 4097)
                        return Result::Depth;
                    ++depth;
                } else if (entry.literal && entry.name == "}")
                    --depth;
            }
            states.push_back(action.target);
            starts.push_back(token.bytes.begin);
            if (watch)
                watch({current, token.symbol, token.bytes, action});
            return Result::More;
        }
        case ActionKind::Reduce: {
            auto& p = grammar.rules[action.target];
            auto size = p.rhs.size();
            if (size > starts.size())
                throw std::logic_error("LR stack underflow");
            auto base = starts.size() - size;
            auto begin = size ? starts[base] : token.bytes.begin;
            starts.resize(base);
            states.resize(base + 1);
            auto next = grammar[state()].jumps.at(p.lhs);
            states.push_back(next);
            starts.push_back(begin);
            if (watch)
                watch({current, token.symbol, {begin, token.bytes.begin}, action});
            break;
        }
        case ActionKind::Accept:
            if (watch)
                watch({current, token.symbol, token.bytes, action});
            return Result::Done;
        }
    }
}
vector<Id> Stack::expected() const {
    vector<Id> result;
    for (auto [symbol, action] : grammar[state()].actions) {
        // A candidate may perform several reductions before reaching a shift.
        // Test the whole continuation, including the reader's depth limit.
        auto probe = *this;
        auto status = probe.advance({symbol, {}, {}});
        if (status == Result::More || status == Result::Done)
            result.push_back(symbol);
    }
    return result;
}
} // namespace air4::syntax::spec
