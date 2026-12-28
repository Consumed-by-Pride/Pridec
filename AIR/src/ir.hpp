#pragma once
#include <cstdint>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace air4 {
using std::string;
using std::vector;
struct Location {
    size_t line = 1, column = 1;
    [[noreturn]] void fail(const string& why) const {
        throw std::invalid_argument(std::to_string(line) + ":" + std::to_string(column) + ": " + why);
    }
};
struct Param { string name; unsigned width; };
using Params = vector<Param>;
struct Value {
    Location at;
    string text;
    unsigned width = 0; // literal annotation in AIR; inferred in LAIR
};
struct Binding {
    Location at;
    string name, op; // primitive or @callee
    vector<Value> args;
    unsigned width = 0; // primitive operand width or call result width
    // Additional result names — asm bindings only (the outputs of a
    // multi-output inline assembly). Empty for every other operation.
    vector<string> extras;
    unsigned result() const {
        return op == "eq" || op == "ult" || op == "slt" || op == "feq" || op == "flt" || op == "fle"
                   ? 1
                   : width;
    }
};
// An opaque pointer is not an iN: it gets a width of its own so equality checks
// keep pointers and integers apart (every iN is <= 64). Reserved headroom means
// a future address-space qualifier can ride the same field instead of a new one.
inline constexpr unsigned kPtrWidth = 1000;
inline constexpr unsigned kF32Width = 1001;
inline constexpr unsigned kF64Width = 1002;
inline bool is_ptr_width(unsigned width) { return width == kPtrWidth; }
inline bool is_float_width(unsigned width) {
    return width == kF32Width || width == kF64Width;
}
// The integer widths are 1..64; anything else in that range is not one.
inline bool is_int_width(unsigned width) { return width >= 1 && width <= 64; }
// Diagnostics and the printer name each width family itself.
inline string width_name(unsigned width) {
    if (width == kPtrWidth) return "ptr";
    if (width == kF32Width) return "f32";
    if (width == kF64Width) return "f64";
    return "i" + std::to_string(width);
}
// Bit size for equal-size reinterpretation (`bitcast`); 0 = not bitcastable.
inline unsigned bit_width(unsigned width) {
    if (width == kF32Width) return 32;
    if (width == kF64Width) return 64;
    if (width == kPtrWidth) return 0;
    return is_int_width(width) ? width : 0;
}
struct Edge { string label; vector<Value> args; };
enum class Kind { Cut, Join, If, Jump, Trap, Branch, Return };
struct End {
    Location at;
    Kind kind = Kind::Trap;
    Value value; // condition, cut or return
    vector<Edge> edges; // jump or branch
    string dest; // join declaration or cut target
    Params params;
    size_t first = 0, second = 0; // AIR child bodies: target/start or yes/no
};
struct Block {
    Location at;
    string label;
    Params params;
    vector<Binding> bindings;
    End end;
};
struct Function {
    Location at;
    string name, exit;
    bool exported = false;
    bool is_extern = false; // `extern def @f(...) -> T;` — signature only
    bool variadic = false;  // trailing `...` — fixed prefix, free tail
    Params params;
    unsigned result = 0;
    vector<Block> blocks; // root/entry first
};
// A module-level storage binding: `global @g : T = init;` defines bytes,
// `extern global @g : T;` names bytes owned by another object file. Bodies
// take their address with `gptr(@g) : ptr`.
struct Global {
    Location at;
    string name;
    unsigned width = 0;
    bool is_extern = false;
    bool exported = false; // `pub global` — an exported definition
    Value init;            // defined globals carry a literal initializer
    // A byte blob: `global @g : u8 = "..." : u8;`. `bytes` holds the decoded
    // string (escapes resolved; `\\0` is a NUL byte).
    bool blob = false;
    std::string bytes;
};
struct Module {
    bool low = false;
    string name;
    vector<Function> functions;
    vector<Global> globals;
};
Module read(std::string_view text);
void verify(Module& m);
void lower(Module& verified);
string write(const Module& verified);

struct Flow {
    vector<vector<size_t>> predecessors;
    vector<size_t> order; // reachable blocks, reverse postorder
    explicit Flow(const Function& f);
    vector<vector<size_t>> dominator_tree() const;
};
} // namespace air4
