#pragma once
#include "source.hpp"

namespace air4::syntax {
// Pull one token at a time, including trivia. Together they partition
// [0, input.size()) with one final zero-length EOF token.
class Lexer {
    friend class Relex;
    Source& source;
    string_view input;
    size_t offset = 0;
    Token result{};

    string_view remaining() const { return input.substr(offset); }
    char peek() const { return offset == input.size() ? '\0' : input[offset]; }
    void emit(Tag tag, size_t begin);
    void bad(size_t begin, string_view code, string message, std::optional<Fix> fix = {});
    void scan();
    void newline();
    void comment();
    void number();
    void identifier(Tag tag);
    void keyword();
    void non_ascii();
    void string_literal();
    void punctuation_or_error();

  public:
    explicit Lexer(Source& source) : source(source), input(source.text()) {}
    Token next();
    vector<Token> collect();
};
} // namespace air4::syntax
