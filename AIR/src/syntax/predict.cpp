#include "predict.hpp"

namespace air4::syntax {
string_view Expectation::literal() const {
    if (tag == Tag::Version)
        return "4.0";
    if (role == Role::Entry)
        return "^entry";
    if (role == Role::Extern)
        return "extern";
    return spelling(tag);
}

bool Expectation::matches(Tag actual, string_view word) const {
    if (tag != actual)
        return false;
    // Tokenization already checked the two equivalent cut spellings.
    if (role == Role::Entry)
        return literal() == word;
    if (role == Role::Extern)
        return word == "extern";
    if (tag == Tag::Version)
        // The header spelling stays exact (`4.0`); a Version in a value
        // position is a decimal literal — digits, a dot, digits. Anything
        // else (a leading dot, an empty fraction) never gets through.
        if (role != Role::Decimal)
            return word == "4.0";
        else {
            auto dot = word.find('.');
            return dot != string_view::npos && dot > 0 && dot + 1 < word.size() &&
                   word.find_first_not_of("0123456789", dot + 1) == string_view::npos &&
                   word.find_first_not_of("0123456789", 0) == dot;
        }
    return true;
}

string_view Expectation::label() const {
    switch (role) {
    case Role::Module:
        return "module-name";
    case Role::Function:
        return "function-name";
    case Role::Parameter:
        return "parameter-name";
    case Role::Consumer:
        return "consumer-name";
    case Role::Join:
        return "join-name";
    case Role::Result:
        return "result-name";
    case Role::Entry:
        return "entry-name";
    case Role::Block:
        return "block-name";
    case Role::Callee:
        return "callee";
    case Role::Operand:
        return "value-use";
    case Role::Receiver:
        return "consumer-use";
    case Role::JumpTarget:
        return "join-target";
    case Role::EdgeTarget:
        return "block-target";
    case Role::Decimal:
        return "decimal";
    case Role::Extern:
        return "extern-keyword";
    case Role::Storage:
        return "storage-name";
    case Role::Plain:
        return category(tag);
    }
    throw std::logic_error("unknown terminal role");
}

Prediction::Prediction() : grammar(&Grammar::get()), stack{Tag::Eof, RuleId::File} {}

bool Prediction::step(Tag tag, string_view word, Expectation* output, vector<Expansion>* trace) {
    // The growing end of the continuation is its top. Expanding a list
    // consumes one item before the next recursive call, so a wide list
    // cannot grow the predictor's stack.
    while (!stack.empty()) {
        auto top = stack.back();
        if (top.is_terminal()) {
            auto expected = top.terminal;
            if (expected.tag != tag)
                return false;
            if (!output && !expected.matches(tag, word))
                return false;
            if (output)
                *output = expected;
            stack.pop_back();
            if (tag == Tag::Lair)
                low = true;
            if (!low && tag == Tag::LeftBrace)
                ++bodies;
            if (!low && tag == Tag::RightBrace)
                --bodies;
            return true;
        }
        if (top.rule == RuleId::AirBody && bodies > 4096)
            return false;
        auto rhs = grammar->select(top.rule, tag);
        if (!rhs)
            return false;
        stack.pop_back();
        if (trace)
            trace->push_back({top.rule, rhs});
        stack.insert(stack.end(), rhs->rbegin(), rhs->rend());
    }
    return false;
}

bool Prediction::accept(Tag tag, string_view word) {
    if (trivia(tag))
        return true;
    return step(tag, word, nullptr);
}

vector<Expectation> Prediction::expected() const {
    vector<Expectation> options;
    for (auto tag : grammar->possible(stack)) {
        auto probe = *this;
        Expectation terminal{};
        if (probe.step(tag, {}, &terminal))
            options.push_back(terminal);
    }
    return options;
}

bool Prediction::complete() const {
    auto copy = *this;
    return copy.accept(Tag::Eof, {}) && copy.stack.empty();
}

Prefix predict(const Snapshot& doc, size_t limit) {
    Prefix result{Prediction(), 0, false};
    const auto& tokens = doc.tokens();
    if (limit >= tokens.size())
        throw std::logic_error("prefix after EOF");
    for (; result.stop < limit; ++result.stop) {
        auto i = result.stop;
        if (result.state.accept(tokens[i].tag, doc.lexeme(i)))
            continue;
        // A failed expansion may have consumed nullable symbols. Replay
        // once on failure rather than cloning the entire stack per token.
        result.state = Prediction();
        for (size_t j = 0; j < i; ++j) {
            if (!result.state.accept(tokens[j].tag, doc.lexeme(j)))
                throw std::logic_error("nondeterministic prefix transitions");
        }
        result.blocked = true;
        break;
    }
    return result;
}
} // namespace air4::syntax
