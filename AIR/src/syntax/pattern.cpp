#include "pattern.hpp"
#include "parser.hpp"
namespace air4::syntax::pattern {
namespace {
// Compile with genuine syntax productions. Substitute each hole with a
// minimal representative, then require its exact extent in the trace.
// Matching uses source offsets, not magic names in the user's program.
string_view representative(Sort sort, bool low) {
    switch (sort) {
    case Sort::Local:
    case Sort::Value:
        return "%v";
    case Sort::Global:
        return "@f";
    case Sort::Destination:
        return "^k";
    case Sort::Number:
        return "0";
    case Sort::Type:
        return "i8";
    case Sort::Opcode:
        return "add";
    case Sort::Arguments:
        return low ? "(0)" : "(0:i8)";
    case Sort::Parameters:
        return "(%v: i8)";
    case Sort::Body:
        if (!low)
            return "{trap;}";
        break;
    case Sort::Edge:
        return "^k()";
    case Sort::Operation:
        return "call @f()";
    }
    throw std::invalid_argument("unavailable capture in this language: " + string(sort_name(sort)));
}
bool structured(Sort sort) {
    return sort == Sort::Body || sort == Sort::Edge || sort == Sort::Operation ||
           sort == Sort::Arguments || sort == Sort::Parameters;
}
struct Hole {
    size_t variable;
    Span bytes;
    size_t position;
};
struct Compiler {
    Program& program;
    string sample;
    vector<Hole> holes;
    size_t declare(const Piece& piece) {
        auto existing = program.id(piece.text);
        if (existing && piece.text != "_") {
            if (piece.sort && program.variables[*existing].sort != *piece.sort)
                invalid(piece.source.begin, "inconsistent capture kind");
            return *existing;
        }
        if (program.variables.size() >= 128)
            invalid(piece.source.begin, "too many variables");
        program.variables.push_back({piece.text, piece.sort.value_or(Sort::Value)});
        return program.variables.size() - 1;
    }
    void instantiate(string_view source) {
        for (auto& piece : scan(source)) {
            if (!piece.hole) {
                sample += piece.text;
                continue;
            }
            auto id = declare(piece);
            auto start = sample.size();
            sample += representative(program.variables[id].sort, program.low);
            holes.push_back({id, {start, sample.size()}, piece.source.begin});
        }
    }
    size_t validate(const vector<Token>& tokens, const Trace& trace, const Index& index,
                    size_t start, const Hole& hole) {
        auto sort = program.variables[hole.variable].sort;
        size_t limit = start + 1;
        auto owner = index.token(start).owner;
        const auto& n = trace.all().at(owner);
        if (structured(sort)) {
            auto want = sort == Sort::Body         ? string_view("air.body")
                        : sort == Sort::Edge       ? string_view("edge")
                        : sort == Sort::Arguments  ? string_view("arguments")
                        : sort == Sort::Parameters ? string_view("parameters")
                                                   : string_view("operation");
            bool kind = n.kind == want ||
                        (sort == Sort::Operation && (n.kind == "binary" || n.kind == "call"));
            if (!kind || n.first != start)
                invalid(hole.position, "capture does not cover a complete " +
                                           string(sort_name(sort)) + " production");
            limit = n.limit;
        } else if (sort == Sort::Value && (n.kind == "reference" || n.kind == "literal") &&
                   n.first == start) {
            limit = n.limit;
        }
        if (tokens[start].span.begin != hole.bytes.begin ||
            tokens[limit - 1].span.end != hole.bytes.end)
            invalid(hole.position, "capture splits a token or production");
        return limit;
    }
    void compile() {
        Source input(sample);
        vector<Token> tokens;
        Trace trace;
        Parser(input, Product::SyntaxOnly, &trace, &tokens).standalone(program.production);
        if (input.failed())
            throw std::invalid_argument("invalid pattern after substitution: " + input.render());
        Index index(tokens, trace);
        program.root = trace.all().at(1).kind;
        size_t hole = 0;
        for (size_t i = 0; i < tokens.size() - 1;) {
            const auto& token = tokens[i];
            if (hole < holes.size() && token.span.end > holes[hole].bytes.begin) {
                auto& next = holes[hole++];
                auto limit = validate(tokens, trace, index, i, next);
                program.code.push_back({token.tag, {}, next.variable});
                i = limit;
            } else {
                if (!trivia(token.tag))
                    program.code.push_back({token.tag, string(input.text(token.span)), {}});
                ++i;
            }
        }
        if (hole != holes.size())
            invalid(holes[hole].position, "capture swallowed by template");
    }
};
} // namespace
std::optional<size_t> Program::id(string_view name) const {
    for (size_t i = 0; i < variables.size(); ++i)
        if (variables[i].name == name)
            return i;
    return {};
}
Program::Program(string_view name, string_view source)
    : production(name), low(name.starts_with("lair.")) {
    Compiler compiler{*this, {}, {}};
    compiler.instantiate(source);
    compiler.compile();
}
} // namespace air4::syntax::pattern
