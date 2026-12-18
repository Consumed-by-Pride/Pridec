#include "air4_stream.h"
#include "syntax/parser.hpp"
#include "syntax/predict.hpp"
#include "syntax/stream.hpp"
#include "syntax/witness.hpp"
#include <cassert>
#include <cstdlib>
#include <iostream>
#include <random>
using namespace air4::syntax;
using namespace air4::syntax::spec;
using air4::string;
namespace {
size_t checks = 0;
bool compare(string_view input, size_t stride) {
    Source source(input);
    Parser(source, Product::SyntaxOnly).module();
    Stream reader(15);
    for (size_t i = 0; i < input.size(); i += stride)
        reader.feed(input.substr(i, stride));
    reader.finish();
    Source raw(input);
    Lexer scanner(raw);
    Prediction state;
    bool ok = true;
    for (;;) {
        auto t = scanner.next();
        ok = ok && state.accept(t.tag, raw.text(t.span));
        if (t.tag == Tag::Eof)
            break;
    }
    ok &= !raw.failed();
    if (reader.valid() == source.failed() || ok != reader.valid()) {
        std::cerr << json_string(input) << "\n" << reader.report() << "\n" << source.render();
        std::abort();
    }
    if (reader.issue())
        assert(reader.issue()->token.bytes.end <= input.size());
    ++checks;
    return reader.valid();
}
void split(string_view input) {
    Stream whole(1024);
    whole.feed(input);
    whole.finish();
    auto report = whole.report();
    for (size_t i = 0; i <= input.size(); ++i) {
        Stream pieces(1024);
        pieces.feed(input.substr(0, i));
        pieces.feed("");
        pieces.feed(input.substr(i));
        pieces.finish();
        assert(pieces.report() == report);
        ++checks;
    }
    compare(input, 1);
}
void abi() {
    air4_stream* stream = nullptr;
    assert(air4_stream_open(1, nullptr) == AIR4_INVALID);
    assert(air4_stream_open(65537, &stream) == AIR4_INVALID);
    assert(air4_stream_feed(nullptr, "", 0) == AIR4_INVALID);
    assert(air4_stream_finish(nullptr) == AIR4_INVALID);
    assert(air4_stream_report(nullptr, nullptr) == AIR4_INVALID);
    assert(!stream);
    assert(!air4_stream_open(1, &stream));
    assert(air4_stream_feed(stream, nullptr, 0) == AIR4_INVALID);
    char* out = nullptr;
    assert(!air4_stream_feed(stream, "air 4.0;", 8));
    assert(!air4_stream_report(stream, &out));
    assert(string_view(out).contains("pending"));
    std::free(out);
    assert(!air4_stream_finish(stream));
    assert(!air4_stream_finish(stream));
    assert(air4_stream_feed(stream, "", 0) == AIR4_INVALID);
    assert(!air4_stream_report(stream, &out));
    air4_stream_close(stream);
    assert(string_view(out).contains("rejected"));
    std::free(out);
    assert(air4_stream_report(nullptr, &out) == AIR4_INVALID);
    std::free(out);
}
void negative() {
    bool bad_dialect = false, bad_state = false, large_state = false;
    try {
        grammar_report("unknown", "");
    } catch (const std::invalid_argument&) {
        bad_dialect = true;
    }
    try {
        grammar_report("air", "not-a-state");
    } catch (const std::invalid_argument&) {
        bad_state = true;
    }
    try {
        grammar_report("air", "99999999");
    } catch (const std::invalid_argument&) {
        large_state = true;
    }
    assert(bad_dialect && bad_state && large_state);
    bool unknown_literal = false, unknown_category = false;
    try {
        lexicon().alphabet.literal("not-a-literal");
    } catch (const std::invalid_argument&) {
        unknown_literal = true;
    }
    try {
        lexicon().alphabet.category("not-a-category");
    } catch (const std::invalid_argument&) {
        unknown_category = true;
    }
    assert(unknown_literal && unknown_category);
    auto valid_air = audit("air 4.0;module @m{def @f()->i8 as ^r{<1:i8|^r>}}");
    assert(valid_air.contains("\"agree\":true") && valid_air.contains("\"accepted\""));
    auto valid_lair = audit("lair 4.0;module @m{fn @f()->i8{^entry:ret 1;}}");
    assert(valid_lair.contains("\"agree\":true") && valid_lair.contains("\"language\":\"lair\""));
    auto invalid = audit("air 4.0;module @m{def @f()->i8 as ^r{?}}");
    assert(invalid.contains("\"agree\":true") && invalid.contains("\"rejected\""));
    Stream completed;
    completed.finish();
    bool rejected_feed = false;
    try {
        completed.feed("x");
    } catch (const std::invalid_argument&) {
        rejected_feed = true;
    }
    assert(rejected_feed);
    for (auto bad :
         {"x=;", "x=\";", "x=\"\";", "x=@;", "x=undefined;", "x=x;", "x=[\"a\"];x=\"b\";",
          "x={[\"a\"]};", "x=\"Z\" … \"A\";", "x=(\"a\";", "x=\"a\""}) {
        try {
            Book book("", bad);
            assert(false);
        } catch (const std::invalid_argument&) {
        }
    }
    try {
        Book ambiguous("", "file=\"air\" | \"air\";");
        Table nope(lexicon().alphabet, ambiguous);
        assert(false);
    } catch (const std::invalid_argument& e) {
        assert(string_view(e.what()).contains("conflict"));
    }
}
} // namespace
int main() {
    negative();
    abi();
    std::mt19937 random(71208);
    string start = "air 4.0;module @M {def @f(%x:i8)->i8 as ^r{";
    split("//🫖\r\n" + start + "⟨0:i8|^r⟩}}//€");
    split(start + "trap;}}//\xf0\x90\x80");
    split(start + "<1:i8|^r>}}");
    split(start + "//\xe2\x82\ntrap;}}");
    split("lair 4.0;module @M{fn @f()->i8{^entry:ret 12;}}");
    for (bool low : {true, false}) {
        auto& g = table(low);
        Witnesses witnesses(g);
        assert(!witnesses.catalogue().empty());
        for (size_t state = 0; state < g.size(); ++state)
            assert(!g.inspect(state).empty());
        for (size_t i = 0; i < g.rules.size(); ++i) {
            auto text = witnesses.example(i);
            assert(compare(text, 1));
            for (size_t j = 0; j < text.size(); ++j) {
                auto damaged = text;
                damaged.erase(j, 1);
                compare(damaged, 3);
                damaged = text;
                damaged[j] = char(random());
                compare(damaged, random() % 7 + 1);
            }
        }
    }
    for (unsigned c = 0; c < 256; ++c) {
        auto byte = string(1, static_cast<char>(c));
        compare(start + "trap;}}//" + byte, 1);
        compare(start + byte + "trap;}}", 1);
    }
    for (unsigned depth : {4095, 4096}) {
        string text = start;
        for (unsigned i = 0; i < depth; ++i)
            text += "if %x {";
        text += "trap;";
        for (unsigned i = 0; i < depth; ++i)
            text += "}else{trap;}";
        assert(compare(text + "}}", 7) == (depth == 4095));
    }
    assert(compare(start + "<" + string(1000000, '8') + ":i8|^r>}}//" + string(1000000, 'z'), 7));
    std::cout << checks << " DFA/LR chunk, mutation and parser agreement checks: PASS\n";
}
