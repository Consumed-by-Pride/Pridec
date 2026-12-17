#include "pattern.hpp"
namespace air4::syntax::pattern {
namespace {
constexpr std::pair<string_view, Sort> kinds[] = {
    {"value", Sort::Value},      {"local", Sort::Local},    {"global", Sort::Global},
    {"dest", Sort::Destination}, {"number", Sort::Number},  {"type", Sort::Type},
    {"op", Sort::Opcode},        {"args", Sort::Arguments}, {"params", Sort::Parameters},
    {"body", Sort::Body},        {"edge", Sort::Edge},      {"operation", Sort::Operation}};
bool first(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'; }
bool rest(char c) { return first(c) || (c >= '0' && c <= '9'); }
class Reader {
    string_view source;
    size_t offset = 0;
    vector<Piece> parts;
    char peek() const { return offset == source.size() ? '\0' : source[offset]; }
    void literal(size_t begin) {
        if (begin < offset)
            parts.push_back({{begin, offset}, source.substr(begin, offset - begin), false, {}});
    }
    string_view name() {
        auto begin = offset;
        if (!first(peek()))
            invalid(offset, "expected identifier");
        do {
            ++offset;
        } while (rest(peek()));
        return source.substr(begin, offset - begin);
    }
    Sort annotation() {
        auto start = offset++;
        auto sort = name();
        if (peek() != ']')
            invalid(offset, "expected closing ']' after capture kind");
        ++offset;
        for (auto [text, value] : kinds)
            if (text == sort)
                return value;
        invalid(start, "unknown capture kind " + string(sort));
    }
    void hole() {
        auto begin = offset++;
        auto key = name();
        std::optional<Sort> sort;
        if (peek() == '[')
            sort = annotation();
        parts.push_back({{begin, offset}, key, true, sort});
    }

  public:
    explicit Reader(string_view source) : source(source) {}
    vector<Piece> parse() {
        if (source.size() > 65536)
            invalid(0, "template exceeds 65536 bytes");
        size_t start = 0;
        while (offset < source.size()) {
            if (source.substr(offset).starts_with("//")) {
                auto end = source.find_first_of("\r\n", offset + 2);
                offset = end == string_view::npos ? source.size() : end;
            } else if (peek() == '$') {
                literal(start);
                hole();
                start = offset;
            } else {
                auto size = scalar_size(source.substr(offset));
                if (!size || !peek())
                    invalid(offset, "invalid template byte");
                offset += size;
            }
        }
        literal(start);
        return std::move(parts);
    }
};
} // namespace
[[noreturn]] void invalid(size_t position, string message) {
    throw std::invalid_argument("pattern byte " + std::to_string(position) + ": " + message);
}
string_view sort_name(Sort sort) {
    for (auto [name, kind] : kinds)
        if (kind == sort)
            return name;
    throw std::logic_error("unknown pattern sort");
}
vector<Piece> scan(string_view source) { return Reader(source).parse(); }
} // namespace air4::syntax::pattern
