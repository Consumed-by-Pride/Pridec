#include "syntax/names.hpp"
#include "syntax/read.hpp"
#include "syntax/repair.hpp"
#include <cassert>
#include <fstream>
#include <iostream>
#include <map>
#include <random>
using namespace air4;
using namespace air4::syntax;
namespace {
std::map<string, size_t> coverage;
size_t samples = 0;
void compare(const Snapshot& changed) {
    ++samples;
    auto fresh = Snapshot::parse(string(changed.text()));
    auto& update = changed.last_update();
    coverage[string(update.production)]++;
    auto a = changed.tree();
    auto b = fresh->tree();
    if (a != b) {
        std::cerr << "Mismatch in " << update.production << " at " << samples << ": "
                  << json_string(changed.text()) << '\n';
        std::abort();
    }
    const auto& list = changed.tokens();
    auto pred = predict(changed, list.size() - 1);
    bool clean = !pred.blocked && pred.state.complete();
    // A malformed comment is trivia to the predictor but not to the scanner.
    bool lexical = false;
    for (auto& d : changed.input().diagnostics())
        lexical |= d.code.starts_with('L');
    if (!lexical && clean != changed.valid()) {
        std::cerr << "Prediction mismatch: " << json_string(changed.text()) << '\n';
        std::abort();
    }
}
void one(const Snapshot& doc, Span range, string_view insert, string_view expected = {}) {
    Change change{range, insert};
    auto next = doc.edit({&change, 1});
    if (!expected.empty() && next->last_update().production != expected) {
        std::cerr << expected << " expected, got " << next->last_update().production << ": "
                  << next->text() << '\n';
        std::abort();
    }
    compare(*next);
}
void replace(const Snapshot& doc, string_view original, string_view insert,
             string_view expected = {}) {
    auto pos = doc.text().find(original);
    assert(pos != string_view::npos);
    one(doc, {pos, pos + original.size()}, insert, expected);
}
void branches() {
    auto air = Snapshot::parse(
        "air 4.0;\nmodule @m {\n def @foo(%x:i8)->i8 as ^r {\n let %z = add(%x,0:i8);\n if 1:i1 { "
        "< %z | ^r > } else {jump ^ok(%x);}\n }\n def @tail()->i8 as ^k {trap;}\n}\n");
    assert(air->valid());
    replace(*air, "add", "mul", "token");
    replace(*air, "%x:i8", "%x:i8, %other:i1", "parameters");
    replace(*air, "add(%x,0:i8)", "call @tail()", "air.binding");
    replace(*air, "%z |", "2:i8 |", "cut");
    replace(*air, "(%x);", "(%x, 1:i1);", "air.body");
    replace(*air, "%x);", "%x, 1:i1);", "air.body");
    one(*air, {air->text().find("%x);"), air->text().find("%x);") + 2}, "%x,1:i1", "arguments");
    replace(*air, "@tail()", "@tail(%a:i8)", "air.function");
    replace(*air, "4.0", "4.00", "lines");
    replace(*air, "%z |", "1: |", "lines");
    replace(*air, "\n", "\r\n", "token");
    auto low = Snapshot::parse("lair 4.0; module @m {fn @a(%x:i8)->i8 {^entry: %v=add %x,1:i8;ret "
                               "%v;} fn @b()->i8 {^entry:trap;}}");
    replace(*low, "add %x,1", "call @b()", "lair.binding");
    replace(*low, "ret %v;", "jump ^k(); ^k(): ret 0;", "lair.cfg");
    replace(*low, "@b()->", "@b(%p:i8)->", "lair.function");
    replace(*low, "^entry", "^mismatch");
    auto faulty = Snapshot::parse("//\xff\n\nair 4.0;\nmodule @m {\r\n}\n\n");
    replace(*faulty, "@m", "@other", "lines");
    replace(*faulty, "\xff", "ok", "lines");
    auto suppressed = Snapshot::parse(string(100, '?') + "\n\nabc\n");
    replace(*suppressed, "abc", "abc", "file");
    auto tiny = Snapshot::parse("air 4.0; module @m{def @f()->i8 as ^r{{}}}");
    replace(*tiny, "{{}}", "{trap;}");
}
void random_edits(std::mt19937& rng, string text) {
    auto base = Snapshot::parse(text);
    assert(base->valid());
    const string_view samples[] = {"",       "\r",     "\n",   "\r\n", "//abc", "//",    " ",
                                   "let",    "%hey",   "@foo", "}",    "(",     ")",     "i16",
                                   "0",      "255:i8", "👋",   "⟨",    "\xc2",  "\xff",  "trap;",
                                   "^entry", "{}",     "1:i1", "\t",   "\r\r",  "\n//\n"};
    for (unsigned i = 0; i < 600; ++i) {
        size_t start = rng() % (text.size() + 1);
        size_t end = start + std::min<size_t>(text.size() - start, rng() % 6);
        auto value = samples[rng() % std::size(samples)];
        one(*base, {start, end}, value);
    }
    for (unsigned trial = 0; trial < 240; ++trial) {
        std::map<size_t, string_view> positions;
        for (unsigned j = 0; j < 2 + rng() % 5; ++j) {
            // Draw the position and value in a fixed order: evaluation order
            // inside an overloaded subscript assignment is unspecified.
            auto offset = rng() % (text.size() + 1);
            auto value = trial % 2 ? " " : samples[rng() % std::size(samples)];
            positions[offset] = value;
        }
        vector<Change> edits;
        for (auto [offset, value] : positions)
            edits.push_back({{offset, offset}, value});
        compare(*base->edit(edits));
    }
    for (unsigned trial = 0; trial < 30; ++trial) {
        Document doc(text);
        for (unsigned i = 0; i < 12; ++i) {
            auto length = doc.get().text().size();
            size_t start = rng() % (length + 1);
            size_t end = start + std::min<size_t>(length - start, rng() % 4);
            auto value = samples[rng() % std::size(samples)];
            Change edit{{start, end}, value};
            doc.apply(i, {&edit, 1});
            compare(doc.get());
        }
    }
}
} // namespace
int main() {
    branches();
    std::mt19937 rng(401);
    for (auto path :
         {"examples/tick.air", "examples/guard.air", "examples/sum.air", "../LAIR/examples/guard.lair",
          "../LAIR/examples/tick.lair", "../LAIR/examples/sum.lair"}) {
        std::ifstream file(path);
        string text((std::istreambuf_iterator<char>(file)), {});
        random_edits(rng, text);
    }
    assert(coverage["batch"] > 0);
    {
        auto base = Snapshot::parse("air 4.0; module @m { def @f()->i8 as ^r { if 1:i1 { <1:i8|^r> "
                                    "} else { <2:i8|^r> } } }");
        assert(base->valid());
        auto a = base->text().find("<1:i8|^r>"), b = base->text().find("<2:i8|^r>");
        auto cond = base->text().find("if 1") + 3;
        vector<Change> edits{
            {{{cond, cond + 1}, "0"}, {{a, a + 8}, "<3:i8|^r>"}, {{b, b + 8}, "<4:i8|^r>"}}};
        auto changed = base->edit(edits);
        compare(*changed);
        assert(changed->text().find("<3:i8|^r>") != string::npos &&
               changed->text().find("<4:i8|^r>") != string::npos);
    }
    {
        auto base = Snapshot::parse("air 4.0; module @m { def @f()->i8 as ^r { let %x = "
                                    "add(1:i8,2:i8); let %y = add(3:i8,4:i8); <%x|^r> } }");
        auto a = base->text().find("add(1"), b = base->text().find("add(3");
        vector<Change> edits{{{{a + 4, a + 5}, "7"}, {{b + 4, b + 5}, "9"}}};
        auto changed = base->edit(edits);
        compare(*changed);
    }
    for (const auto& [kind, count] : coverage)
        std::cout << kind << ":" << count << " ";
    std::cout << "\n" << samples << " incremental vs fresh + predictive parser checks: PASS\n";
}
