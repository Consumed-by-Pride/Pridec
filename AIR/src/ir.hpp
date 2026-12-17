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
    unsigned result() const { return op == "eq" || op == "ult" ? 1 : width; }
};
// An opaque pointer is not an iN: it gets a width of its own so equality checks
// keep pointers and integers apart (every iN is <= 64). Reserved headroom means
// a future address-space qualifier can ride the same field instead of a new one.
inline constexpr unsigned kPtrWidth = 1000;
inline bool is_ptr_width(unsigned width) { return width >= kPtrWidth; }
// Diagnostics and the printer say `ptr` where the width is a pointer.
inline string width_name(unsigned width) {
    return is_ptr_width(width) ? "ptr" : "i" + std::to_string(width);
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
    Params params;
    unsigned result = 0;
    vector<Block> blocks; // root/entry first
};
struct Module {
    bool low = false;
    string name;
    vector<Function> functions;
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
