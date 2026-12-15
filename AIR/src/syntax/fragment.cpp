#include "parser.hpp"
#include "read.hpp"

namespace air4::syntax {
void Parser::fragment_rule(string_view kind) {
    Function context;
    if (kind == "air.body" && !low)
        body(context);
    else if (kind == "lair.cfg" && low)
        blocks(context);
    else if (kind == "parameters")
        parameters();
    else if (kind == "arguments")
        arguments();
    else if (kind == "cut" && !low) {
        End end;
        cut(end);
    } else if (kind == (low ? "lair.function" : "air.function"))
        function();
    else if (kind == (low ? "lair.binding" : "air.binding")) {
        // In a body, bindings() diagnoses a missing let before entering
        // binding(). An independent fragment has no enclosing body.
        if (!low && !at(Tag::Let))
            expected(Tag::Let);
        binding();
    } else
        throw std::logic_error("unsupported reparse boundary");
}

// An incremental candidate must start and end on the original token
// boundaries. No recovery, leading trivia or trailing trivia is allowed.
bool Parser::fragment(string_view kind, bool lair, size_t depth) {
    if (build_ir || !trace)
        throw std::logic_error("fragment requires syntax trace only");
    low = lair;
    enclosing_bodies = depth;
    try {
        fragment_rule(kind);
    } catch (const Recover&) {
        return false;
    }
    if (!at(Tag::Eof) || source.failed())
        return false;
    const auto& nodes = trace->all();
    if (nodes.empty())
        return false;
    auto& root = nodes.front();
    return root.kind == kind && root.first == 0 && root.limit == input.index() &&
           root.subtree_end == nodes.size();
}

namespace {
// Public fragment names always select both a dialect and a production.
// No user-provided string is ever used as a borrowed trace node kind.
struct Entry {
    string_view name;
    string_view production;
};
constexpr Entry boundaries[] = {
    {"air.function", "air.function"},   {"air.body", "air.body"},
    {"air.binding", "air.binding"},     {"air.cut", "cut"},
    {"air.arguments", "arguments"},     {"air.parameters", "parameters"},
    {"lair.function", "lair.function"}, {"lair.cfg", "lair.cfg"},
    {"lair.binding", "lair.binding"},   {"lair.arguments", "arguments"},
    {"lair.parameters", "parameters"}};
} // namespace

void Parser::standalone(string_view name) {
    if (build_ir || !trace)
        throw std::logic_error("standalone production needs a trace");
    low = name.starts_with("lair.");
    trace->open("fragment", 0);
    try {
        string_view shared;
        for (auto entry : boundaries) {
            if (name == entry.name)
                shared = entry.production;
        }
        if (!shared.empty())
            fragment_rule(shared);
        else if (name == "air.value" || name == "lair.arg")
            value();
        else if (name == "air.type" || name == "lair.type")
            type();
        else if (name == "air.operation") {
            Binding b;
            operation(b);
        } else if (name == "lair.instr") {
            Rule instruction(*this, "lair.instruction");
            Binding b;
            operation(b);
            separator(Tag::Colon, "before LAIR instruction type");
            type();
        } else if (name == "lair.term") {
            End e;
            terminator(e);
        } else if (name == "lair.edge")
            edge();
        else if (name == "lair.entry" || name == "lair.block")
            block(name == "lair.entry");
        else
            throw std::invalid_argument("unknown fragment production");
        if (!at(Tag::Eof))
            error("P070", "unexpected trailing input after fragment");
    } catch (const Recover&) {
        // Preserve the prefix and the unparsed tail, just like module().
    }
    finish_trace();
}

string inspect_fragment(string_view production, string_view input) {
    Source source(input);
    Trace trace;
    vector<Token> tokens;
    Parser(source, Product::SyntaxOnly, &trace, &tokens).standalone(production);
    return dump_tree(source, tokens, trace, true);
}
} // namespace air4::syntax
