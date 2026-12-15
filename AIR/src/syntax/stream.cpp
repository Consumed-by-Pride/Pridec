#include "stream.hpp"
#include "document.hpp"
#include "parser.hpp"
#include "predict.hpp"
#include <limits>
namespace air4::syntax::spec {
namespace {
string labels(const Alphabet& alphabet, const vector<Id>& list) {
    string result = "[";
    for (auto item : list) {
        if (result.size() > 1)
            result += ',';
        result += json_string(alphabet.label(item));
    }
    return result + "]";
}
} // namespace
void Stream::record(const Step& step) {
    ++steps;
    if (step.action.kind == ActionKind::Reduce)
        ++counts.at(step.action.target);
    if (trace.size() < trace_limit)
        trace.push_back(step);
}
bool Stream::token(Lexeme token) {
    auto& a = lex.alphabet;
    auto& term = a[token.symbol];
    if (!term.literal &&
        (term.name == "comment" || term.name == "space" || term.name == "newline")) {
        ++ignored;
        return true;
    }
    bool bad = !term.literal && term.name == "invalid";
    if (!parser) {
        low = token.symbol == a.literal("lair");
        if (!low && token.symbol != a.literal("air")) {
            failure =
                Failure{token, bad ? "lexical" : "header", {a.literal("air"), a.literal("lair")}};
            return false;
        }
        parser.emplace(low);
        counts.resize(table(low).rules.size());
    }
    if (!token.bytes.empty())
        ++tokens;
    auto state = parser->advance(token, [this](const Step& step) { record(step); });
    high_water = std::max(high_water, parser->height());
    if (state == Stack::Result::Error || state == Stack::Result::Depth) {
        failure = Failure{token,
                          bad                             ? "lexical"
                          : state == Stack::Result::Depth ? "depth"
                                                          : "syntax",
                          parser->expected()};
        return false;
    }
    return true;
}
void Stream::feed(string_view chunk) {
    if (finished)
        throw std::invalid_argument("feed after finish");
    if (chunk.size() >= std::numeric_limits<size_t>::max() - bytes)
        throw std::invalid_argument("input size overflow");
    bytes += chunk.size();
    if (!failure)
        scanner.feed(chunk, [this](Lexeme item) { return token(item); });
}
void Stream::finish() {
    if (finished)
        return;
    if (!failure)
        scanner.finish([this](Lexeme item) { return token(item); });
    finished = true;
}
string Stream::error_json() const {
    if (!failure)
        return "null";
    auto& t = failure->token;
    string out = "{\"reason\":" + json_string(failure->reason);
    out += ",\"range\":" + range_json(t.bytes);
    out += ",\"line\":" + std::to_string(t.at.line);
    out += ",\"column\":" + std::to_string(t.at.column);
    out += ",\"found\":" + json_string(lex.alphabet.label(t.symbol));
    out += ",\"expected\":" + labels(lex.alphabet, failure->expected);
    return out + "}";
}
string Stream::trace_json() const {
    string out = "[";
    for (auto& step : trace) {
        if (out.size() > 1)
            out += ',';
        out += "{\"state\":" + std::to_string(step.state);
        out += ",\"lookahead\":" + json_string(lex.alphabet.label(step.lookahead));
        out += ",\"range\":" + range_json(step.range);
        switch (step.action.kind) {
        case ActionKind::Shift:
            out += ",\"shift\":" + std::to_string(step.action.target);
            break;
        case ActionKind::Reduce:
            out += ",\"reduce\":" + std::to_string(step.action.target);
            break;
        case ActionKind::Accept:
            out += ",\"accept\":true";
            break;
        }
        out += '}';
    }
    return out + "]";
}
string Stream::report() const {
    string out = "{\"status\":" + json_string(failure    ? "rejected"
                                              : finished ? "accepted"
                                                         : "pending");
    out += ",\"language\":" + (parser ? json_string(low ? "lair" : "air") : "null");
    out += ",\"bytes\":" + std::to_string(bytes);
    if (!failure)
        out += ",\"pendingBytes\":" + std::to_string(scanner.pending());
    out += ",\"tokens\":" + std::to_string(tokens);
    out += ",\"trivia\":" + std::to_string(ignored);
    out += ",\"maxShiftHeight\":" + std::to_string(high_water);
    out += ",\"steps\":" + std::to_string(steps);
    out += ",\"error\":" + error_json();
    if (parser) {
        out += ",\"state\":" + std::to_string(parser->state());
        out += ",\"reductions\":{";
        bool first = true;
        for (size_t i = 0; i < counts.size(); ++i) {
            if (!counts[i])
                continue;
            if (!first)
                out += ',';
            first = false;
            out += json_string(std::to_string(i)) + ":" + std::to_string(counts[i]);
        }
        out += "}";
    }
    if (trace_limit) {
        out += ",\"trace\":" + trace_json();
        out += ",\"omitted\":" + std::to_string(steps - trace.size());
    }
    return out + "}\n";
}
string audit(string_view text) {
    Stream stream(512);
    stream.feed(text);
    stream.finish();
    Source source(text);
    Lexer lexer(source);
    Prediction predictor;
    bool prefix = true;
    for (;;) {
        auto token = lexer.next();
        if (prefix)
            prefix = predictor.accept(token.tag, source.text(token.span));
        if (token.tag == Tag::Eof)
            break;
    }
    auto lexical = !source.failed();
    prefix &= lexical;
    Source ordinary(text);
    Parser(ordinary, Product::SyntaxOnly).module();
    bool valid = !ordinary.failed();
    auto flag = [](bool value) { return value ? string("true") : string("false"); };
    string result = "{\"agree\":" + flag(valid == prefix && valid == stream.valid());
    result += ",\"lexer\":" + flag(lexical) + ",\"predictive\":" + flag(prefix) +
              ",\"recursive\":" + flag(valid);
    result += ",\"diagnostics\":" + dump_diagnostics(ordinary);
    return result + ",\"lr\":" + stream.report() + "}\n";
}
} // namespace air4::syntax::spec
