#include "source.hpp"
#include <algorithm>

namespace air4::syntax {
namespace {
// Decode one Unicode scalar without accepting CESU-8 surrogate pairs,
// modified UTF-8 NUL, overlong encodings, or the obsolete five-byte form.
enum class Fault {
    None,
    Empty,
    Continuation,
    Overlong,
    OutOfRange,
    Truncated,
    BadContinuation,
    Surrogate
};
struct Decoded {
    uint32_t value = 0;
    unsigned width = 0;
    Fault fault = Fault::None;
    size_t offending = 0;
};
Decoded failure(Fault fault, size_t offending = 0) { return {0, 0, fault, offending}; }
Decoded decode(string_view input) {
    if (input.empty())
        return failure(Fault::Empty);
    auto lead = static_cast<unsigned char>(input.front());
    if (lead < 0x80)
        return {lead, 1};
    if (lead < 0xc0)
        return failure(Fault::Continuation);
    if (lead < 0xc2)
        return failure(Fault::Overlong);
    if (lead > 0xf4)
        return failure(Fault::OutOfRange);
    unsigned width = lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4;
    uint32_t value = lead & (0x7fu >> width);
    for (unsigned i = 1; i < width; ++i) {
        if (input.size() == i)
            return failure(Fault::Truncated, i);
        auto byte = static_cast<unsigned char>(input[i]);
        if ((byte & 0xc0) != 0x80)
            return failure(Fault::BadContinuation, i);
        if (i == 1) {
            if (lead == 0xe0 && byte < 0xa0)
                return failure(Fault::Overlong, i);
            if (lead == 0xed && byte >= 0xa0)
                return failure(Fault::Surrogate, i);
            if (lead == 0xf0 && byte < 0x90)
                return failure(Fault::Overlong, i);
            if (lead == 0xf4 && byte >= 0x90)
                return failure(Fault::OutOfRange, i);
        }
        value = (value << 6) | (byte & 0x3f);
    }
    return {value, width};
}
string codepoint(uint32_t value) {
    constexpr char digits[] = "0123456789ABCDEF";
    string hex;
    do {
        hex.push_back(digits[value & 15]);
        value >>= 4;
    } while (value || hex.size() < 4);
    std::reverse(hex.begin(), hex.end());
    return "U+" + hex;
}

// Classify particularly hard-to-see input without rendering it verbatim
// in a terminal. No replacement or Unicode folding is implicit.
string_view invisible(uint32_t cp) {
    switch (cp) {
    case 0x00a0:
        return "no-break space";
    case 0x00ad:
        return "soft hyphen";
    case 0x061c:
        return "Arabic letter mark";
    case 0x200b:
        return "zero-width space";
    case 0x200c:
        return "zero-width non-joiner";
    case 0x200d:
        return "zero-width joiner";
    case 0x200e:
        return "left-to-right mark";
    case 0x200f:
        return "right-to-left mark";
    case 0x2028:
        return "Unicode line separator";
    case 0x2029:
        return "Unicode paragraph separator";
    case 0x202f:
        return "narrow no-break space";
    case 0x2060:
        return "word joiner";
    case 0xfeff:
        return "byte order mark";
    default:
        break;
    }
    if (cp >= 0x202a && cp <= 0x202e)
        return "bidirectional formatting control";
    if (cp >= 0x2066 && cp <= 0x2069)
        return "bidirectional isolate control";
    if (cp >= 0x2000 && cp <= 0x200a)
        return "Unicode spacing character";
    if (cp >= 0xfe00 && cp <= 0xfe0f)
        return "variation selector";
    return {};
}
} // namespace

size_t scalar_size(string_view bytes) {
    if (!bytes.empty() && static_cast<unsigned char>(bytes[0]) < 0x80)
        return 1;
    return decode(bytes).width;
}

string unicode_description(string_view scalar) {
    auto c = decode(scalar);
    if (!c.width)
        throw std::logic_error("description of invalid scalar");
    auto name = invisible(c.value);
    auto result = codepoint(c.value);
    if (!name.empty())
        result += " (" + string(name) + ")";
    return result;
}

string utf8_error(string_view bytes) {
    auto reason = decode(bytes);
    string message = "invalid UTF-8: ";
    switch (reason.fault) {
    case Fault::Continuation:
        return message + "unexpected continuation byte " + escape_byte(bytes.front());
    case Fault::Overlong:
        return message + "overlong encoding";
    case Fault::OutOfRange:
        return message + "encoding exceeds U+10FFFF";
    case Fault::Truncated:
        return message + "truncated scalar at end of file";
    case Fault::BadContinuation:
        return message + "expected continuation at byte +" + std::to_string(reason.offending) +
               ", found " + escape_byte(bytes[reason.offending]);
    case Fault::Surrogate:
        return message + "surrogate code point is not a Unicode scalar";
    case Fault::None:
    case Fault::Empty:
        throw std::logic_error("no malformed input to diagnose");
    }
    throw std::logic_error("invalid Unicode fault");
}
} // namespace air4::syntax
