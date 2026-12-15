#include "cursor.hpp"
#include "relex.hpp"

namespace air4::syntax {
Cursor::Cursor(Source& source, vector<Token>* retained, Relex* reuse)
    : lexer(source), replay(reuse), archive(retained) {
    if (archive && !archive->empty())
        throw std::logic_error("nonempty token archive");
    peek(0);
}

Cursor::Entry Cursor::pull() {
    for (;;) {
        auto token = replay ? replay->pull(lexer) : lexer.next();
        if (archive)
            archive->push_back(token);
        auto ordinal = scanned++;
        if (!trivia(token.tag))
            return {token, ordinal};
    }
}

const Cursor::Entry& Cursor::peek(size_t distance) {
    if (distance >= capacity)
        throw std::logic_error("syntax lookahead exceeds window");
    while (count <= distance) {
        if (count) {
            const auto& last = window[(head + count - 1) % capacity];
            // All lookahead beyond the file observes the same EOF, without
            // emitting duplicate zero-length leaves into the archive.
            if (last.token.tag == Tag::Eof)
                return last;
        }
        window[(head + count) % capacity] = pull();
        ++count;
    }
    return window[(head + distance) % capacity];
}

Token Cursor::advance() {
    auto old = current();
    if (old.tag == Tag::Eof)
        throw std::logic_error("advance past EOF");
    limit = index() + 1;
    end_byte = old.span.end;
    head = (head + 1) % capacity;
    if (--count == 0)
        peek(0);
    return old;
}

size_t Cursor::finish() {
    // A damaged envelope can stop the grammar early. Still lex the suffix
    // once so tooling gets every byte, lexical error and newline position.
    while (current().tag != Tag::Eof)
        advance();
    return scanned;
}
} // namespace air4::syntax
