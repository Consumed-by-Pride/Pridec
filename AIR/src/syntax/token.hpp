#pragma once
#include "../ir.hpp"
#include <optional>

namespace air4::syntax {
using std::string_view;

// Half-open byte offsets into the original buffer, including CRLF and UTF-8.
struct Span {
    size_t begin = 0;
    size_t end = 0;
    size_t size() const { return end - begin; }
    bool empty() const { return begin == end; }
    string_view slice(string_view input) const { return input.substr(begin, size()); }
};

enum class Tag {
    Eof,
    Bad,
    Space,
    Newline,
    Comment,
    Word,
    Global,
    Local,
    Destination,
    Integer,
    Version,
    Type,
    LeftBrace,
    RightBrace,
    LeftParen,
    RightParen,
    CutOpen,
    CutClose,
    Comma,
    Colon,
    Semicolon,
    Equal,
    Bar,
    Arrow,
    Air,
    Lair,
    Module,
    Public,
    Def,
    Fn,
    As,
    Let,
    Join,
    In,
    If,
    Else,
    Jump,
    Trap,
    Return,
    Branch,
    Call,
    Add,
    Sub,
    Mul,
    Eq,
    Ult,
    Slt,
    And,
    Or,
    Xor,
    Shl,
    Sar,
    Shr,
    Trunc,
    Zext,
    Sext,
    Load,
    Store,
    Addr,
    Stack,
    VLoad,
    VStore,
    Fnptr,
    Calli,
    Fdiv,
    Feq,
    Flt,
    Fle,
    Fpext,
    Fptrunc,
    Sitofp,
    Uitofp,
    Fptosi,
    Fptoui,
    Bitcast,
    // Rung 28 kernel extensions: quoted strings and `...` carry inline
    // asm and variadic signatures; `asm`, `global` and `gptr` name the
    // new declarations and operations. Appended after `Bitcast` so the
    // predictive table's tag_count grows with the enum.
    String,
    Ellipsis,
    Asm,
    Gptr,
    GlobalDecl,
    // C13: the branchless value choice. Appended after the last tag so the
    // predictive table's tag_count grows with the enum.
    Select
};

struct Token {
    Tag tag;
    Span span;
};

struct Keyword {
    string_view spelling;
    Tag tag;
};

inline constexpr Keyword keywords[] = {
    {"air", Tag::Air},   {"lair", Tag::Lair}, {"module", Tag::Module}, {"pub", Tag::Public},
    {"def", Tag::Def},   {"fn", Tag::Fn},     {"as", Tag::As},         {"let", Tag::Let},
    {"join", Tag::Join}, {"in", Tag::In},     {"if", Tag::If},         {"else", Tag::Else},
    {"jump", Tag::Jump}, {"trap", Tag::Trap}, {"ret", Tag::Return},    {"br", Tag::Branch},
    {"call", Tag::Call}, {"add", Tag::Add},   {"sub", Tag::Sub},       {"mul", Tag::Mul},
    {"eq", Tag::Eq},     {"ult", Tag::Ult},    {"slt", Tag::Slt},    {"and", Tag::And},    {"or", Tag::Or},     {"xor", Tag::Xor},    {"shl", Tag::Shl},   {"sar", Tag::Sar},    {"shr", Tag::Shr},    {"trunc", Tag::Trunc},    {"zext", Tag::Zext},
    {"sext", Tag::Sext}, {"load", Tag::Load},  {"store", Tag::Store},    {"addr", Tag::Addr},
    {"stack", Tag::Stack}, {"vload", Tag::VLoad}, {"vstore", Tag::VStore},
    {"fnptr", Tag::Fnptr}, {"calli", Tag::Calli},
    {"fdiv", Tag::Fdiv}, {"feq", Tag::Feq},    {"flt", Tag::Flt},        {"fle", Tag::Fle},
    {"fpext", Tag::Fpext}, {"fptrunc", Tag::Fptrunc}, {"sitofp", Tag::Sitofp},
    {"uitofp", Tag::Uitofp}, {"fptosi", Tag::Fptosi}, {"fptoui", Tag::Fptoui},
    {"bitcast", Tag::Bitcast},
    {"asm", Tag::Asm}, {"global", Tag::GlobalDecl}, {"gptr", Tag::Gptr},
    {"select", Tag::Select}};

inline constexpr Keyword punctuation[] = {
    {"{", Tag::LeftBrace}, {"}", Tag::RightBrace}, {"(", Tag::LeftParen}, {")", Tag::RightParen},
    {"⟨", Tag::CutOpen},   {"⟩", Tag::CutClose},   {"<", Tag::CutOpen},   {">", Tag::CutClose},
    {",", Tag::Comma},     {":", Tag::Colon},      {";", Tag::Semicolon}, {"=", Tag::Equal},
    {"|", Tag::Bar},       {"->", Tag::Arrow},     {"...", Tag::Ellipsis}};

inline constexpr std::pair<string_view, unsigned> widths[] = {
    {"i1", 1}, {"i8", 8}, {"i16", 16}, {"i32", 32}, {"i64", 64},
    // `ptr` and the floats ride the type table: `classify` promotes any known
    // spelling to Tag::Type, and the values are ir.hpp's width sentinels so
    // every width check in the IR keeps pointers and floats out of the
    // integers.
    {"ptr", kPtrWidth}, {"f32", kF32Width}, {"f64", kF64Width}};

unsigned width_of(string_view text);
Tag classify(string_view word);
string_view spelling(Tag tag);
string_view category(Tag tag);
string describe(Tag tag);
bool trivia(Tag tag);
bool primitive(Tag tag);
bool conversion(Tag tag);
bool memory(Tag tag);
bool function_start(Tag tag);
bool air_end(Tag tag);
bool lair_end(Tag tag);
} // namespace air4::syntax
