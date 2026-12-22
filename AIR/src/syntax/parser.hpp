#pragma once
#include "cursor.hpp"
#include "tree.hpp"
#include <initializer_list>

namespace air4::syntax {
// A failed rule unwinds only to a known grammar boundary. No recovery path
// is permitted to construct a public partial module.
struct Recover {};

enum class Product { Module, SyntaxOnly };

class Parser {
    Source& source;
    Cursor input;
    bool build_ir;
    Trace* trace;
    bool low = false;
    Span language;
    size_t braces = 0;
    size_t enclosing_bodies = 0;

    size_t open(string_view kind);
    void close(size_t node);
    class Rule {
        Parser& p;
        size_t index;

      public:
        Rule(Parser& p, string_view kind) : p(p), index(p.open(kind)) {}
        Rule(const Rule&) = delete;
        Rule& operator=(const Rule&) = delete;
        ~Rule() { p.close(index); }
    };

    const Token& here() const { return input.current(); }
    Tag tag() const { return here().tag; }
    bool at(Tag t) const { return tag() == t; }
    bool exhausted() const { return source.stop_before(here().span.begin); }
    bool done() const { return at(Tag::Eof) || exhausted(); }
    Location position() const { return source.position(here().span.begin); }
    string_view word() const { return source.text(here().span); }
    Tag lookahead() { return input.ahead(); }
    Token take();
    string take_text();
    bool eat(Tag tag);
    Token need(Tag tag);
    bool recover_item();
    bool list_follower(bool params) const;
    bool can_insert_close(Tag closing);
    void expect_close(Tag tag, const Token& opener);
    void semicolon();
    void arrow();
    void separator(Tag tag, string_view context);
    string name(Tag tag, string_view role);
    [[noreturn]] void error(string_view code, string message, std::optional<Related> note = {},
                            std::optional<Fix> fix = {});
    [[noreturn]] void expected(Tag tag);
    [[noreturn]] void suggest(string_view code, string message, std::initializer_list<Tag> choices);
    [[noreturn]] void unknown_operation();
    [[noreturn]] void unknown_end();
    [[noreturn]] void wrong_language(string_view construct, string_view replacement);
    void missing(Tag t, string_view reason);
    bool at_boundary();
    void skip_binding(size_t start);
    void skip_block(size_t start);
    void skip_function(size_t start);

    // Set by parameters() when its list ended in `...`; read by function()
    // immediately after the call.
    bool last_variadic = false;

    void header();
    void declarations(Module& m);
    Function function();
    bool at_global_declaration();
    Global global_declaration();
    unsigned type();
    template <class Item> void list(bool params, Item parse_item);
    Params parameters();
    Value value();
    vector<Value> arguments();
    Edge edge();
    Binding binding();
    void operation(Binding& inst);
    void bindings(Block& block);
    void transfer(End& e);
    void cut(End& e);
    void branch(End& e);
    void terminator(End& end);
    void fragment_rule(string_view kind);
    void finish_trace();
    void blocks(Function& f);
    Block block(bool entry);
    void command(Block& b);
    void body(Function& f);

  public:
    explicit Parser(Source& source, Product product = Product::Module, Trace* trace = nullptr,
                    vector<Token>* archive = nullptr, Relex* replay = nullptr);
    void standalone(string_view production);
    Module module();
    bool fragment(string_view kind, bool lair, size_t depth);
};
} // namespace air4::syntax
