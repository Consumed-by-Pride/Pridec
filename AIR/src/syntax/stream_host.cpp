#include "../result.hpp"
#include "air4_stream.h"
#include "guard.hpp"
#include "stream.hpp"
struct air4_stream {
    air4::syntax::spec::Stream parser;
    explicit air4_stream(size_t limit) : parser(limit) {}
};
extern "C" int air4_stream_open(size_t limit, air4_stream** out) {
    if (!out)
        return AIR4_INVALID;
    *out = nullptr;
    if (limit > 65536)
        return AIR4_INVALID;
    return air4::abi::protect([&] { *out = new air4_stream(limit); });
}
extern "C" int air4_stream_feed(air4_stream* stream, const char* chunk, size_t length) {
    if (!stream || !chunk)
        return AIR4_INVALID;
    return air4::abi::protect([&] { stream->parser.feed({chunk, length}); });
}
extern "C" int air4_stream_finish(air4_stream* stream) {
    if (!stream)
        return AIR4_INVALID;
    return air4::abi::protect([&] { stream->parser.finish(); });
}
extern "C" int air4_stream_report(const air4_stream* stream, char** out) {
    return air4::abi::respond(out, [&] {
        if (!stream)
            throw std::invalid_argument("missing stream");
        return air4::abi::copy_result(out, stream->parser.report(), AIR4_OK);
    });
}
extern "C" void air4_stream_close(air4_stream* stream) { delete stream; }
