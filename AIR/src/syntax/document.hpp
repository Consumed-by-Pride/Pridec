#pragma once
#include "index.hpp"
#include <memory>
#include <span>

namespace air4::syntax {
// Ranges in a transaction are relative to the same, unmodified byte buffer.
struct Change {
    Span range;
    string_view replacement;
};

bool reparse_boundary(string_view kind);
struct Impact {
    Span before;
    Span after;
};

struct Update {
    string_view production;
    Impact region;
    size_t retained_tokens;
    size_t retained_nodes;
};

struct Point {
    size_t row;
    size_t units;
};

// An immutable snapshot owns storage for every borrowed view. Never move a
// snapshot: Source also views the short-string buffer in the owning object.
class Snapshot {
    string bytes;
    Source source;
    vector<Token> stream;
    Trace trace;
    std::optional<Index> index;
    Update update{};
    bool lair = false;

    friend class Reparse;
    explicit Snapshot(string text);
    void parse_all();
    bool batch(const Snapshot& base, std::span<const Change> edits);
    void finish();

  public:
    Snapshot(const Snapshot&) = delete;
    Snapshot& operator=(const Snapshot&) = delete;
    static std::unique_ptr<Snapshot> parse(string text);
    std::unique_ptr<Snapshot> edit(std::span<const Change> changes) const;

    const Source& input() const { return source; }
    string_view text() const { return bytes; }
    bool valid() const { return !source.failed(); }
    bool low() const { return lair; }
    const vector<Token>& tokens() const { return stream; }
    const vector<Node>& nodes() const { return trace.all(); }
    const TokenInfo& leaf(size_t i) const { return index->token(i); }
    const NodeInfo& branch(size_t i) const { return index->node(i); }
    const Update& last_update() const { return update; }
    string tree() const;
    size_t locate(size_t byte) const;
    Span extent(size_t node) const;
    string_view lexeme(size_t token) const;
    std::optional<size_t> ancestor(size_t node, string_view kind) const;
    std::optional<size_t> child(size_t node, string_view field) const;
    std::optional<size_t> function_at(size_t token) const;
    size_t byte_at(Point point) const;
    Point point_at(size_t byte) const;
};

// Snapshot replacement is atomic with respect to exceptions, not threads.
// A caller serializes access to one document; independent handles share no
// mutable parser state. Revision zero denotes the original text.
class Document {
    std::unique_ptr<Snapshot> current;
    uint64_t version = 0;

  public:
    explicit Document(string_view text);
    const Snapshot& get() const { return *current; }
    uint64_t revision() const { return version; }
    void apply(uint64_t expected, std::span<const Change> changes);
    string status() const;
};

string range_json(Span range);
string point_json(Point point);
} // namespace air4::syntax
