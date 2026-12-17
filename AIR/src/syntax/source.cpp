#include "source.hpp"
#include <algorithm>
#include <sstream>

namespace air4::syntax {
static string hex_pair(unsigned char c) {
    constexpr char hex[] = "0123456789abcdef";
    return {hex[c >> 4], hex[c & 15]};
}
string escape_byte(unsigned char c) { return "\\x" + hex_pair(c); }

string json_string(string_view text) {
    string encoded = "\"";
    while (!text.empty()) {
        size_t n = scalar_size(text);
        auto c = static_cast<unsigned char>(text.front());
        if (!n) {
            encoded += "\\ufffd";
            n = 1;
        } else if (c == '"' || c == '\\') {
            encoded += '\\';
            encoded += static_cast<char>(c);
        } else if (c < 32) {
            encoded += "\\u00" + hex_pair(c);
        } else {
            encoded.append(text.substr(0, n));
        }
        text.remove_prefix(n);
    }
    encoded += '"';
    return encoded;
}

Location Source::position(size_t offset) const {
    auto it = std::upper_bound(lines.begin(), lines.end(), offset);
    size_t row = it - lines.begin();
    return {row, offset - lines[row - 1] + 1};
}

string_view Source::line(size_t number) const {
    size_t start = lines.at(number - 1);
    size_t end = number < lines.size() ? lines[number] : input.size();
    while (end > start && (input[end - 1] == '\n' || input[end - 1] == '\r'))
        --end;
    return input.substr(start, end - start);
}

// Render unsafe/control bytes as ASCII escapes, not terminal commands. This
// also gives unambiguous markers for tabs and non-ASCII lookalikes.
static string visible(string_view bytes) {
    string s;
    for (unsigned char c : bytes) {
        if (c >= 32 && c < 127)
            s += static_cast<char>(c);
        else if (c == '\t')
            s += "\\t";
        else
            s += escape_byte(c);
    }
    return s;
}

string Source::excerpt(Span span) const {
    if (span.empty())
        return "end of file";
    constexpr size_t limit = 32;
    string word = visible(text(span).substr(0, limit));
    if (span.size() > limit)
        word += "...";
    return "'" + word + "'";
}

void Source::report(string_view code, Span span, string message, std::optional<Related> note,
                    std::optional<Fix> fix) {
    // Stable order for coincident diagnostics (especially nested insertions
    // at EOF). Keep the first omitted range as the suppression marker.
    if (stop_before(span.begin))
        return;
    auto pos =
        std::upper_bound(reports.begin(), reports.end(), span.begin,
                         [](size_t byte, const Diagnostic& d) { return byte < d.span.begin; });
    reports.insert(pos,
                   Diagnostic{code, span, std::move(message), std::move(note), std::move(fix)});
    if (full()) {
        reports.resize(report_limit + 1);
        auto& last = reports.back();
        last = {"S099", last.span, "further syntax diagnostics suppressed", {}, {}};
    }
}

static void highlight(std::ostream& out, string_view text, size_t start, size_t length) {
    constexpr size_t window = 40;
    start = std::min(text.size(), start);
    size_t left = start > window ? start - window : 0;
    size_t right = start + std::min(window, text.size() - start);
    auto prefix = visible(text.substr(left, start - left));
    auto suffix = visible(text.substr(start, right - start));
    if (left)
        prefix = "..." + prefix;
    if (right < text.size())
        suffix += "...";
    auto mark = visible(text.substr(start, std::min(length, right - start)));
    out << "\n  " << prefix << suffix << "\n  " << string(prefix.size(), ' ') << '^';
    if (mark.size() > 1)
        out << string(mark.size() - 1, '~');
}

string Source::render() const {
    std::ostringstream out;
    for (const auto& d : reports) {
        if (&d != &reports.front())
            out << '\n';
        auto p = position(d.span.begin);
        out << p.line << ':' << p.column << ": error[" << d.code << "]: " << d.message;
        highlight(out, line(p.line), p.column - 1, d.span.size());
        if (d.note) {
            auto n = position(d.note->span.begin);
            out << "\n  note: " << n.line << ':' << n.column << ": " << d.note->message;
        }
        if (d.fix) {
            auto f = position(d.fix->span.begin);
            out << "\n  help: " << f.line << ':' << f.column << ": ";
            if (d.fix->text.empty())
                out << "remove " << excerpt(d.fix->span);
            else if (d.fix->span.empty())
                out << "insert " << json_string(d.fix->text);
            else
                out << "replace " << excerpt(d.fix->span) << " with " << json_string(d.fix->text);
        }
    }
    return out.str();
}
} // namespace air4::syntax
