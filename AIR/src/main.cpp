#include "air4_syntax.h"
#include "facts.hpp"
#include "optimize.hpp"
#include "syntax/witness.hpp"
#include "version.hpp"
#include <algorithm>
#include <array>
#include <charconv>
#include <fstream>
#include <iostream>
#include <map>
#include <string>
#include <string_view>
#include <vector>

int run(int argc, char** argv) {
    std::string_view command = argc > 1 ? argv[1] : "";
    if (command == "--version" || command == "-V") {
        std::cout << "air4 (Pridec) " << air4::pride_version << '\n'
                  << "  AIR 4 reader, checker and lowering (ends at .lair)" << '\n';
        return 0;
    }
    if (command == "grammar" && (argc == 3 || argc == 4)) {
        std::cout << air4::syntax::spec::grammar_report(argv[2], argc == 4 ? argv[3] : "");
        return std::cout ? 0 : 2;
    }
    bool optimize_command = command == "optimize";
    bool optimize_air_command = command == "optimize-air";
    bool ops_command = command == "ops";
    bool facts_command = command == "facts";
    bool stats_command = command == "stats";
    // `lower`, `optimize` and `optimize-air` accept `-o OUT`: the emitted text
    // lands in that file instead of stdout, named `.lair`/`.air` by convention.
    std::string out_path;
    bool with_out = argc == 5 && std::string_view(argv[3]) == "-o" &&
                    (command == "lower" || optimize_command || optimize_air_command);
    if (with_out) {
        out_path = argv[4];
        argc = 3; // the optional pair replaces nothing else in validation
    }
    bool stream = command == "stream";
    bool audit = command == "audit";
    int action = command == "check"         ? AIR4_CHECK
                 : command == "fmt"         ? AIR4_FORMAT
                 : command == "lower"       ? AIR4_LOWER
                 : command == "tokens"      ? AIR4_TOKENS
                 : command == "tree"        ? AIR4_TREE
                 : command == "diagnostics" ? AIR4_DIAGNOSTICS
                 : command == "recover"     ? AIR4_RECOVER
                                            : -1;
    int query = command == "outline"    ? AIR4_DOC_OUTLINE
                : command == "repair"   ? AIR4_DOC_REPAIR
                : command == "complete" ? AIR4_DOC_COMPLETE
                : command == "lookup"   ? AIR4_DOC_LOOKUP
                : command == "explain"  ? AIR4_DOC_EXPLAIN
                : command == "summary"  ? AIR4_DOC_SUMMARY
                : command == "metrics"  ? AIR4_DOC_METRICS
                : command == "semantic" ? AIR4_DOC_SEMANTIC_TOKENS
                : command == "select"   ? AIR4_DOC_SELECTION_RANGE
                : command == "calls"    ? AIR4_DOC_CALL_GRAPH
                : command == "lint"     ? AIR4_DOC_LINT
                : command == "refs"     ? AIR4_DOC_REFERENCES
                : command == "unresolved" ? AIR4_DOC_UNRESOLVED_NAMES
                                           : -1;
    bool reindent_command = command == "reindent" && (argc == 3 || argc == 4);
    bool space_command = command == "space" && argc == 3;
    bool rename_command = command == "rename" && argc == 5;
    bool pattern = (command == "match" && argc == 5) || (command == "rewrite" && argc == 6);
    bool diff_command = command == "diff" && argc == 4;
    bool merge_command = command == "merge" && argc == 5;
    bool fragment = command == "fragment";
    bool sized = rename_command && argc == 5;
    bool point = command == "explain" || command == "lookup" || command == "complete" ||
                 command == "select" || command == "refs";
    if (!pattern && !sized && !facts_command && !reindent_command && !space_command &&
        !diff_command && !merge_command &&
        ((argc != 3 && !(argc == 4 && (point || fragment || diff_command))) ||
         (fragment && argc != 4) ||
         (action < 0 && query < 0 && !stream && !audit && !fragment && !optimize_command &&
          !optimize_air_command && !ops_command && !stats_command &&
          !rename_command && !facts_command && !diff_command && !merge_command &&
          !space_command))) {
        std::cerr
            << "usage: air4 --version\n"
               "       air4 check|fmt|tokens|tree|diagnostics|recover|outline|repair FILE|-\n"
               "       air4 lower FILE|- [-o OUT]\n"
               "       air4 complete|lookup|explain FILE|- [BYTE]\n"
               "       air4 summary|metrics|semantic|calls|lint|unresolved FILE|-\n"
               "       air4 select|refs FILE|- BYTE\n"
               "       air4 stream|audit FILE|-\n"
               "       air4 optimize|optimize-air FILE|- [-o OUT]\n"
               "       air4 ops|facts FILE|-\n"
               "       air4 stats FILE|-\n"
               "       air4 grammar air|lair [STATE]\n"
               "       air4 match FILE|- PRODUCTION PATTERN\n"
               "       air4 rewrite FILE|- PRODUCTION PATTERN REPLACEMENT\n"
               "       air4 rename FILE|- BYTE NEWNAME\n"
               "       air4 reindent FILE|- [WIDTH]\n"
               "       air4 space FILE|-\n"
               "       air4 diff FILE|- OTHER\n"
               "       air4 merge BASE|- OURS THEIRS\n"
               "       air4 fragment FILE|- PRODUCTION\n";
        return 2;
    }
    std::ifstream file;
    std::istream* input = &std::cin;
    if (std::string_view(argv[2]) != "-") {
        file.open(argv[2], std::ios::binary);
        if (!file) {
            std::cerr << argv[2] << ": cannot open file\n";
            return 2;
        }
        input = &file;
    }
    std::string text;
    std::array<char, 8192> buffer;
    std::optional<air4::syntax::spec::Stream> parser;
    if (stream)
        parser.emplace();
    while (input->read(buffer.data(), buffer.size()) || input->gcount())
        if (stream)
            parser->feed({buffer.data(), static_cast<size_t>(input->gcount())});
        else
            text.append(buffer.data(), input->gcount());
    if (input->bad() || !input->eof()) {
        std::cerr << argv[2] << ": read failed\n";
        return 2;
    }
    // One emit path for every command that can take `-o OUT`: write the file
    // when asked, otherwise stream to stdout.
    auto emit_result = [&](std::string_view body) -> int {
        if (!with_out) {
            std::cout << body << std::flush;
            return std::cout ? 0 : 2;
        }
        std::ofstream out(out_path, std::ios::binary | std::ios::trunc);
        if (!out) {
            std::cerr << out_path << ": cannot open for write\n";
            return 2;
        }
        out << body;
        if (!out) {
            std::cerr << out_path << ": write failed\n";
            return 2;
        }
        return 0;
    };
    if (stream) {
        parser->finish();
        std::cout << parser->report();
        return std::cout ? 0 : 2;
    }
    if (audit) {
        std::cout << air4::syntax::spec::audit(text);
        return std::cout ? 0 : 2;
    }
    char* result = nullptr;
    int code;
    if (rename_command) {
        air4_document* doc = nullptr;
        code = air4_doc_open(text.data(), text.size(), &doc);
        if (!code) {
            size_t byte = 0;
            std::string_view argument(argv[3]);
            auto parsed = std::from_chars(argument.data(), argument.data() + argument.size(), byte);
            if (parsed.ec != std::errc{} || parsed.ptr != argument.data() + argument.size()) {
                air4_doc_close(doc);
                std::cerr << "expected a nonnegative byte offset\n";
                return 2;
            }
            code = air4_doc_rename(doc, byte, argv[4], &result);
        }
        air4_doc_close(doc);
        if (code)
            std::cerr << argv[2] << ':' << (result ? result : "allocation failure") << '\n';
        else if (result)
            std::cout << result << std::flush;
        air4_free(result);
        return std::cout ? code : 2;
    }
    if (reindent_command) {
        size_t width = 2;
        if (argc == 4) {
            std::string_view argument(argv[3]);
            auto end = argument.data() + argument.size();
            auto parsed = std::from_chars(argument.data(), end, width);
            if (parsed.ec != std::errc{} || parsed.ptr != end) {
                std::cerr << "expected an indent width\n";
                return 2;
            }
        }
        air4_document* doc = nullptr;
        code = air4_doc_open(text.data(), text.size(), &doc);
        if (!code)
            code = air4_doc_reindent(doc, width, &result);
        air4_doc_close(doc);
        if (code)
            std::cerr << argv[2] << ':' << (result ? result : "allocation failure") << '\n';
        else if (result)
            std::cout << result << std::flush;
        air4_free(result);
        return std::cout ? code : 2;
    }
    if (command == "rename" && argc != 5) {
        std::cerr << "usage: air4 rename FILE|- BYTE NEWNAME\n";
        return 2;
    }
    if (command == "diff" && argc == 4) {
        std::ifstream other(argv[3], std::ios::binary);
        if (!other) {
            std::cerr << argv[3] << ": cannot open file\n";
            return 2;
        }
        std::string second((std::istreambuf_iterator<char>(other)),
                           std::istreambuf_iterator<char>());
        code = air4_diff(text.data(), text.size(), second.data(), second.size(), &result);
        if (code)
            std::cerr << argv[2] << ':' << (result ? result : "allocation failure") << '\n';
        else if (result)
            std::cout << result << std::flush;
        air4_free(result);
        return std::cout ? code : 2;
    }
    if (merge_command) {
        auto load = [](const char* path) {
            std::ifstream stream(path, std::ios::binary);
            if (!stream)
                return std::optional<std::string>{};
            return std::optional<std::string>{std::string((std::istreambuf_iterator<char>(stream)),
                                                          std::istreambuf_iterator<char>())};
        };
        auto side1 = load(argv[3]);
        auto side2 = load(argv[4]);
        if (!side1 || !side2) {
            std::cerr << (side1 ? argv[4] : argv[3]) << ": cannot open file\n";
            return 2;
        }
        code = air4_merge(text.data(), text.size(), side1->data(), side1->size(), side2->data(),
                          side2->size(), &result);
        if (code)
            std::cerr << argv[2] << ':' << (result ? result : "allocation failure") << '\n';
        else if (result)
            std::cout << result << std::flush;
        air4_free(result);
        return std::cout ? code : 2;
    }
    if (space_command) {
        air4_document* doc = nullptr;
        code = air4_doc_open(text.data(), text.size(), &doc);
        if (!code)
            code = air4_doc_space(doc, &result);
        air4_doc_close(doc);
        if (code)
            std::cerr << argv[2] << ':' << (result ? result : "allocation failure") << '\n';
        else if (result)
            std::cout << result << std::flush;
        air4_free(result);
        return std::cout ? code : 2;
    }
    if (optimize_air_command) {
        auto module = air4::read(text);
        air4::verify(module);
        if (module.low)
            throw std::invalid_argument("optimize-air requires AIR input");
        air4::optimize_air(module);
        return emit_result(air4::write(module));
    }
    if (ops_command) {
        auto module = air4::read(text);
        air4::verify(module);
        std::size_t joins = 0, jumps = 0, cuts = 0, callis = 0, blocks = 0, bindings = 0,
                     traps = 0;
        for (const auto& function : module.functions) {
            if (function.is_extern) continue; // signatures have no instructions
            for (const auto& block : function.blocks) {
                ++blocks;
                bindings += block.bindings.size();
                for (const auto& inst : block.bindings)
                    if (inst.op == "calli")
                        ++callis;
                if (block.end.kind == air4::Kind::Join)
                    ++joins;
                else if (block.end.kind == air4::Kind::Jump)
                    ++jumps;
                else if (block.end.kind == air4::Kind::Trap)
                    ++traps;
                else if (block.end.kind == air4::Kind::Cut && block.end.dest != function.exit)
                    ++cuts; // a cut to ^f.exit is a return, not a transfer to a join
            }
        }
        std::cout << "{\"joins\":" << joins << ",\"jumps\":" << jumps << ",\"cuts\":" << cuts
                  << ",\"callis\":" << callis << ",\"blocks\":" << blocks
                  << ",\"bindings\":" << bindings << ",\"traps\":" << traps
                  << ",\"misplaced\":" << air4::misplaced_pure(module)
                  << ",\"mergeable\":" << air4::mergeable(module) << "}\n";
        return std::cout ? 0 : 2;
    }
    if (facts_command) {
        auto module = air4::read(text);
        air4::verify(module);
        if (!module.low)
            air4::lower(module);
        std::cout << air4::facts_report(module);
        return std::cout ? 0 : 2;
    }
    // C12 cost report: the per-function op histogram the HTP lab greps
    // out of .air/.lair by hand — ops/loads/calls/traps/helpers in one
    // deterministic line per function, then the module's helper stack
    // (an `air4_and_i64` in a loop quietly pulls umod/udiv with it).
    if (stats_command) {
        auto module = air4::read(text);
        air4::verify(module);
        // Function names carry their own '@' (the printer writes f.name
        // as-is); strip it for prefix tests, comparisons and output.
        auto bare_name = [](const std::string& n) -> std::string {
            return (!n.empty() && n[0] == '@') ? n.substr(1) : n;
        };
        std::vector<std::string> helper_defs;
        for (const auto& function : module.functions) {
            if (!function.is_extern && bare_name(function.name).rfind("air4_", 0) == 0)
                helper_defs.push_back(bare_name(function.name));
        }
        std::sort(helper_defs.begin(), helper_defs.end());
        // Module totals = the HTP grep loop's output, one line: the
        // per-function lines sum to exactly these numbers.
        std::map<std::string, std::size_t> mops;
        std::size_t mload = 0, mstore = 0, mself = 0, mhelper = 0, mext = 0,
                    mtrap = 0, mjoin = 0, mjump = 0, mif = 0, mbr = 0,
                    mcut = 0, mret = 0;
        for (const auto& function : module.functions) {
            if (function.is_extern) continue; // signatures have no instructions
            const std::string fname = bare_name(function.name);
            std::map<std::string, std::size_t> ops;
            std::size_t load = 0, store = 0;
            std::size_t call_self = 0, call_helper = 0, call_ext = 0;
            std::size_t joins = 0, jumps = 0, ifs = 0, branch = 0, traps = 0,
                        cuts = 0, rets = 0;
            std::vector<std::string> helpers;
            for (const auto& block : function.blocks) {
                for (const auto& inst : block.bindings) {
                    if (!inst.op.empty() && inst.op[0] == '@') {
                        const std::string callee = inst.op.substr(1);
                        if (callee == fname) {
                            ++call_self;
                        } else if (callee.rfind("air4_", 0) == 0) {
                            ++call_helper;
                            if (std::find(helpers.begin(), helpers.end(), callee) == helpers.end())
                                helpers.push_back(callee);
                        } else {
                            ++call_ext;
                        }
                    } else if (inst.op == "load") {
                        ++load;
                    } else if (inst.op == "store") {
                        ++store;
                    } else {
                        ++ops[inst.op];
                    }
                }
                switch (block.end.kind) {
                    case air4::Kind::Join: ++joins; break;
                    case air4::Kind::Jump: ++jumps; break;
                    case air4::Kind::If: ++ifs; break;
                    case air4::Kind::Branch: ++branch; break;
                    case air4::Kind::Trap: ++traps; break;
                    case air4::Kind::Return: ++rets; break;
                    case air4::Kind::Cut:
                        // A cut to the exit join is a return, not a
                        // transfer to an inner join (mirrors `ops`).
                        if (block.end.dest != function.exit) ++cuts;
                        else ++rets;
                        break;
                }
            }
            std::size_t op_total = 0;
            for (const auto& entry : ops) {
                op_total += entry.second;
                mops[entry.first] += entry.second;
            }
            mload += load;
            mstore += store;
            mself += call_self;
            mhelper += call_helper;
            mext += call_ext;
            mtrap += traps;
            mjoin += joins;
            mjump += jumps;
            mif += ifs;
            mbr += branch;
            mcut += cuts;
            mret += rets;
            std::cout << '@' << fname << ": ops=" << op_total << " {";
            bool first = true;
            for (const auto& entry : ops) {
                if (!first) std::cout << ',';
                first = false;
                std::cout << entry.first << '=' << entry.second;
            }
            std::cout << "} load=" << load << " store=" << store
                      << " calls=" << (call_self + call_helper + call_ext)
                      << " {self=" << call_self << ",helper=" << call_helper
                      << ",ext=" << call_ext << '}' << " trap=" << traps
                      << " ctrl={join=" << joins << ",jump=" << jumps
                      << ",if=" << ifs << ",br=" << branch << ",cut=" << cuts
                      << ",ret=" << rets << '}'
                      << " helpers=" << helpers.size() << '\n';
        }
        std::size_t mtotal = 0;
        for (const auto& entry : mops) mtotal += entry.second;
        std::cout << "module: ops=" << mtotal << " {";
        bool mfirst = true;
        for (const auto& entry : mops) {
            if (!mfirst) std::cout << ',';
            mfirst = false;
            std::cout << entry.first << '=' << entry.second;
        }
        std::cout << "} load=" << mload << " store=" << mstore
                  << " calls=" << (mself + mhelper + mext)
                  << " {self=" << mself << ",helper=" << mhelper
                  << ",ext=" << mext << '}' << " trap=" << mtrap
                  << " ctrl={join=" << mjoin << ",jump=" << mjump
                  << ",if=" << mif << ",br=" << mbr << ",cut=" << mcut
                  << ",ret=" << mret << '}'
                  << " helpers=" << helper_defs.size() << " {";
        for (std::size_t i = 0; i < helper_defs.size(); ++i) {
            if (i) std::cout << ',';
            std::cout << helper_defs[i];
        }
        std::cout << "}\n";
        return std::cout ? 0 : 2;
    }
    if (optimize_command) {
        auto module = air4::read(text);
        air4::verify(module);
        if (!module.low) {
            air4::optimize_air(module);
            air4::lower(module);
        }
        air4::optimize(module);
        return emit_result(air4::write(module));
    }
    if (fragment)
        code = air4_fragment(argv[3], text.data(), text.size(), &result);
    else if (query >= 0 || pattern) {
        size_t byte = text.size();
        if (argc == 4) {
            std::string_view argument(argv[3]);
            auto end = argument.data() + argument.size();
            auto parsed = std::from_chars(argument.data(), end, byte);
            if (parsed.ec != std::errc{} || parsed.ptr != end) {
                std::cerr << "expected a nonnegative byte offset\n";
                return 2;
            }
        }
        air4_document* doc = nullptr;
        code = air4_doc_open(text.data(), text.size(), &doc);
        if (!code && pattern)
            code = air4_doc_pattern(doc, argv[3], argv[4], argc == 6 ? argv[5] : nullptr, &result);
        else if (!code)
            code = air4_doc_query(doc, query, byte, &result);
        air4_doc_close(doc);
    } else
        code = air4_process(action, text.data(), text.size(), &result);
    if (code)
        std::cerr << argv[2] << ':' << (result ? result : "allocation failure") << '\n';
    else if (result) {
        if (with_out) {
            int written = emit_result(result);
            air4_free(result);
            return written;
        }
        std::cout << result << std::flush;
    }
    air4_free(result);
    return std::cout ? code : 2;
}

int main(int argc, char** argv) {
    try {
        return run(argc, argv);
    } catch (const std::invalid_argument& e) {
        std::cerr << e.what() << '\n';
        return 1;
    } catch (const std::exception& e) {
        std::cerr << e.what() << '\n';
        return 2;
    }
}
