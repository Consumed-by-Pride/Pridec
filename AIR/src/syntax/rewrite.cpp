#include "parser.hpp"
#include "pattern.hpp"
#include "stream.hpp"
namespace air4::syntax::pattern {
namespace {
string describe(const Snapshot& doc, const Program& program, const Results& result) {
    string output = "{\"limited\":";
    output += result.limited ? "true" : "false";
    output += ",\"matches\":[";
    for (auto& match : result.matches) {
        if (&match != &result.matches.front())
            output += ',';
        output += "{\"node\":" + std::to_string(match.node);
        output += ",\"range\":" + range_json(bytes(doc, match.range));
        output += ",\"captures\":{";
        bool first = true;
        for (size_t i = 0; i < program.variables.size(); ++i) {
            auto& v = program.variables[i];
            if (v.name == "_")
                continue;
            if (!first)
                output += ',';
            first = false;
            auto range = bytes(doc, match.captures[i].value());
            output += json_string(v.name) + ":{\"kind\":" + json_string(sort_name(v.sort));
            output += ",\"range\":" + range_json(range) + "}";
        }
        output += "}}";
    }
    return output + "]}\n";
}
class Replacement {
    const Snapshot& doc;
    const Program& program;
    struct Segment {
        string_view text;
        std::optional<size_t> variable;
    };
    vector<Segment> segments;
    static constexpr size_t byte_limit = 32 * 1024 * 1024;
    size_t remaining = byte_limit;
    void append(string& output, string_view text) {
        if (text.size() > remaining)
            throw std::invalid_argument("rewrite exceeds 32 MiB");
        output += text;
        remaining -= text.size();
    }
    string render(const Match& m) {
        string output;
        for (auto& part : segments) {
            if (!part.variable) {
                append(output, part.text);
                continue;
            }
            auto range = bytes(doc, m.captures[*part.variable].value());
            append(output, range.slice(doc.text()));
        }
        return output;
    }
    void check_fragment(string_view text) const {
        Source source(text);
        Trace trace;
        vector<Token> tokens;
        Parser(source, Product::SyntaxOnly, &trace, &tokens).standalone(program.production);
        if (source.failed())
            throw std::invalid_argument("replacement is not a " + string(program.production) +
                                        ": " + source.render());
    }
    void check_comments(string_view changed) const {
        Source source(changed);
        Lexer lexer(source);
        size_t next = 0;
        auto comment = [&]() -> std::optional<string_view> {
            while (next < doc.tokens().size()) {
                auto id = next++;
                if (doc.tokens()[id].tag == Tag::Comment)
                    return doc.lexeme(id);
            }
            return {};
        };
        for (;;) {
            auto t = lexer.next();
            if (t.tag == Tag::Eof)
                break;
            if (t.tag == Tag::Comment && comment() != source.text(t.span))
                throw std::invalid_argument("rewrite changes comment text or order");
        }
        if (comment())
            throw std::invalid_argument("rewrite removes a comment");
    }

  public:
    Replacement(const Snapshot& doc, const Program& program, string_view text)
        : doc(doc), program(program) {
        for (auto& piece : scan(text)) {
            if (!piece.hole) {
                segments.push_back({piece.text, {}});
                continue;
            }
            auto id = program.id(piece.text);
            if (!id || piece.text == "_")
                invalid(piece.source.begin, "unknown or anonymous replacement variable");
            if (piece.sort && *piece.sort != program.variables[*id].sort)
                invalid(piece.source.begin, "replacement capture kind changed");
            segments.push_back({{}, id});
        }
    }
    string apply(const Results& results) {
        if (results.limited)
            throw std::invalid_argument("partial search cannot be rewritten");
        if (results.matches.empty())
            throw std::invalid_argument("pattern has no matches");
        string output;
        size_t cursor = 0;
        for (auto& m : results.matches) {
            auto range = bytes(doc, m.range);
            if (range.begin < cursor)
                throw std::invalid_argument("overlapping matches; narrow the pattern");
            append(output, doc.text().substr(cursor, range.begin - cursor));
            auto text = render(m);
            check_fragment(text);
            output += text;
            cursor = range.end;
        }
        append(output, doc.text().substr(cursor));
        check_comments(output);
        // Fragment validity alone cannot prevent a trailing comment from
        // consuming its neighbour. Re-lex the actual bytes in context.
        Source source(output);
        Parser(source, Product::SyntaxOnly).module();
        if (source.failed())
            throw std::invalid_argument("rewrite failed in context: " + source.render());
        spec::Stream stream;
        stream.feed(output);
        stream.finish();
        if (!stream.valid())
            throw std::logic_error("rewrite rejected by specification parser");
        return output;
    }
};
} // namespace
string query(const Snapshot& doc, string_view production, string_view source,
             std::optional<string_view> replacement) {
    if (!doc.valid())
        throw std::invalid_argument("structural matching requires valid syntax");
    Program program(production, source);
    auto result = Matcher(doc, program).search();
    if (!replacement)
        return describe(doc, program, result);
    return Replacement(doc, program, *replacement).apply(result);
}
} // namespace air4::syntax::pattern
