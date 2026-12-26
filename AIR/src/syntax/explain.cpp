#include "predict.hpp"
#include <algorithm>

namespace air4::syntax {
namespace {
// Production names are deliberately independent from the recovered CST:
// nullable list tails and continuation rules have no corresponding node.
string_view title(RuleId id) {
    switch (id) {
    case RuleId::File:
        return "file";
    case RuleId::Envelope:
        return "module header";
    case RuleId::AirFunctions:
        return "AIR declarations";
    case RuleId::LairFunctions:
        return "LAIR declarations";
    case RuleId::Visibility:
        return "optional visibility";
    case RuleId::Signature:
        return "signature";
    case RuleId::Params:
        return "parameter list";
    case RuleId::MaybeParam:
        return "optional parameters";
    case RuleId::Param:
        return "parameter";
    case RuleId::MoreParams:
        return "additional parameters";
    case RuleId::ParamTail:
        return "parameter tail";
    case RuleId::MoreNames:
        return "additional binding names";
    case RuleId::LetNames:
        return "binding names";
    case RuleId::AirDeclBody:
        return "AIR declaration";
    case RuleId::ExternDeclBody:
        return "extern declaration";
    case RuleId::LairDeclBody:
        return "LAIR declaration";
    case RuleId::LairExternDeclBody:
        return "LAIR extern declaration";
    case RuleId::GInit:
        return "global initializer";
    case RuleId::LairGInit:
        return "LAIR global initializer";
    case RuleId::Primitive:
        return "binary operator";
    case RuleId::Conversion:
        return "conversion operator";
    case RuleId::AirBody:
        return "AIR body";
    case RuleId::AirCommand:
        return "AIR command";
    case RuleId::AirOperation:
        return "AIR operation";
    case RuleId::AirValue:
        return "AIR value";
    case RuleId::AirArguments:
        return "AIR arguments";
    case RuleId::AirFirst:
        return "optional AIR arguments";
    case RuleId::AirMore:
        return "additional AIR arguments";
    case RuleId::LairBody:
        return "LAIR function body";
    case RuleId::LairBlocks:
        return "additional LAIR blocks";
    case RuleId::LairCommand:
        return "LAIR instruction or terminator";
    case RuleId::LairOperation:
        return "LAIR operation";
    case RuleId::LairValue:
        return "LAIR operand";
    case RuleId::LairArguments:
        return "LAIR arguments";
    case RuleId::LairFirst:
        return "optional LAIR arguments";
    case RuleId::LairMore:
        return "additional LAIR arguments";
    case RuleId::LairScale:
        return "optional LAIR address scale";
    case RuleId::Edge:
        return "LAIR edge";
    case RuleId::Count:
        break;
    }
    throw std::logic_error("invalid predictive rule");
}

string terminal_json(Expectation choice) {
    string result = "{\"terminal\":" + json_string(choice.label());
    if (choice.tag == Tag::Type) {
        result += ",\"values\":[";
        bool first = true;
        for (auto [name, width] : widths) {
            if (!first)
                result += ',';
            first = false;
            result += json_string(name);
        }
        result += ']';
    } else if (!choice.literal().empty()) {
        result += ",\"literal\":" + json_string(choice.literal());
        if (choice.tag == Tag::CutOpen)
            result += ",\"alias\":\"<\"";
        if (choice.tag == Tag::CutClose)
            result += ",\"alias\":\">\"";
    }
    return result + "}";
}

string symbol_json(Symbol symbol) {
    if (symbol.is_terminal())
        return terminal_json(symbol.terminal);
    return "{\"rule\":" + json_string(title(symbol.rule)) + "}";
}

string expansion_json(RuleId rule, const vector<Symbol>& rhs) {
    string result = "{\"rule\":" + json_string(title(rule));
    result += ",\"expand\":[";
    for (size_t i = 0; i < rhs.size(); ++i) {
        if (i)
            result += ',';
        result += symbol_json(rhs[i]);
    }
    return result + "]}";
}

string continuation_json(const vector<Symbol>& stack) {
    // Long nested structures can leave hundreds of pending symbols. Return
    // the innermost eight and count the remaining frames explicitly.
    size_t shown = std::min<size_t>(8, stack.size());
    string result = "{\"pending\":[";
    for (size_t i = 0; i < shown; ++i) {
        if (i)
            result += ',';
        result += symbol_json(stack[stack.size() - 1 - i]);
    }
    result += "],\"outerCount\":" + std::to_string(stack.size() - shown);
    return result + "}";
}

string derivation(const Snapshot& doc, size_t i, const Prediction& prefix, Expectation option) {
    auto probe = prefix;
    vector<Expansion> trace;
    if (!probe.expand(option, trace))
        throw std::logic_error("unreachable grammar prediction");
    string result = "{\"lookahead\":" + terminal_json(option);
    result += ",\"selected\":";
    result += option.matches(doc.tokens()[i].tag, doc.lexeme(i)) ? "true" : "false";
    result += ",\"steps\":[";
    for (size_t j = 0; j < trace.size(); ++j) {
        if (j)
            result += ',';
        result += expansion_json(trace[j].rule, *trace[j].rhs);
    }
    result += "],\"after\":" + continuation_json(probe.continuation());
    return result + "}";
}

string token_site(const Snapshot& doc, size_t token) {
    const auto& t = doc.tokens()[token];
    string result = "{\"index\":" + std::to_string(token);
    result += ",\"range\":" + range_json(t.span);
    result += ",\"kind\":" + json_string(category(t.tag));
    result += ",\"text\":" + json_string(doc.lexeme(token));
    return result + "}";
}

string delimiters(const Snapshot& doc, size_t limit) {
    // Only consume the prefix accepted by the predictor. Distinguish an
    // unclosed argument list from an unclosed block at a truncated EOF.
    vector<size_t> stack;
    for (size_t i = 0; i < limit; ++i) {
        switch (doc.tokens()[i].tag) {
        case Tag::LeftBrace:
        case Tag::CutOpen:
        case Tag::LeftParen:
            stack.push_back(i);
            break;
        case Tag::RightBrace:
        case Tag::CutClose:
        case Tag::RightParen:
            if (stack.empty())
                throw std::logic_error("unmatched predictive close");
            stack.pop_back();
            break;
        default:
            break;
        }
    }
    string result = "[";
    for (auto it = stack.rbegin(); it != stack.rend(); ++it) {
        if (it != stack.rbegin())
            result += ',';
        result += token_site(doc, *it);
    }
    return result + "]";
}
} // namespace

bool Prediction::expand(Expectation option, vector<Expansion>& trace) {
    Expectation selected{};
    return step(option.tag, {}, &selected, &trace) && selected.role == option.role;
}

string explain(const Snapshot& doc, size_t byte) {
    auto target = doc.locate(byte);
    while (trivia(doc.tokens()[target].tag))
        ++target;
    auto prefix = predict(doc, target);
    auto i = prefix.stop;
    auto& state = prefix.state;
    string result = "{\"requested\":" + std::to_string(byte);
    result += ",\"stoppedEarly\":";
    result += prefix.blocked ? "true" : "false";
    result += ",\"found\":" + token_site(doc, i);
    result += ",\"before\":" + continuation_json(state.continuation());
    result += ",\"open\":" + delimiters(doc, i);
    result += ",\"choices\":[";
    auto choices = state.expected();
    for (size_t j = 0; j < choices.size(); ++j) {
        if (j)
            result += ',';
        result += derivation(doc, i, state, choices[j]);
    }
    result += "]";
    // Lexical failures in comments do not change the predictive stack.
    // Always report the real parser's result alongside the explanation.
    result += ",\"syntaxValid\":";
    result += doc.valid() ? "true" : "false";
    return result + "}\n";
}
} // namespace air4::syntax
