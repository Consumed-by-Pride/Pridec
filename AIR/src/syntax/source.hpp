#pragma once
#include "token.hpp"

namespace air4::syntax {
struct Fix {
    Span span;
    string text;
};
struct Related {
    Span span;
    string message;
};
struct Diagnostic {
    string_view code;
    Span span;
    string message;
    std::optional<Related> note;
    std::optional<Fix> fix;
};

// Holds only views/offsets into the borrowed request. The module returned
// by read() must not retain this object or any of its views.
class Source {
    string_view input;
    vector<size_t> lines{0};
    vector<Diagnostic> reports;
    static constexpr size_t report_limit = 32;

  public:
    explicit Source(string_view source) : input(source) {}
    void newline(size_t offset) { lines.push_back(offset); }
    Location position(size_t offset) const;
    string_view line(size_t number) const;
    string_view text() const { return input; }
    string_view text(Span span) const { return span.slice(input); }
    string excerpt(Span span) const;
    void report(string_view code, Span span, string message, std::optional<Related> note = {},
                std::optional<Fix> fix = {});
    bool failed() const { return !reports.empty(); }
    bool full() const { return reports.size() > report_limit; }
    // Lexical lookahead must not hide an earlier parser diagnostic.
    bool stop_before(size_t offset) const { return full() && reports.back().span.begin <= offset; }
    const vector<Diagnostic>& diagnostics() const { return reports; }
    string render() const;
};

// Valid scalar length (not grapheme count); zero means ill-formed UTF-8.
size_t scalar_size(string_view bytes);
string unicode_description(string_view scalar);
string utf8_error(string_view bytes);
string escape_byte(unsigned char c);
string json_string(string_view text);
} // namespace air4::syntax
