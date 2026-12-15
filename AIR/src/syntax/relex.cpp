#include "relex.hpp"
#include <algorithm>

namespace air4::syntax {
void Relex::cover_errors(Span& affected) const {
    if (old.input().full()) {
        // Suppression may hide arbitrary malformed bytes in the suffix.
        affected = {0, old.text().size()};
        return;
    }
    for (auto& diagnostic : old.input().diagnostics()) {
        if (!diagnostic.code.starts_with('L'))
            continue;
        // Replay only error-free tokens. This covers comments containing
        // malformed scalars even though their token kind is not Bad.
        affected.begin = std::min(affected.begin, diagnostic.span.begin);
        affected.end = std::max(affected.end, diagnostic.span.end);
    }
}

size_t Relex::left_boundary(size_t offset) const {
    // Include the previous byte. Inserting LF immediately after a lone CR
    // changes the preceding newline into CRLF and moves the line start.
    if (!offset)
        return 0;
    size_t token = old.locate(offset - 1);
    while (token && old.tokens()[token - 1].tag != Tag::Newline)
        --token;
    return token;
}

size_t Relex::right_boundary(size_t offset) const {
    size_t token = old.locate(offset);
    while (token < old.tokens().size() - 1) {
        auto t = old.tokens()[token++];
        if (t.tag == Tag::Newline)
            break;
    }
    return token;
}

Relex::Relex(const Snapshot& snapshot, Source& changed, Impact change)
    : old(snapshot), next(changed) {
    auto affected = change.before;
    cover_errors(affected);
    prefix = left_boundary(affected.begin);
    suffix = right_boundary(affected.end);
    restart = old.tokens()[prefix].span.begin;
    previous_resume = old.tokens()[suffix].span.begin;
    resume = change.after.end + (previous_resume - change.before.end);
    if (resume > next.text().size() || restart > resume)
        throw std::logic_error("unsafe lexical restart interval");
}

Token Relex::reuse() {
    auto token = old.tokens().at(cursor++);
    if (token.tag == Tag::Bad)
        throw std::logic_error("replaying a lexical error");
    if (token.span.begin >= previous_resume) {
        token.span.begin = resume + (token.span.begin - previous_resume);
        token.span.end = resume + (token.span.end - previous_resume);
    }
    if (token.tag == Tag::Newline)
        next.newline(token.span.end);
    return token;
}

Token Relex::pull(Lexer& lexer) {
    Token result;
    if (cursor < prefix) {
        result = reuse();
    } else if (delivered < resume) {
        if (delivered == restart)
            lexer.offset = restart;
        result = lexer.next();
        if (result.span.end > resume || result.tag == Tag::Eof)
            throw std::logic_error("token crosses lexical checkpoint");
    } else {
        if (cursor == prefix)
            cursor = suffix;
        result = reuse();
    }
    if (result.span.begin != delivered || result.span.end > next.text().size())
        throw std::logic_error("discontinuous lexical replay");
    delivered = result.span.end;
    return result;
}

Update Relex::summary() const {
    size_t retained = prefix + old.tokens().size() - suffix;
    // EOF is always shared, even when the entire file was rescanned.
    return {retained > 1 ? "lines" : "file",
            {{restart, previous_resume}, {restart, resume}},
            retained,
            0};
}
} // namespace air4::syntax
