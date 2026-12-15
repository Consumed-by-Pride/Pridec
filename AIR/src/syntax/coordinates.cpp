#include "document.hpp"

namespace air4::syntax {
namespace {
// Unicode scalar decoding is shared with the scanner. Malformed input is
// still navigable: one ill-formed byte is one replacement code unit, exactly
// as in the UTF-8 recovery JSON. A valid astral scalar occupies two units.
struct Step {
    size_t bytes;
    size_t units;
};
Step step(string_view rest) {
    auto n = scalar_size(rest);
    if (!n)
        return {1, 1};
    return {n, n == 4 ? 2u : 1u};
}
} // namespace

Point Snapshot::point_at(size_t byte) const {
    if (byte > bytes.size())
        throw std::invalid_argument("byte outside document");
    auto location = source.position(byte);
    auto line = source.line(location.line);
    auto column = location.column - 1;
    if (column > line.size())
        throw std::invalid_argument("position splits CRLF");
    Point point{location.line - 1, 0};
    while (column) {
        auto width = step(line);
        if (width.bytes > column)
            throw std::invalid_argument("position splits UTF-8 scalar");
        point.units += width.units;
        line.remove_prefix(width.bytes);
        column -= width.bytes;
    }
    return point;
}

size_t Snapshot::byte_at(Point point) const {
    if (point.row >= source.position(bytes.size()).line)
        throw std::invalid_argument("line outside document");
    auto line = source.line(point.row + 1);
    size_t offset = static_cast<size_t>(line.data() - bytes.data());
    while (point.units) {
        if (line.empty())
            throw std::invalid_argument("column outside line");
        auto width = step(line);
        if (width.units > point.units)
            throw std::invalid_argument("position splits surrogate pair");
        offset += width.bytes;
        point.units -= width.units;
        line.remove_prefix(width.bytes);
    }
    return offset;
}

string point_json(Point point) {
    return "{\"line\":" + std::to_string(point.row) +
           ",\"character\":" + std::to_string(point.units) + "}";
}
} // namespace air4::syntax
