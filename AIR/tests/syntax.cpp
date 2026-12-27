#include "syntax/cursor.hpp"
#include "syntax/diff.hpp"
#include "syntax/document.hpp"
#include "syntax/ebnf.hpp"
#include "syntax/equiv.hpp"
#include "syntax/index.hpp"
#include "syntax/guard.hpp"
#include "syntax/lint.hpp"
#include "syntax/lexer.hpp"
#include "syntax/lr.hpp"
#include "syntax/metrics.hpp"
#include "syntax/names.hpp"
#include "syntax/parser.hpp"
#include "syntax/pattern.hpp"
#include "syntax/rename.hpp"
#include "syntax/reindent.hpp"
#include "syntax/semantic.hpp"
#include "syntax/space.hpp"
#include "syntax/witness.hpp"
#include <cassert>
#include <fstream>
#include <iostream>
#include <random>

using namespace air4;
using namespace air4::syntax;

static size_t cases;
static bool probe(string_view text) {
    ++cases;
    Source source(text);
    vector<Token> stream;
    Trace trace;
    auto m = Parser(source, Product::Module, &trace, &stream).module();
    Source lexical(text);
    auto direct = Lexer(lexical).collect();
    assert(direct.size() == stream.size());
    Source query(text);
    auto empty = Parser(query, Product::SyntaxOnly).module();
    assert(empty.functions.empty() && empty.name.empty());
    assert(dump_diagnostics(query) == dump_diagnostics(source));
    size_t offset = 0;
    size_t index = 0;
    for (auto t : stream) {
        auto independent = direct[index++];
        assert(independent.tag == t.tag && independent.span.begin == t.span.begin &&
               independent.span.end == t.span.end);
        assert(t.span.begin == offset && t.span.end <= text.size());
        assert(t.tag == Tag::Eof || t.span.end > offset);
        offset = t.span.end;
    }
    assert(offset == text.size() && stream.back().tag == Tag::Eof);

    Index navigation(stream, trace, source.failed());
    for (size_t i = 0; i < stream.size(); ++i) {
        const auto& leaf = navigation.token(i);
        const auto& parent = trace.all().at(leaf.owner);
        assert(parent.first <= i && i < parent.limit);
        if (leaf.partner) {
            const auto& other = navigation.token(*leaf.partner);
            assert(other.partner == i && other.owner == leaf.owner);
        }
    }
    if (source.failed()) {
        assert(m.functions.empty() && m.name.empty());
        assert(source.diagnostics().size() <= 33);
        for (const auto& d : source.diagnostics()) {
            assert(d.span.begin <= d.span.end && d.span.end <= text.size());
            if (d.fix)
                assert(d.fix->span.end <= text.size());
        }
    } else {
        assert(!m.name.empty());
    }
    try {
        auto compact = read(text);
        assert(!source.failed());
        assert(m.low == compact.low && m.name == compact.name);
        assert(m.functions.size() == compact.functions.size());
    } catch (const std::invalid_argument& error) {
        assert(source.failed() && source.render() == error.what());
    }
    return !source.failed();
}
static void utility_coverage() {
    assert(air4::abi::protect([] {}) == AIR4_OK);
    assert(air4::abi::protect([] { throw 7; }) == AIR4_INTERNAL);
    assert(air4::abi::protect([] { throw std::invalid_argument("bad request"); }) == AIR4_INVALID);
    assert(spec::table(false).size() > 0);
    const string terminal = string(1, char{34}) + "a" + char{34};
    const string tiny_source = "root = " + terminal + ";";
    spec::Book tiny_grammar(tiny_source, "");
    assert(tiny_grammar.rule("root").name == "root");
    bool unknown_rule = false, deep_grouping = false, undefined_rule = false;
    bool unproductive_rule = false, nullable_repetition = false;
    try {
        (void)tiny_grammar.rule("absent");
    } catch (const std::invalid_argument&) {
        unknown_rule = true;
    }
    string deep = "root = " + string(65, '(') + terminal + string(65, ')') + ";";
    try {
        spec::Book invalid(deep, "");
    } catch (const std::invalid_argument&) {
        deep_grouping = true;
    }
    try {
        spec::Book invalid("root = missing;", "");
    } catch (const std::invalid_argument&) {
        undefined_rule = true;
    }
    try {
        spec::Book invalid("root = root;", "");
    } catch (const std::invalid_argument&) {
        unproductive_rule = true;
    }
    try {
        spec::Book invalid("root = { [ " + terminal + " ] };", "");
    } catch (const std::invalid_argument&) {
        nullable_repetition = true;
    }
    assert(unknown_rule && deep_grouping && undefined_rule && unproductive_rule && nullable_repetition);
    assert(spec::grammar_report("air", "0").find("state") != string::npos);
    bool bad_dialect = false;
    try {
        (void)spec::grammar_report("other", "");
    } catch (const std::invalid_argument&) {
        bad_dialect = true;
    }
    bool bad_state = false;
    try {
        (void)spec::grammar_report("air", "12x");
    } catch (const std::invalid_argument&) {
        bad_state = true;
    }
    assert(bad_dialect && bad_state);
    const string quote(1, char{34});
    const string range_grammar = "file = " + quote + "a" + quote + " … " + quote + "z" + quote + ";";
    spec::Book ranged(range_grammar, "");
    bool parser_range_rejected = false;
    try {
        spec::Alphabet alphabet;
        spec::Rules invalid(alphabet, ranged);
    } catch (const std::invalid_argument&) {
        parser_range_rejected = true;
    }
    assert(parser_range_rejected);
    bool no_fragment_trace = false, unsupported_boundary = false, no_standalone_trace = false;
    try {
        Source input("");
        Parser parser(input, Product::SyntaxOnly);
        parser.fragment("air.body", false, 0);
    } catch (const std::logic_error&) {
        no_fragment_trace = true;
    }
    try {
        Source input("");
        Trace trace;
        Parser parser(input, Product::SyntaxOnly, &trace);
        parser.fragment("not-a-reparse-boundary", false, 0);
    } catch (const std::logic_error&) {
        unsupported_boundary = true;
    }
    try {
        Source input("");
        Parser parser(input, Product::SyntaxOnly);
        parser.standalone("air.value");
    } catch (const std::logic_error&) {
        no_standalone_trace = true;
    }
    assert(no_fragment_trace && unsupported_boundary && no_standalone_trace);
    bool invalid_pattern_byte = false;
    try {
        (void)pattern::scan(string(1, static_cast<char>(0xff)));
    } catch (const std::invalid_argument&) {
        invalid_pattern_byte = true;
    }
    assert(invalid_pattern_byte);
    for (string_view word : {"zzzzzz", "supercalifragilistic"}) {
        const string malformed = "air 4.0; " + string(word) + " @m {}";
        Source input(malformed);
        Parser(input, Product::SyntaxOnly).module();
        assert(input.failed());
        assert(input.render().find("did you mean") == string::npos);
    }
    assert(category(Tag::Eof) == "eof" && category(Tag::Integer) == "integer");
    assert(describe(Tag::Eof) == "end of file");
    assert(describe(Tag::Integer) == "unsigned decimal literal");
    assert(describe(Tag::Bad) == "invalid");
    assert(scalar_size("") == 0);
    assert(scalar_size("A") == 1 && unicode_description("A") == "U+0041");
    bool no_error_reason = false, valid_error_reason = false;
    try {
        utf8_error("");
    } catch (const std::logic_error&) {
        no_error_reason = true;
    }
    try {
        utf8_error("A");
    } catch (const std::logic_error&) {
        valid_error_reason = true;
    }
    assert(no_error_reason && valid_error_reason);
    const std::vector<std::pair<std::string, std::string>> malformed = {
        {string("\x80", 1), "continuation byte"},
        {string("\xc0\x80", 2), "overlong"},
        {string("\xf5\x80\x80\x80", 4), "exceeds U+10FFFF"},
        {string("\xe2\x82", 2), "truncated"},
        {string("\xe2(\xa1", 3), "expected continuation"},
        {string("\xed\xa0\x80", 3), "surrogate"}};
    for (const auto& [bytes, expected] : malformed) {
        assert(scalar_size(bytes) == 0);
        assert(utf8_error(bytes).find(expected) != string::npos);
    }
    assert(json_string(string("a\"\\\n\xff", 5)) == "\"a\\\"\\\\\\u000a\\ufffd\"");
    bool invalid_description = false;
    try {
        unicode_description(string_view("\xff", 1));
    } catch (const std::logic_error&) {
        invalid_description = true;
    }
    assert(invalid_description);

    const string sample = "air 4.0; module @m {pub def @f()->i8 as ^r {<0:i8|^r>}}";
    auto document = Snapshot::parse(sample);
    assert(document->valid() && !document->low());
    assert(document->text() == sample && !document->tokens().empty() && !document->nodes().empty());
    bool reindent_limit = false, spacing_limit = false;
    try {
        (void)reindent(*document, 2, 1);
    } catch (const std::invalid_argument&) {
        reindent_limit = true;
    }
    try {
        SpaceOptions options;
        options.limit = 1;
        (void)normalize_space(*document, options);
    } catch (const std::invalid_argument&) {
        spacing_limit = true;
    }
    assert(reindent_limit && spacing_limit);
    assert(document->last_update().production == "file");
    const auto tokens = semantic_tokens(*document);
    assert(tokens.find("\"kind\":\"modifier\"") != string::npos);
    assert(document->extent(0).end == sample.size());
    const auto function_byte = sample.find("@f");
    const auto function_token = document->locate(function_byte);
    assert(document->lexeme(function_token) == "@f");
    const auto renamed = rename_symbol(*document, function_byte, "@renamed");
    assert(renamed.find("@renamed") != string::npos);
    auto rename_rejected = [&](size_t byte, string_view name) {
        try {
            (void)rename_symbol(*document, byte, name);
        } catch (const std::invalid_argument&) {
            return true;
        }
        return false;
    };
    assert(rename_rejected(sample.find("module"), "@x"));
    assert(rename_rejected(function_byte, "@f"));
    assert(rename_rejected(function_byte, "%x"));
    assert(rename_rejected(function_byte, "@bad name"));
    assert(rename_rejected(function_byte, "@a@b"));
    assert(rename_rejected(function_byte, string(1025, '@')));
    assert(rename_rejected(sample.find("0:i8"), "@fresh"));
    const string unresolved_source =
        "air 4.0;module @m{def @f()->i8 as ^r{"
        "let %x=add(%missing,%other);<%x|^r>}}";
    auto unresolved_document = Snapshot::parse(unresolved_source);
    Names unresolved_names(*unresolved_document);
    assert(unresolved_names.unresolved_list().size() == 2);
    assert(unresolved_names.outline().find("\"unresolved\":[") != string::npos);
    auto invalid_rename_document = Snapshot::parse("air 4.0;module @m{");
    bool malformed_rename_rejected = false;
    try {
        (void)rename_symbol(*invalid_rename_document, 0, "@fresh");
    } catch (const std::invalid_argument&) {
        malformed_rename_rejected = true;
    }
    assert(malformed_rename_rejected);
    assert(document->leaf(function_token).owner < document->nodes().size());
    assert(document->function_at(function_token));
    Prediction completed_prediction;
    for (size_t i = 0; i + 1 < document->tokens().size(); ++i)
        assert(completed_prediction.accept(document->tokens()[i].tag, document->lexeme(i)));
    assert(completed_prediction.complete());
    const auto eof = document->tokens().size() - 1;
    assert(completed_prediction.accept(Tag::Eof, document->lexeme(eof)));
    assert(!completed_prediction.accept(Tag::Air, "air"));
    bool beyond_eof_rejected = false;
    try {
        (void)predict(*document, document->tokens().size());
    } catch (const std::logic_error&) {
        beyond_eof_rejected = true;
    }
    assert(beyond_eof_rejected);
    bool invalid_role_rejected = false;
    try {
        (void)Expectation{Tag::Air, static_cast<Role>(255)}.label();
    } catch (const std::logic_error&) {
        invalid_role_rejected = true;
    }
    assert(invalid_role_rejected);
    assert(document->ancestor(document->leaf(function_token).owner, "air.function"));
    assert(!document->child(0, "no-such-field"));
    const auto point = document->point_at(function_byte);
    assert(point.row == 0 && point.units == function_byte);
    assert(document->byte_at({0, function_byte}) == function_byte);
    assert(!document->ancestor(0, "missing-kind"));
    bool empty_transaction = false, outside_transaction = false, overlap_transaction = false;
    try {
        (void)document->edit({});
    } catch (const std::invalid_argument&) {
        empty_transaction = true;
    }
    try {
        const vector<Change> outside{{{sample.size() + 1, sample.size() + 1}, "x"}};
        (void)document->edit(outside);
    } catch (const std::invalid_argument&) {
        outside_transaction = true;
    }
    try {
        const vector<Change> overlap{{{1, 4}, "x"}, {{3, 5}, "y"}};
        (void)document->edit(overlap);
    } catch (const std::invalid_argument&) {
        overlap_transaction = true;
    }
    assert(empty_transaction && outside_transaction && overlap_transaction);
    const string batch_source =
        "air 4.0; module @batch {def @f(%x:i8)->i8 as ^r {"
        "let %a=add(%x,1:i8);let %b=mul(%x,2:i8);<0:i8|^r>}}";
    auto batch_document = Snapshot::parse(batch_source);
    assert(batch_document->valid());
    const auto first_digit = batch_source.find("1:i8");
    const auto second_digit = batch_source.find("2:i8");
    const vector<Change> invalid_batch{{{first_digit, first_digit + 1}, "@"},
                                       {{second_digit, second_digit + 1}, "@"}};
    auto fallback_document = batch_document->edit(invalid_batch);
    assert(!fallback_document->valid() && fallback_document->text().find('@') != string_view::npos);
    const string duplicate_source =
        "air 4.0; module @dup {def @f()->i8 as ^a {<0:i8|^a>} "
        "def @f()->i8 as ^b {<0:i8|^b>}}";
    auto duplicate_document = Snapshot::parse(duplicate_source);
    Names duplicate_names(*duplicate_document);
    assert(duplicate_names.outline().find("\"duplicate\":true") != string::npos);
    const string collision_source =
        "air 4.0; module @collision {def @f()->i8 as ^a {<0:i8|^a>} "
        "def @g()->i8 as ^b {<0:i8|^b>} "
        "def @use()->i8 as ^r {let %x=call @g();<%x|^r>}}";
    auto collision_document = Snapshot::parse(collision_source);
    assert(collision_document->valid());
    bool collision_rejected = false;
    try {
        (void)rename_symbol(*collision_document, collision_source.find("@f"), "@g");
    } catch (const std::invalid_argument&) {
        collision_rejected = true;
    }
    assert(collision_rejected);
    const string call_source =
        "air 4.0; module @sig {def @id(%x:i8)->i8 as ^r {<%x|^r>} "
        "def @use()->i8 as ^r {let %v = call @id(1:i8); <%v|^r>}}";
    auto call_document = Snapshot::parse(call_source);
    assert(call_document->valid());
    const auto renamed_callee = rename_symbol(
        *call_document, call_source.find("@id", call_source.find("call")), "@identity");
    assert(renamed_callee.find("@identity") != string::npos);
    const auto renamed_parameter = rename_symbol(
        *call_document, call_source.find("%x"), "%item");
    assert(renamed_parameter.find("%item") != string::npos);
    const auto renamed_result = rename_symbol(
        *call_document, call_source.find("%v"), "%value");
    assert(renamed_result.find("%value") != string::npos);
    const auto renamed_consumer = rename_symbol(
        *call_document, call_source.find("^r", call_source.find("@use")), "^done");
    assert(renamed_consumer.find("^done") != string::npos);
    const auto call_metrics = measure(*call_document);
    assert(call_metrics.calls == 1 && call_metrics.bindings == 1);
    auto low_document = Snapshot::parse("lair 4.0; module @m {fn @f()->i8 {^entry: ret 0;}}");
    assert(low_document->valid() && measure(*low_document).blocks == 1);
    auto broken_document = Snapshot::parse("air 4.0; module @m {def @f()->i8 as ^r {let %x=;}}");
    assert(!broken_document->valid() && measure(*broken_document).errors > 0);
    auto stray_type_document = Snapshot::parse("air 4.0; i8");
    const auto stray_semantics = semantic_tokens(*stray_type_document);
    assert(stray_semantics.find("\"text\":\"i8\",\"kind\":\"type\"") != string::npos);
    const string spacing_source =
        "air 4.0;module @m{def @f(%x:i8)->i8 as ^r{let %v=add(%x,1:i8);<%v|^r>}}";
    auto spacing_document = Snapshot::parse(spacing_source);
    SpaceOptions compact_options;
    compact_options.space_after_commas = false;
    compact_options.tight_colons = false;
    compact_options.around_arrows = false;
    compact_options.around_equal = false;
    compact_options.around_bar = false;
    const auto compact_spacing = normalize_space(*spacing_document, compact_options);
    assert(compact_spacing.text != spacing_source && Snapshot::parse(compact_spacing.text)->valid());
    for (size_t invalid_limit : {size_t{0}, size_t{129}}) {
        bool rejected_limit = false;
        try {
            (void)lint(*document, invalid_limit);
        } catch (const std::invalid_argument&) {
            rejected_limit = true;
        }
        assert(rejected_limit);
    }
    assert(lint(*document, 128).find("syntaxValid") != string::npos);
    const string incomplete_param_source =
        "air 4.0; module @m {def @f(%x)->i8 as ^r {<0:i8|^r>}}";
    auto incomplete_param_document = Snapshot::parse(incomplete_param_source);
    Names incomplete_param_names(*incomplete_param_document);
    const auto incomplete_function = incomplete_param_document->locate(incomplete_param_source.find("@f"));
    assert(!incomplete_param_names.definition(incomplete_function)->arity);
    const string missing_parameter_list_source =
        "air 4.0;module @m{def @f->i8 as ^r{<0:i8|^r>}}";
    auto missing_parameter_list_document = Snapshot::parse(missing_parameter_list_source);
    Names missing_parameter_list_names(*missing_parameter_list_document);
    const auto missing_parameter_function =
        missing_parameter_list_document->locate(missing_parameter_list_source.find("@f"));
    assert(!missing_parameter_list_names.definition(missing_parameter_function)->arity);
    const string incomplete_join_source =
        "air 4.0;module @m{def @f()->i8 as ^r{join ^k(%p:i8){trap;}";
    auto incomplete_join_document = Snapshot::parse(incomplete_join_source);
    Names incomplete_join_names(*incomplete_join_document);
    const auto incomplete_join_parameter = incomplete_join_document->locate(incomplete_join_source.find("%p"));
    assert(!incomplete_join_document->valid() &&
           incomplete_join_names.definition(incomplete_join_parameter));
    auto empty_names_document = Snapshot::parse("air 4.0;module @m{}");
    Names empty_names(*empty_names_document);
    assert(empty_names.candidates(Role::Callee, 0, "@", 4).empty());
    auto detached_call_document = Snapshot::parse("@f(");
    Names detached_call_names(*detached_call_document);
    assert(signature_help(*detached_call_document, detached_call_names,
                          detached_call_document->locate(3)) == "null");
    const string incomplete_scope_source =
        "air 4.0;module @m{def @f()->i8 as ^r{let %x=add(1:i8,2:i8);   ";
    auto incomplete_scope_document = Snapshot::parse(incomplete_scope_source);
    assert(!incomplete_scope_document->valid());
    Names incomplete_scope_names(*incomplete_scope_document);
    const auto eof_token = incomplete_scope_document->tokens().size() - 1;
    const auto trailing_candidates = incomplete_scope_names.candidates(
        Role::Operand, eof_token, "%x", 4);
    assert(trailing_candidates.size() == 1 &&
           trailing_candidates.front() == incomplete_scope_document->locate(incomplete_scope_source.find("%x")));
    const string damaged_boundary_source =
        "air 4.0;module @m{def @f()->i8 as ^r{let %x=add(1:i8,2:i8); "
        "def @g()->i8 as ^s{<0:i8|^s>}}";
    auto damaged_boundary_document = Snapshot::parse(damaged_boundary_source);
    Names damaged_boundary_names(*damaged_boundary_document);
    const auto later_function = damaged_boundary_document->locate(damaged_boundary_source.find("@g"));
    assert(damaged_boundary_names.candidates(Role::Operand, later_function, "%x", 4).empty());
    Names call_names(*call_document);
    const auto argument = call_document->locate(call_source.find("1:i8"));
    const auto help = signature_help(*call_document, call_names, argument);
    assert(help != "null" && help.find("\"active\":true") != string::npos);
    const auto callee = call_document->locate(call_source.find("@id", call_source.find("call")));
    const auto id_declaration = call_document->locate(call_source.find("@id"));
    const auto callees = call_names.candidates(Role::Callee, callee, "@id", 4);
    assert(callees.size() == 1 && callees.front() == id_declaration);
    const auto parameter_use = call_document->locate(call_source.find("%x", call_source.find("<%x")));
    const auto operands = call_names.candidates(Role::Operand, parameter_use, "%x", 4);
    assert(operands.size() == 1 && operands.front() == call_document->locate(call_source.find("%x")));
    assert(call_names.candidates(Role::Receiver, parameter_use, "^r", 4).size() == 1);
    assert(call_names.candidates(Role::Plain, parameter_use, "", 4).empty());
    assert(call_names.candidates(Role::Callee, callee, "@", 0).empty());
    const string pair_source =
        "air 4.0; module @pair {def @pair(%a:i8,%b:i8)->i8 as ^r {<%a|^r>} "
        "def @use()->i8 as ^r {let %v=call @pair(1:i8,2:i8);<%v|^r>}}";
    auto pair_document = Snapshot::parse(pair_source);
    assert(pair_document->valid());
    Names pair_names(*pair_document);
    const auto second_argument = pair_document->locate(pair_source.find("2:i8"));
    const auto pair_help = signature_help(*pair_document, pair_names, second_argument);
    assert(pair_help.find("\"argument\":1") != string::npos &&
           pair_help.find("\"active\":true") != string::npos);
    const string join_source =
        "air 4.0;module @m{def @f(%x:i8,%c:i1)->i8 as ^r{"
        "join ^k(%p:i8){if %c{<%p|^r>} else {<%x|^r>}} in {jump ^k(%x);}}}";
    auto join_document = Snapshot::parse(join_source);
    assert(join_document->valid());
    Names join_names(*join_document);
    const auto jump_target = join_document->locate(join_source.find("^k", join_source.find("jump")));
    const auto join_decl = join_document->locate(join_source.find("^k"));
    const auto jumps = join_names.candidates(Role::JumpTarget, jump_target, "^k", 4);
    assert(jumps.size() == 1 && jumps.front() == join_decl);
    const auto renamed_join = rename_symbol(*join_document, join_source.find("^k"), "^loop");
    assert(renamed_join.find("^loop") != string::npos);
    const auto jump_argument = join_document->locate(join_source.find("%x", join_source.find("jump")));
    const auto join_help = signature_help(*join_document, join_names, jump_argument);
    assert(join_help.find("\"name\":\"^k\"") != string::npos &&
           join_help.find("\"arity\":1") != string::npos);
    const string primitive_source =
        "air 4.0; module @prim {def @f(%x:i8)->i8 as ^r {let %y=add(%x,1:i8);<%y|^r>}}";
    auto primitive_document = Snapshot::parse(primitive_source);
    Names primitive_names(*primitive_document);
    assert(signature_help(*primitive_document, primitive_names,
                          primitive_document->locate(primitive_source.find("%x", primitive_source.find("add")))) ==
           "null");
    const string entry_call_source =
        "lair 4.0; module @m {fn @f(%c:i1)->i8 {"
        "^entry: br %c, ^entry(), ^exit(); ^exit(): ret 0;}}";
    auto entry_call_document = Snapshot::parse(entry_call_source);
    assert(entry_call_document->valid());
    Names entry_call_names(*entry_call_document);
    const auto empty_args = entry_call_document->locate(entry_call_source.find(")", entry_call_source.find("^entry:")));
    assert(signature_help(*entry_call_document, entry_call_names, empty_args) == "null");
    Document revisions(sample);
    bool stale_revision = false;
    try {
        revisions.apply(1, {});
    } catch (const std::invalid_argument&) {
        stale_revision = true;
    }
    assert(stale_revision);
    const auto module_name = sample.find("@m");
    const vector<Change> module_edit{{{module_name, module_name + 2}, "@n"}};
    revisions.apply(0, module_edit);
    assert(revisions.revision() == 1 && revisions.get().valid());
    assert(revisions.get().text().find("module @n") != string_view::npos);
    assert(revisions.status().find("\"revision\":1") != string::npos);
    check_equivalent(*document, "air 4.0; // trivia\nmodule @m {pub def @f()->i8 as ^r {<0:i8|^r>}}");
    size_t invariant_failures = 0;
    const string same_shape_other_name =
        "air 4.0; module @n {pub def @f()->i8 as ^r {<0:i8|^r>}}";
    for (auto candidate : {string_view("not a module"),
                           string_view("air 4.0; module @m {def @f()->i8 as ^r {<0:i8|^r>}}"),
                           string_view(same_shape_other_name)}) {
        try {
            check_equivalent(*document, candidate);
        } catch (const std::logic_error&) {
            ++invariant_failures;
        }
    }
    assert(invariant_failures == 3);
    bool trace_requires_archive = false;
    try {
        Source input("");
        Trace trace;
        Parser invalid(input, Product::Module, &trace);
    } catch (const std::logic_error&) {
        trace_requires_archive = true;
    }
    assert(trace_requires_archive);
    for (size_t limit : {size_t{0}, size_t{129}}) {
        try {
            lint(*document, limit);
            assert(false);
        } catch (const std::invalid_argument&) {
        }
    }

    Source empty("");
    Cursor cursor(empty);
    assert(cursor.current().tag == Tag::Eof && cursor.ahead() == Tag::Eof);
    bool past_eof = false, too_far = false, nonempty_archive = false;
    try {
        cursor.advance();
    } catch (const std::logic_error&) {
        past_eof = true;
    }
    try {
        cursor.ahead(256);
    } catch (const std::logic_error&) {
        too_far = true;
    }
    try {
        vector<Token> archive{{Tag::Eof, {0, 0}}};
        Cursor invalid(empty, &archive);
    } catch (const std::logic_error&) {
        nonempty_archive = true;
    }
    assert(past_eof && too_far && nonempty_archive);

    Source reports("text");
    for (size_t i = 0; i < 40; ++i)
        reports.report("T", {i % 4, i % 4}, "diagnostic");
    assert(reports.full() && reports.stop_before(4));
    assert(reports.diagnostics().size() == 33);
}
static void index_invariant_coverage() {
    auto rejected = [](const vector<Token>& tokens, const Trace& trace) {
        try {
            Index invalid(tokens, trace);
        } catch (const std::logic_error&) {
            return true;
        }
        return false;
    };
    for (auto [tag, owner] : {std::pair{Tag::Global, "odd-global"},
                              std::pair{Tag::Destination, "odd-destination"},
                              std::pair{Tag::Local, "odd-local"}}) {
        Trace trace;
        auto root = trace.open(owner, 0);
        trace.close(root, 1);
        assert(rejected({Token{tag, {0, 1}}}, trace));
    }
    Trace empty_root;
    (void)empty_root.open("root", 0); // An unclosed trace must not be indexed.
    assert(rejected({}, empty_root));
    Trace no_root;
    assert(rejected({}, no_root));

    Trace overlapping;
    auto root = overlapping.open("root", 0);
    auto first = overlapping.open("child", 1);
    overlapping.close(first, 3);
    auto second = overlapping.open("sibling", 2);
    overlapping.close(second, 4);
    overlapping.close(root, 4);
    assert(rejected({Token{Tag::Space, {0, 1}}, Token{Tag::Space, {1, 2}},
                     Token{Tag::Space, {2, 3}}, Token{Tag::Space, {3, 4}}},
                    overlapping));

    Trace unpaired;
    root = unpaired.open("root", 0);
    unpaired.close(root, 1);
    assert(rejected({Token{Tag::RightBrace, {0, 1}}}, unpaired));
    Source bytes("ab");
    bool discontinuous_tokens = false, unconsumed_text = false;
    try {
        (void)dump_tokens(bytes, {Token{Tag::Word, {1, 2}}});
    } catch (const std::logic_error&) {
        discontinuous_tokens = true;
    }
    try {
        (void)dump_tokens(bytes, {Token{Tag::Word, {0, 1}}});
    } catch (const std::logic_error&) {
        unconsumed_text = true;
    }
    assert(discontinuous_tokens && unconsumed_text);
    Trace missing;
    root = missing.open("root", 0);
    missing.close(root, 1);
    assert(rejected({Token{Tag::LeftBrace, {0, 1}}}, missing));
}
static void diff_coverage() {
    auto same = compare_text("a b", "a b");
    assert(!same.limited && same.edits.empty() && same.distance == 0);
    auto inserted = compare_text("a b", "a x b");
    auto deleted = compare_text("a x b", "a b");
    assert(!inserted.edits.empty() && inserted.edits[0].before.empty());
    assert(!deleted.edits.empty() && deleted.edits[0].after.empty());
    auto replaced = compare_text("a b c", "a B c");
    assert(!replaced.limited && replaced.distance == 1);
    string many, other;
    for (size_t i = 0; i < 300; ++i) {
        many += "a ";
        other += "z ";
    }
    auto broad = compare_text(many, other);
    assert(!broad.edits.empty()); // large differing middle uses the exact hunk fallback
    auto big_insert = compare_text("p " + many, "p " + other + many);
    auto big_delete = compare_text("p " + other + many, "p " + many);
    assert(!big_insert.edits.empty() && !big_delete.edits.empty());
    string excessive;
    for (size_t i = 0; i < 4097; ++i)
        excessive += "x ";
    auto limited = compare_text(excessive, excessive + "y ");
    assert(limited.limited && limited.edits.size() == 1);
    auto distant = compare_text("", many);
    assert(distant.limited && distant.distance > 512);
    bool bad_utf8 = false;
    try {
        compare_text(string_view("\xff", 1), "x");
    } catch (const std::invalid_argument&) {
        bad_utf8 = true;
    }
    assert(bad_utf8);

    auto ours_unchanged = merge_text("a b c", "a b c", "A b c");
    auto theirs_unchanged = merge_text("a b c", "A b c", "a b c");
    assert(ours_unchanged.clean && ours_unchanged.text == "A b c");
    assert(theirs_unchanged.clean && theirs_unchanged.text == "A b c");
    auto disjoint = merge_text("a b c", "A b c", "a b C");
    assert(disjoint.clean && disjoint.text == "A b C");
    auto shared = merge_text("a b c", "A b c", "A b C");
    assert(shared.clean && shared.text == "A b C");
    auto same_anchor = merge_text("a b", "a x b", "a y b");
    assert(!same_anchor.clean && !same_anchor.conflicts.empty());
    auto conflict = merge_text("a b", "A b", "B b");
    assert(!conflict.clean && !conflict.conflicts.empty());
    auto insertion_overlap = merge_text("a b c", "a b x c", "a BC");
    assert(!insertion_overlap.clean && !insertion_overlap.conflicts.empty());
    auto fallback = merge_text(excessive, excessive + "y ", excessive + "z ");
    assert(fallback.limited && !fallback.clean && fallback.conflicts.size() == 1);
}
static void mutations(const char* path, std::mt19937& rng) {
    std::ifstream file(path);
    string input((std::istreambuf_iterator<char>(file)), {});
    assert(probe(input));
    for (size_t i = 0; i < input.size(); ++i) {
        probe(string_view(input).substr(0, i));
        probe(string(input).erase(i, 1));
    }
    constexpr string_view alphabet = "^@%{},;:=()<>|/\n\r\t012abc";
    for (int i = 0; i < 1000; ++i) {
        string s = input;
        for (unsigned n = rng() % 6 + 1; n; --n) {
            size_t pos = rng() % s.size();
            s[pos] = alphabet[rng() % alphabet.size()];
        }
        probe(s);
    }
}
int main() {
    utility_coverage();
    index_invariant_coverage();
    diff_coverage();
    assert(!probe("air 4.0;module @m{def @f()->i8 as ^r{br 1,^b(),^b();}}"));
    assert(!probe("air 4.0;module @m{def @f()->i8 as ^r{ret 0;}}"));
    assert(!probe("air 4.0;module @m{def @f()->i8 as ^r{^entry:trap;}}"));
    assert(!probe("lair 4.0;module @m{fn @f()->i8{^entry:if 1 {ret 0;}}}"));
    assert(!probe("lair 4.0;module @m{fn @f()->i8{^entry:join ^k(){trap;} ret 0;}}"));
    assert(!probe("lair 4.0;module @m{fn @f()->i8{^entry:<0|^entry>;}}"));
    std::mt19937 rng(314159);
    for (auto path :
         {"examples/tick.air", "examples/sum.air", "examples/guard.air", "../LAIR/examples/tick.lair",
          "../LAIR/examples/sum.lair", "../LAIR/examples/guard.lair"})
        mutations(path, rng);
    for (int i = 0; i < 1000; ++i) {
        string s(rng() % 160, ' ');
        for (auto& c : s)
            c = char(rng());
        probe(s);
    }
    string start = "air 4.0; module @m {def @f()->i1 as ^k ";
    string body = "{trap;}";
    for (int i = 0; i < 4095; ++i)
        body = "{if 1:i1 " + body + " else {trap;}}";
    assert(probe(start + body + "}"));
    assert(!probe(start + "{if 1:i1 " + body + " else {trap;}}}"));
    string blocks = "lair 4.0; module @m {fn @f()->i1 {^entry: trap;";
    for (int i = 0; i < 5000; ++i)
        blocks += "^b" + std::to_string(i) + "():ret 0;";
    assert(probe(blocks + "}}"));
    // Exercise a full window at every EOF boundary and resynchronization
    // through trivia and malformed edges without retaining the argument list.
    string broken =
        "lair 4.0; module @m {fn @f()->i1 {^entry: ret ; ^a //a\r\n( //b\n%p //c\n:i8): trap;}}";
    for (size_t i = 0; i <= broken.size(); ++i)
        probe(string_view(broken).substr(0, i));
    for (unsigned i = 0; i < 256; ++i) {
        string byte(1, static_cast<char>(i));
        probe(start + "{<0:i1|^k>}}//" + byte + "\n");
        probe(start + "{<" + byte + ":i1|^k>}}");
    }
    assert(!probe(start + "{if 1:i1 {trap;} else {" + string(10000, '?')));
    assert(!probe(start + "{let %x = call @foo(" + string(10000, '(') + ";trap;}}"));
    assert(probe(start + "{<" + string(65536, '9') + ":i1|^k>}}"));
    auto owned = read(string("air 4.0; module @m {def @foo()->i8 as ^k {<255:i8|^k>}}"));
    assert(owned.functions[0].blocks[0].end.value.text == "255");
    // A syntax-only parse never copies an operator's TEXT out of the buffer, so
    // instruction arity must be decided by the operator TOKEN. It was decided by
    // the name, which is empty here, so the one three-operand operator per
    // surface — LAIR's scaled `addr %p, %i, 8` and AIR's `select(%c, %a, %b)` —
    // parsed as an invalid binary and every query built on this product
    // (`air4 diagnostics`, `metrics`, `explain`, `complete`) reported an error
    // for a program `air4 check` accepted.
    for (auto [text, ok] :
         {std::pair{"lair 4.0;module @m{fn @f(%p:ptr,%i:i64)->ptr{^entry:%q = addr %p, %i, 8 : ptr; ret %q;}}",
                    true},
          std::pair{"lair 4.0;module @m{fn @f(%c:i1,%a:i64)->i64{^entry:%s = select %c, %a, %a : i64; ret %s;}}",
                    true},
          std::pair{"air 4.0;module @m{def @f(%c:i1,%a:i32)->i32 as ^k{let %s = select(%c, 0:i32, %a); <%s | ^k>}}",
                    true},
          std::pair{"lair 4.0;module @m{fn @f(%p:ptr,%i:i64)->ptr{^entry:%q = addr %p, %i, 8, 2 : ptr; ret %q;}}",
                    false},
          std::pair{"air 4.0;module @m{def @f(%c:i1,%a:i32)->i32 as ^k{let %s = select(%c, 0:i32, %a, %a); <%s | ^k>}}",
                    false}}) {
        Source query(text);
        Parser(query, Product::SyntaxOnly).module();
        ++cases;
        assert(!query.failed() == ok);
    }
    // The same product must also SAY the same thing about a missing
    // annotation: the message names the operator, which that parse never
    // copies as text.
    for (auto [text, wanted] :
         {std::pair{"air 4.0;module @m{def @f(%p:ptr)->i64 as ^k{let %x = vload(%p) i64; <%x | ^k>}}",
                    "before vload result type"},
          std::pair{"air 4.0;module @m{def @f(%p:ptr)->i64 as ^k{let %x = load(%p) i64; <%x | ^k>}}",
                    "before load result type"},
          std::pair{"air 4.0;module @m{def @f(%x:i32)->i64 as ^k{let %y = sext(%x) i64; <%y | ^k>}}",
                    "before conversion result type"}}) {
        Source query(text);
        Parser(query, Product::SyntaxOnly).module();
        ++cases;
        assert(query.failed());
        assert(query.render().find(wanted) != string::npos);
    }
    std::cout << cases << " syntax partition, recovery and tree probes: PASS\n";
}
