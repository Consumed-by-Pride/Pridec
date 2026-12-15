#include "stream.hpp"
namespace air4::syntax::spec {
bool Scanner::emit(const Sink& sink) {
    // When the current path never reached an accepting state, report the
    // first bad byte and try the rest from the start state. In particular a
    // bad UTF-8 lead cannot swallow a following ASCII delimiter.
    Id symbol = candidate;
    auto limit = accepted;
    if (symbol == absent) {
        symbol = lex.alphabet.category("invalid");
        limit = start + 1;
        carry.erase(0, 1);
    }
    if (!sink({symbol, {start, limit}, position}))
        return false;
    if (symbol == lex.alphabet.category("newline")) {
        ++position.line;
        position.column = 1;
    } else
        position.column += limit - start;
    start = end = accepted = limit;
    candidate = absent;
    state = 0;
    if (!carry.empty()) {
        string retry;
        retry.swap(carry);
        for (unsigned char c : retry)
            if (!consume(c, sink))
                return false;
    }
    return true;
}
bool Scanner::consume(unsigned char c, const Sink& sink) {
    for (;;) {
        auto target = lex.machine[state].edges[c];
        if (target != absent) {
            state = target;
            ++end;
            auto match = lex.machine[state].accept;
            if (match == absent)
                carry += static_cast<char>(c);
            else {
                candidate = match;
                accepted = end;
                carry.clear();
            }
            return true;
        }
        if (start == end) {
            ++end;
            carry += static_cast<char>(c);
            return emit(sink);
        }
        if (!emit(sink))
            return false;
    }
}
bool Scanner::feed(string_view chunk, const Sink& sink) {
    for (unsigned char byte : chunk)
        if (!consume(byte, sink))
            return false;
    return true;
}
bool Scanner::finish(const Sink& sink) {
    while (start != end)
        if (!emit(sink))
            return false;
    return sink({lex.alphabet.category("eof"), {end, end}, position});
}
} // namespace air4::syntax::spec
