#include "token.hpp"

namespace air4::syntax {
unsigned width_of(string_view text) {
    for (auto [name, width] : widths) {
        if (name == text)
            return width;
    }
    return 0;
}

Tag classify(string_view word) {
    if (width_of(word))
        return Tag::Type;
    for (auto [text, kind] : keywords) {
        if (word == text)
            return kind;
    }
    return Tag::Word;
}

string_view spelling(Tag tag) {
    for (auto [text, kind] : punctuation) {
        if (kind == tag)
            return text;
    }
    for (auto [text, kind] : keywords) {
        if (kind == tag)
            return text;
    }
    return {};
}

string_view category(Tag tag) {
    switch (tag) {
    case Tag::Eof:
        return "eof";
    case Tag::Bad:
        return "invalid";
    case Tag::Space:
        return "space";
    case Tag::Newline:
        return "newline";
    case Tag::Comment:
        return "comment";
    case Tag::Word:
        return "word";
    case Tag::Global:
        return "global";
    case Tag::Local:
        return "local";
    case Tag::Destination:
        return "destination";
    case Tag::Integer:
        return "integer";
    case Tag::Version:
        return "version";
    case Tag::Type:
        return "type";
    case Tag::String:
        return "string";
    case Tag::CutOpen:
        return "cut-open";
    case Tag::CutClose:
        return "cut-close";
    default:
        if (primitive(tag))
            return "primitive";
        for (auto symbol : punctuation)
            if (symbol.tag == tag)
                return "punctuation";
        return "keyword";
    }
}

string describe(Tag tag) {
    switch (tag) {
    case Tag::Eof:
        return "end of file";
    case Tag::Local:
        return "%local";
    case Tag::Destination:
        return "^destination";
    case Tag::Global:
        return "@global";
    case Tag::Type:
        return "i1, i8, i16, i32, i64, ptr, f32 or f64";
    case Tag::Integer:
        return "unsigned decimal literal";
    default:
        auto literal = spelling(tag);
        if (!literal.empty())
            return "'" + string(literal) + "'";
        return string(category(tag));
    }
}

bool trivia(Tag tag) { return tag == Tag::Space || tag == Tag::Newline || tag == Tag::Comment; }

bool primitive(Tag tag) {    switch (tag) {
    case Tag::Add:
    case Tag::Sub:
    case Tag::Mul:
    case Tag::Eq:
    case Tag::Ult:
    case Tag::Slt:
    case Tag::And:
    case Tag::Or:
    case Tag::Xor:
    case Tag::Shl:
    case Tag::Sar:
    case Tag::Shr:
    case Tag::Fdiv:
    case Tag::Feq:
    case Tag::Flt:
    case Tag::Fle:
    // C13: `select` is a value operation — it reads no memory and traps on
    // nothing — but it is the one primitive with three operands, so the
    // parser's shared binary path takes an extra alternative for it.
    case Tag::Select:
        return true;
    default:
        return false;
    }}

bool conversion(Tag tag) {
    switch (tag) {
    case Tag::Trunc:
    case Tag::Zext:
    case Tag::Sext:
    case Tag::Fpext:
    case Tag::Fptrunc:
    case Tag::Sitofp:
    case Tag::Uitofp:
    case Tag::Fptosi:
    case Tag::Fptoui:
    case Tag::Bitcast:
        return true;
    default:
        return false;
    }
}

bool memory(Tag tag) {
    switch (tag) {
    case Tag::Store:
    case Tag::VStore:
    case Tag::Addr:
        return true;
    default:
        return false;
    }
}

bool function_start(Tag tag) {
    return tag == Tag::Public || tag == Tag::Def || tag == Tag::Fn || tag == Tag::GlobalDecl;
}

bool air_end(Tag tag) {
    return tag == Tag::Join || tag == Tag::If || tag == Tag::Jump || tag == Tag::Trap ||
           tag == Tag::CutOpen;
}

bool lair_end(Tag tag) {
    return tag == Tag::Return || tag == Tag::Branch || tag == Tag::Jump || tag == Tag::Trap;
}
} // namespace air4::syntax
