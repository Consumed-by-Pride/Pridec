#include "read.hpp"
#include "lexer.hpp"
#include "parser.hpp"

namespace air4 {
Module read(std::string_view input) {
    syntax::Source source(input);
    auto module = syntax::Parser(source).module();
    if (source.failed())
        throw std::invalid_argument(source.render());
    return module;
}

namespace syntax {
string inspect(string_view input, View view) {
    Source source(input);
    vector<Token> stream;
    Trace trace;
    if (view == View::Diagnostics) {
        Parser(source, Product::SyntaxOnly).module();
        return dump_diagnostics(source);
    }
    if (view == View::Tokens)
        stream = Lexer(source).collect();
    else
        Parser(source, Product::SyntaxOnly, &trace, &stream).module();
    if (view == View::Recover)
        return dump_tree(source, stream, trace, true);
    if (source.failed())
        throw std::invalid_argument(source.render());
    if (view == View::Tokens)
        return dump_tokens(source, stream);
    return dump_tree(source, stream, trace);
}
} // namespace syntax
} // namespace air4
