#pragma once
#include "lexer.hpp"
#include <array>

namespace air4::syntax {
// Normal parsing needs one token of lookahead. Only LAIR block recovery
// needs to see as far as ^next ( ) : . Trivia is never in the window.
// Token ordinals always refer to the original stream including trivia.
class Relex;
class Cursor {
    struct Entry {
        Token token;
        size_t ordinal;
    };
    static constexpr size_t capacity = 4;
    Lexer lexer;
    Relex* replay;
    vector<Token>* archive;
    size_t scanned = 0;
    size_t head = 0;
    size_t count = 0;
    size_t limit = 0;
    size_t end_byte = 0;
    std::array<Entry, capacity> window{};

    Entry pull();
    const Entry& peek(size_t distance);

  public:
    explicit Cursor(Source& source, vector<Token>* retained = nullptr, Relex* replay = nullptr);
    Cursor(const Cursor&) = delete;
    Cursor& operator=(const Cursor&) = delete;
    const Token& current() const { return window[head].token; }
    size_t index() const { return window[head].ordinal; }
    size_t consumed() const { return limit; }
    size_t previous_end() const { return end_byte; }
    Tag ahead(size_t distance = 1) { return peek(distance).token.tag; }
    Token advance();
    size_t finish();
};
} // namespace air4::syntax
