#include "parser.hpp"

namespace air4::syntax {
void Parser::blocks(Function& f) {
    Rule scope(*this, "lair.cfg");
    auto left = need(Tag::LeftBrace);
    if (at(Tag::RightBrace))
        error("P040", "expected ^entry: and a terminator");
    bool entry = true;
    while (!done() && !at(Tag::RightBrace) && !function_start(tag())) {
        size_t start = input.index();
        try {
            auto b = block(entry);
            if (build_ir)
                f.blocks.push_back(std::move(b));
        } catch (Recover&) {
            skip_block(start);
        }
        entry = false;
    }
    expect_close(Tag::RightBrace, left);
}
Block Parser::block(bool entry) {
    Rule scope(*this, entry ? "lair.entry" : "lair.block");
    Block b;
    b.at = position();
    if (entry && word() != "^entry")
        error("P041", "first block must be ^entry");
    b.label = name(Tag::Destination, "block label");
    if (entry) {
        if (at(Tag::LeftParen))
            error("P042", "entry takes no parameter list; use ^entry:");
    } else {
        if (at(Tag::Colon)) {
            auto at = input.previous_end();
            error("P043", "non-entry block requires parameters, even if empty", {},
                  Fix{{at, at}, "()"});
        }
        b.params = parameters();
    }
    separator(Tag::Colon, "after block label");
    bindings(b);
    auto terminal = here();
    terminator(b.end);
    if (lair_end(tag()) || at(Tag::Local))
        error("P046", "instruction after terminator; start a new block",
              Related{terminal.span, "block ended here"});
    return b;
}
void Parser::terminator(End& end) {
    end.at = position();
    switch (tag()) {
    case Tag::Branch:
        branch(end);
        break;
    case Tag::Return: {
        Rule ret(*this, "return");
        take();
        end.kind = Kind::Return;
        end.value = value();
        if (at(Tag::Colon))
            error("P044", "ret takes an unannotated operand; result type comes from signature");
        semicolon();
        break;
    }
    case Tag::Trap:
    case Tag::Jump:
        transfer(end);
        break;
    case Tag::If:
        wrong_language("if", "br");
    case Tag::CutOpen:
        wrong_language("cut", "ret or jump");
    case Tag::Join:
        wrong_language("join", "a block with explicit edges");
    default:
        unknown_end();
    }
}
void Parser::branch(End& e) {
    Rule scope(*this, "branch");
    need(Tag::Branch);
    e.kind = Kind::Branch;
    e.value = value();
    separator(Tag::Comma, "before true edge");
    // Preserve slot order even for two transfers to the same destination.
    {
        Rule slot(*this, "true-slot");
        e.edges.push_back(edge());
    }
    separator(Tag::Comma, "before false edge");
    {
        Rule slot(*this, "false-slot");
        e.edges.push_back(edge());
    }
    if (at(Tag::Comma))
        error("P047", "br has exactly two edges");
    semicolon();
}
} // namespace air4::syntax
