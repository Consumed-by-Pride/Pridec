#include "parser.hpp"

namespace air4::syntax {
void Parser::cut(End& e) {
    Rule scope(*this, "cut");
    auto left = need(Tag::CutOpen);
    e.kind = Kind::Cut;
    e.value = value();
    separator(Tag::Bar, "between producer and consumer");
    e.dest = name(Tag::Destination, "cut consumer");
    if (at(Tag::LeftParen))
        error("P050", "a cut supplies its own value; use jump for explicit arguments");
    expect_close(Tag::CutClose, left);
    if (at(Tag::Semicolon)) {
        source.report("P051", here().span, "no semicolon follows a cut", {}, Fix{here().span, ""});
        take();
    }
}

void Parser::command(Block& b) {
    auto& e = b.end;
    e.at = position();
    switch (tag()) {
    case Tag::Join:
        take();
        e.kind = Kind::Join;
        e.dest = name(Tag::Destination, "join declaration");
        e.params = parameters();
        break;
    case Tag::If:
        take();
        e.kind = Kind::If;
        e.value = value();
        break;
    case Tag::Jump:
    case Tag::Trap:
        transfer(e);
        break;
    case Tag::CutOpen:
        cut(e);
        break;
    case Tag::Branch:
        wrong_language("br", "if with two bodies");
    case Tag::Return:
        wrong_language("ret", "a cut to the return consumer");
    case Tag::Destination:
        wrong_language("block label", "join");
    default:
        unknown_end();
    }
}

namespace {
// State describes what to do when this frame next gets control, not the
// status of its child. Only indices survive growth of the two arenas.
enum class Step { Command, Second, Finish };
struct Frame {
    size_t block;
    size_t node;
    Token left;
    Step next = Step::Command;
    size_t compound = 0;
};
} // namespace

void Parser::body(Function& f) {
    vector<Frame> stack;
    auto enter = [&]() {
        // Also bound depth for downstream consumers of the owning module.
        if (stack.size() + enclosing_bodies >= 4096)
            error("P053", "reader nesting budget exhausted (4096 AIR bodies)");
        auto index = f.blocks.size();
        auto node = open("air.body");
        auto at = position();
        auto left = need(Tag::LeftBrace);
        stack.push_back({index, node, left});
        f.blocks.emplace_back().at = at;
    };
    enter();
    while (!stack.empty() && !exhausted()) {
        auto& frame = stack.back();
        auto& block = f.blocks[frame.block];
        auto& end = block.end;
        switch (frame.next) {
        case Step::Command: {
            // Open the compound node after bindings, before its keyword.
            bindings(block);
            if (at(Tag::If) || at(Tag::Join))
                frame.compound = open(at(Tag::If) ? "if" : "join");
            try {
                command(block);
            } catch (Recover&) {
                // Balance nested braces iteratively so a damaged arm does not
                // consume the sibling or the next function.
                Rule skipped(*this, "error");
                size_t nesting = 0;
                while (!done() && !function_start(tag())) {
                    if (!nesting && (at(Tag::Else) || at(Tag::In)))
                        break;
                    if (at(Tag::RightBrace)) {
                        if (!nesting)
                            break;
                        --nesting;
                    } else if (at(Tag::LeftBrace))
                        ++nesting;
                    take();
                }
                frame.next = Step::Finish;
                break;
            }
            if (end.kind == Kind::If || end.kind == Kind::Join) {
                end.first = f.blocks.size();
                frame.next = Step::Second;
                enter();
            } else
                frame.next = Step::Finish;
            break;
        }
        case Step::Second: {
            auto separator = end.kind == Kind::If ? Tag::Else : Tag::In;
            if (!eat(separator)) {
                if (!at(Tag::LeftBrace))
                    error("P054", "expected " + describe(separator) + " and second body",
                          Related{frame.left.span, "enclosing body starts here"});
                missing(separator, "before second body");
            }
            end.second = f.blocks.size();
            frame.next = Step::Finish;
            enter();
            break;
        }
        case Step::Finish:
            if (frame.compound)
                close(frame.compound);
            if (at(Tag::Let) || air_end(tag()))
                error("P055", "extra command after AIR final command",
                      Related{frame.left.span, "body starts here"});
            if (at(Tag::Else) || at(Tag::In))
                missing(Tag::RightBrace, "before sibling body");
            else
                expect_close(Tag::RightBrace, frame.left);
            close(frame.node);
            // For syntax queries the stack only needs live ancestors. Child
            // indices are never published in this mode.
            if (!build_ir)
                f.blocks.pop_back();
            stack.pop_back();
            break;
        }
    }
}
} // namespace air4::syntax
