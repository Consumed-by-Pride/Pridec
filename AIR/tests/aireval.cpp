// aireval — evaluate one function of an emitted AIR 4 program, either over an
// argument sweep (one integer parameter, what `pride-run` uses) or once with an
// explicit argument list (`--at A,B,...`, any arity, including none).
//
// The compiler ends at AIR 4: there is no backend, so nothing executes a .pie
// program. That leaves emitter changes (control-flow shapes, dispatch) with
// shape tests only. This tool closes the gap the cheap way: it lowers the AIR
// text and evaluates it with an independent oracle, so an emitted program can
// be checked against expected results and two emitter shapes can be diffed on
// identical inputs:
//
//   ./pfrontc case.pie --emit-air4 -o /tmp/old.air    # before a change
//   ./pfrontc case.pie --emit-air4 -o /tmp/new.air    # after a change
//   build/aireval /tmp/old.air @classify 0 40 | tail -1
//   build/aireval /tmp/new.air @classify 0 40 | tail -1
//
// Both must print the same `checksum`; `steps` is the dynamic work of the
// sweep (blocks executed), which is the number a dispatch rewrite is trying
// to lower. The machine below is a deliberate copy-in-spirit of the oracle in
// tests/optimize.cpp: it shares no compile/opt code with the library, so it
// cannot agree by construction. The duplication between the two test oracles
// stays — independence, not brevity, is the point of both.
//
// The machine itself runs in two phases. Preparation (once per module, after
// verify+lower) resolves every name to a numbered slot, every literal to its
// bits, every block label to an index and every callee to a function index,
// so the hot loop never touches a string map or re-parses a literal. Execution
// is an explicit frame stack: interpreted calls push frames instead of
// recursing in C++, so the depth budget (64, as before) is a counted policy
// rather than a host-stack property, and a trap unwinds the whole observation
// exactly as the recursive version did. Observable behavior — values, trap
// and error lines, steps, checksum, exit codes — is unchanged from the
// string-map oracle; the pinned sweep in tests/aireval.sh proves it.
#include "optimize.hpp"
#include "version.hpp"
#include "syntax/witness.hpp"
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace {
using namespace air4;

// ---------------------------------------------------------------------------
// Prepared form: the module after name resolution.
//
// A slot is one value cell in a frame: function parameters first, then block
// parameters and binding results in first-appearance order. Slot widths are
// recorded because several primitives need the *operand* width (signed
// comparison, signed conversion), which LAIR spells only on the defining
// binding. Literals are parsed once, here, with the same decimal stoull the
// old per-lookup `get` used. `@name` operands are globals (only `gptr`
// produces them in practice) and resolve to their cell address immediately.
struct Operand {
    enum class Kind { Slot, Imm } kind = Kind::Imm;
    size_t slot = 0;
    uint64_t imm = 0;
    unsigned width = 0; // slot width, or the literal's annotated width
};

struct Instr {
    string op;
    vector<Operand> args;
    size_t result = 0;
    unsigned width = 0; // result width as the verifier annotated it
    int callee = -1;    // function index for direct calls, else -1
};

struct PreparedEdge {
    size_t target = 0;
    vector<Operand> args;
};

struct PreparedBlock {
    vector<Instr> instrs;
    Kind end_kind = Kind::Trap;
    Operand end_value;                 // Branch condition / Return value
    vector<PreparedEdge> edges;        // Branch: 2, Jump: 1
    std::vector<size_t> param_slots;   // filled from the target block
};

struct PreparedFn {
    string name;
    size_t arity = 0;
    vector<unsigned> slot_widths;
    vector<PreparedBlock> blocks;
};

struct Prepared {
    vector<PreparedFn> fns;
    std::unordered_map<string, size_t> by_name;
};

// Every allocation owns a 64K-cell window: its base key is the offset-0 cell
// and `addr` adds the in-window offset. Stack ids hand out 1, 2, 3, ... shifted
// into bits 16 and up; globals sit far above them (bit 48), one window each.
inline constexpr uint64_t kGlobalBase = uint64_t{1} << 48;
// A code pointer (`fnptr(@f)`) is kCodeBase + the callee's function index. It
// sits between the stack ids and the global cells, so `calli` can decode it
// and reject anything that is not a function's address.
inline constexpr uint64_t kCodeBase = uint64_t{1} << 40;

uint64_t mask_of(unsigned width) {
    if (width == 0 || width >= 64)
        return ~uint64_t{0};
    return (uint64_t{1} << width) - 1;
}

// Sign-extend the low `width` bits of `v`, the oracle's one signedness rule:
// values are stored pre-masked, width says where the sign bit sits.
int64_t signed_value(uint64_t v, unsigned width) {
    if (width == 0 || width >= 64)
        return static_cast<int64_t>(v);
    v &= mask_of(width);
    if (v & (uint64_t{1} << (width - 1)))
        return static_cast<int64_t>(v) - (static_cast<int64_t>(1) << width);
    return static_cast<int64_t>(v);
}

float float32_of(uint64_t bits) {
    const uint32_t b = static_cast<uint32_t>(bits);
    float f;
    std::memcpy(&f, &b, sizeof f);
    return f;
}

double float64_of(uint64_t bits) {
    double d;
    std::memcpy(&d, &bits, sizeof d);
    return d;
}

uint64_t float32_bits(float f) {
    uint32_t b;
    std::memcpy(&b, &f, sizeof b);
    return b;
}

uint64_t float64_bits(double d) {
    uint64_t b;
    std::memcpy(&b, &d, sizeof b);
    return b;
}

// Literal text -> stored bits, once. Float-width literals are decimal text
// (`1.5`, or a plain integer denoting that exact float value in a float
// context) and must parse as floats — the old oracle's stoull saw only the
// integer part. Integer literals keep the historical stoull behavior.
uint64_t literal_bits(const string& text, unsigned width) {
    if (width == kF32Width)
        return float32_bits(std::strtof(text.c_str(), nullptr));
    if (width == kF64Width)
        return float64_bits(std::strtod(text.c_str(), nullptr));
    return std::stoull(text);
}

Prepared prepare(const Module& module) {
    Prepared out;
    std::unordered_map<string, uint64_t> global_addr;
    for (size_t i = 0; i < module.globals.size(); ++i)
        global_addr.emplace(module.globals[i].name, kGlobalBase + (uint64_t(i) << 16));
    // Callee names resolve module-wide up front: a call may target a
    // function defined later in the file (mutual recursion, forward calls).
    for (size_t fi = 0; fi < module.functions.size(); ++fi)
        out.by_name.emplace(module.functions[fi].name, fi);
    for (size_t fi = 0; fi < module.functions.size(); ++fi) {
        const Function& f = module.functions[fi];
        PreparedFn pf;
        pf.name = f.name;
        pf.arity = f.params.size();
        if (f.is_extern) {
            out.fns.push_back(std::move(pf));
            continue;
        }
        // Pass 1: allocate a slot for every value name — parameters, then
        // per block its parameters and binding results (asm extras too, so
        // slot indices stay stable even though asm itself never computes).
        std::unordered_map<string, size_t> slots;
        auto slot_for = [&](const string& name, unsigned width) -> size_t {
            const auto it = slots.find(name);
            if (it != slots.end())
                return it->second;
            const size_t slot = pf.slot_widths.size();
            slots.emplace(name, slot);
            pf.slot_widths.push_back(width);
            return slot;
        };
        for (const auto& p : f.params)
            slot_for(p.name, p.width);
        for (const auto& block : f.blocks) {
            for (const auto& p : block.params)
                slot_for(p.name, p.width);
            for (const auto& inst : block.bindings) {
                slot_for(inst.name, inst.result());
                for (const auto& extra : inst.extras)
                    slot_for(extra, inst.width);
            }
        }
        // Block label -> index, for edge resolution in pass 2.
        std::unordered_map<string, size_t> block_index;
        for (size_t i = 0; i < f.blocks.size(); ++i)
            block_index.emplace(f.blocks[i].label, i);
        // Pass 2: resolve operands, callees and edges. A literal's width is
        // not reliably stamped on the Value (LAIR writes it as the binding
        // annotation; the verifier resolves it from context without storing
        // it back), so each operand is prepared with the context width the
        // verifier itself used — binary ops take the binding width, calls
        // take the callee's parameter widths, edges the target block's,
        // `ret` the function's result width. A parser-stamped width (AIR
        // suffixes) always wins over context.
        auto operand = [&](const Value& v, const Location& at,
                           unsigned context_width = 0) -> Operand {
            Operand o;
            if (v.text.starts_with('%')) {
                const auto it = slots.find(v.text);
                if (it == slots.end())
                    at.fail("unresolved value " + v.text + " in @" +
                            f.name.substr(1));
                o.kind = Operand::Kind::Slot;
                o.slot = it->second;
                o.width = pf.slot_widths[o.slot];
                return o;
            }
            if (v.text.starts_with('@')) {
                const auto it = global_addr.find(v.text);
                if (it == global_addr.end())
                    at.fail("unknown global " + v.text + " in @" +
                            f.name.substr(1));
                o.kind = Operand::Kind::Imm;
                o.imm = it->second;
                o.width = kPtrWidth;
                return o;
            }
            o.kind = Operand::Kind::Imm;
            o.width = v.width ? v.width : context_width;
            o.imm = literal_bits(v.text, o.width);
            return o;
        };
        pf.blocks.resize(f.blocks.size());
        for (size_t bi = 0; bi < f.blocks.size(); ++bi) {
            const Block& block = f.blocks[bi];
            PreparedBlock& pb = pf.blocks[bi];
            for (const auto& p : block.params)
                pb.param_slots.push_back(slots.at(p.name));
            pb.instrs.reserve(block.bindings.size());
            for (const auto& inst : block.bindings) {
                Instr in;
                in.op = inst.op;
                in.width = inst.width;
                in.result = slots.at(inst.name);
                if (inst.op.starts_with('@')) {
                    const auto callee = out.by_name.find(inst.op);
                    if (callee == out.by_name.end())
                        inst.at.fail("call to unknown function " + inst.op);
                    in.callee = static_cast<int>(callee->second);
                }
                if (inst.op == "fnptr") {
                    // The operand names a function, not a global cell: it
                    // becomes an immediate code pointer, no lookup by value.
                    const auto fn = out.by_name.find(inst.args[0].text);
                    if (fn == out.by_name.end())
                        inst.at.fail("fnptr of unknown function " + inst.args[0].text);
                    Operand o;
                    o.kind = Operand::Kind::Imm;
                    o.width = kPtrWidth;
                    o.imm = kCodeBase + fn->second;
                    in.args.push_back(o);
                    pb.instrs.push_back(std::move(in));
                    continue;
                }
                in.args.reserve(inst.args.size());
                for (size_t ai = 0; ai < inst.args.size(); ++ai) {
                    unsigned ctx = inst.width; // binary ops: operand width
                    if (inst.op == "fpext")
                        ctx = kF32Width;
                    else if (inst.op == "fptrunc")
                        ctx = kF64Width;
                    else if (inst.op == "trunc" || inst.op == "zext" ||
                             inst.op == "sext" || inst.op == "sitofp" ||
                             inst.op == "uitofp" || inst.op == "fptosi" ||
                             inst.op == "fptoui" || inst.op == "bitcast")
                        ctx = 0; // source keeps its own (slot/stamped) width
                    else if (inst.op == "select")
                        ctx = ai == 0 ? 1 : inst.width;
                    else if (inst.op == "store")
                        ctx = ai == 1 ? inst.width : 0;
                    else if (inst.op == "load" || inst.op == "vload" ||
                             inst.op == "vstore" || inst.op == "stack" ||
                             inst.op == "addr" || inst.op == "asm")
                        ctx = 0; // ptr/integer positions: stoull semantics
                    else if (in.callee >= 0) {
                        const auto& params =
                            module.functions[static_cast<size_t>(in.callee)].params;
                        ctx = ai < params.size() ? params[ai].width : 0;
                    }
                    in.args.push_back(operand(inst.args[ai], inst.at, ctx));
                }
                pb.instrs.push_back(std::move(in));
            }
            pb.end_kind = block.end.kind;
            // Only Branch/Return carry a value; reading one off a Jump or
            // Trap end would parse its (empty) default text as a literal.
            if (block.end.kind == Kind::Branch)
                pb.end_value = operand(block.end.value, block.end.at, 1);
            else if (block.end.kind == Kind::Return)
                pb.end_value = operand(block.end.value, block.end.at, f.result);
            for (const auto& edge : block.end.edges) {
                PreparedEdge pe;
                const auto target = block_index.find(edge.label);
                if (target == block_index.end())
                    block.end.at.fail("jump to unknown block " + edge.label);
                pe.target = target->second;
                const auto& target_params = f.blocks[pe.target].params;
                for (size_t ai = 0; ai < edge.args.size(); ++ai)
                    pe.args.push_back(operand(
                        edge.args[ai], block.end.at,
                        ai < target_params.size() ? target_params[ai].width : 0));
                pb.edges.push_back(std::move(pe));
            }
        }
        out.fns.push_back(std::move(pf));
    }
    return out;
}

// Bytes a value of width `w` occupies in memory. Unknown or pointer-sized
// widths take eight; a 1-bit value takes one byte.
unsigned mem_bytes(unsigned w) {
    if (w == 0 || w >= 64)
        return 8;
    return w == 1 ? 1 : (w + 7) / 8;
}

// ---------------------------------------------------------------------------
// The machine: explicit frames over the prepared module.
//
// Counters keep the old oracle's exact observable meanings:
//   fuel  — one pool for the whole process, spent per block entered;
//           exhaustion is the "step budget" error. Never reset per case.
//   steps — blocks entered, across every observation and call.
//   memory / next_slot — the toy store and stack-id supply, likewise
//           process-wide: a sweep's cases observe one continuous store,
//           exactly as the string-map oracle behaved.
struct Machine {
    const Prepared& prepared;
    const Module& module;
    size_t fuel = 200000;
    uint64_t next_slot = 1; // stack() ids, handed out in order, never reused
    // pride_gcell_init(id, ...): one cell per id for the whole run, as the
    // runtime keeps it (pride_abi.c). id -> base key of the cell's window.
    std::map<uint64_t, uint64_t> gcells;
    // Byte-addressed: each address holds one byte (air.md: `addr` advances by
    // bytes, globals are one i8 cell per byte). A store writes its value's bytes
    // little-endian and a load assembles the bytes its width names, so a load
    // of a narrower type sees the low bytes of a wider store, as the machine does.
    std::map<uint64_t, uint8_t> memory;
    uint64_t steps = 0;

    void store_bytes(uint64_t addr, uint64_t bits, unsigned n) {
        for (unsigned j = 0; j < n; ++j)
            memory[addr + j] = uint8_t(bits >> (8 * j));
    }

    explicit Machine(const Prepared& p, const Module& m) : prepared(p), module(m) {
        // Defined globals start with their initializer bits (masked to the
        // declared width when it is an integer width); extern globals are
        // zero cells owned by another object file, modelled as empty.
        for (size_t i = 0; i < module.globals.size(); ++i) {
            const Global& g = module.globals[i];
            if (g.is_extern)
                continue;
            if (g.blob) {
                // A byte blob: byte j is the cell at base + j, the address
                // `addr(gptr(@g), j)` reaches.
                const uint64_t base = kGlobalBase + (uint64_t(i) << 16);
                for (size_t j = 0; j < g.bytes.size(); ++j)
                    memory[base + j] = uint8_t(g.bytes[j]);
                continue;
            }
            uint64_t bits = literal_bits(g.init.text, g.width);
            if (is_int_width(g.width))
                bits &= mask_of(g.width);
            store_bytes(kGlobalBase + (uint64_t(i) << 16), bits, mem_bytes(g.width));
        }
    }

    struct Frame {
        const PreparedFn* fn;
        size_t block = 0;
        size_t next = 0; // next binding to execute in `block`
        vector<uint64_t> vars;
        size_t ret_slot = 0; // caller's result slot, on return
    };

    uint64_t value_of(const Frame& frame, const Operand& o) const {
        return o.kind == Operand::Kind::Slot ? frame.vars[o.slot] : o.imm;
    }

    vector<uint64_t> values_of(const Frame& frame, const vector<Operand>& ops) const {
        vector<uint64_t> out;
        out.reserve(ops.size());
        for (const Operand& o : ops)
            out.push_back(value_of(frame, o));
        return out;
    }

    // Entering a block costs one fuel and counts one step — the same two
    // counters the recursive oracle incremented at the top of its loop.
    void enter_block() {
        if (fuel == 0)
            throw std::runtime_error("step budget");
        --fuel;
        ++steps;
    }

    Frame make_frame(size_t fn_index, const vector<uint64_t>& input, size_t ret_slot) {
        const PreparedFn& pf = prepared.fns.at(fn_index);
        if (pf.blocks.empty())
            throw std::out_of_range("trap"); // extern callee: no body to run
        Frame frame{&pf, 0, 0, vector<uint64_t>(pf.slot_widths.size(), 0), ret_slot};
        for (size_t i = 0; i < input.size() && i < pf.arity; ++i)
            frame.vars[i] = input[i]; // parameters occupy the first slots
        return frame;
    }

    uint64_t run(size_t fn_index, const vector<uint64_t>& input) {
        vector<Frame> frames;
        frames.push_back(make_frame(fn_index, input, 0));
        enter_block();
        while (!frames.empty()) {
            Frame& frame = frames.back();
            const PreparedBlock& block = frame.fn->blocks.at(frame.block);
            if (frame.next < block.instrs.size()) {
                const Instr& inst = block.instrs[frame.next++];
                if (inst.op == "calli") {
                    // Indirect call: args[0] is the code pointer, the rest are
                    // the callee's arguments. Anything that is not a function's
                    // code address traps, as an extern callee does.
                    const vector<uint64_t> all = values_of(frame, inst.args);
                    const uint64_t target = all[0];
                    if (target < kCodeBase || target - kCodeBase >= prepared.fns.size())
                        throw std::out_of_range("trap");
                    if (frames.size() > 64)
                        throw std::runtime_error("recursion budget");
                    const vector<uint64_t> argv(all.begin() + 1, all.end());
                    const size_t slot = inst.result;
                    frames.push_back(make_frame(static_cast<size_t>(target - kCodeBase), argv, slot));
                    enter_block();
                    continue;
                }
                if (inst.callee >= 0) {
                    if (frames.size() > 64)
                        throw std::runtime_error("recursion budget");
                    vector<uint64_t> argv = values_of(frame, inst.args);
                    const size_t callee = static_cast<size_t>(inst.callee);
                    const size_t slot = inst.result;
                    if (module.functions[callee].is_extern &&
                        module.functions[callee].name == "@pride_gcell_init") {
                        // The runtime's global-cell constructor: copy the
                        // initializer cells [p, p+size) into a fresh window
                        // and hand back its base key (the cell address).
                        // The first call for an id creates the cell and copies the
                        // initializer into it; later calls return the same
                        // cell and ignore the initializer, as the runtime does.
                        const uint64_t id = argv.at(0);
                        const uint64_t from = argv.at(1), size = argv.at(2);
                        auto found = gcells.find(id);
                        if (found != gcells.end()) {
                            frame.vars[slot] = found->second;
                            continue;
                        }
                        const uint64_t base = next_slot++ << 16;
                        gcells[id] = base;
                        std::vector<std::pair<uint64_t, uint64_t>> copies;
                        for (auto it = memory.lower_bound(from);
                             it != memory.end() && it->first < from + size; ++it)
                            copies.emplace_back(it->first - from, it->second);
                        for (const auto& c : copies)
                            memory[base + c.first] = c.second;
                        frame.vars[slot] = base;
                        continue;
                    }
                    frames.push_back(make_frame(callee, argv, slot));
                    enter_block();
                    continue;
                }
                frame.vars[inst.result] = compute(frame, inst);
                continue;
            }
            // End of block: perform the transfer.
            switch (block.end_kind) {
            case Kind::Return: {
                const uint64_t result = value_of(frame, block.end_value);
                const size_t slot = frame.ret_slot;
                frames.pop_back();
                if (frames.empty())
                    return result;
                frames.back().vars[slot] = result;
                break;
            }
            case Kind::Trap:
                throw std::out_of_range("trap");
            case Kind::Branch: {
                const size_t way = value_of(frame, block.end_value) != 0 ? 0 : 1;
                transfer(frame, block.edges.at(way));
                break;
            }
            case Kind::Jump:
                transfer(frame, block.edges.at(0));
                break;
            default:
                // If/Join/Cut survive only in unlowered AIR; load() lowers
                // before preparing, so reaching one here means a caller
                // bypassed load(). Report it as an observation error.
                throw std::runtime_error("unlowered transfer reached the interpreter");
            }
        }
        throw std::runtime_error("step budget"); // unreachable: Return exits
    }

    void transfer(Frame& frame, const PreparedEdge& edge) {
        const PreparedBlock& target = frame.fn->blocks.at(edge.target);
        // Simultaneous binding: evaluate every argument before assigning
        // any parameter, so swapping edge operands means what it says.
        vector<uint64_t> argv = values_of(frame, edge.args);
        for (size_t i = 0; i < argv.size() && i < target.param_slots.size(); ++i)
            frame.vars[target.param_slots[i]] = argv[i];
        frame.block = edge.target;
        frame.next = 0;
        enter_block();
    }

    uint64_t compute(const Frame& frame, const Instr& inst) {
        const vector<uint64_t> a = values_of(frame, inst.args);
        const string& op = inst.op;
        const unsigned w = inst.width;
        if (op == "fnptr")
            return a[0]; // prepared as an immediate code pointer
        if (op == "eq")
            return uint64_t(a[0] == a[1]);
        if (op == "ult")
            return uint64_t(a[0] < a[1]);
        if (op == "slt")
            return uint64_t(signed_value(a[0], w) < signed_value(a[1], w));
        if (op == "and")
            return a[0] & a[1];
        if (op == "or")
            return a[0] | a[1];
        if (op == "xor")
            return a[0] ^ a[1];
        if (op == "shl" || op == "sar" || op == "shr") {
            const uint64_t m = mask_of(w);
            const uint64_t n = a[1] & m;
            if (op == "shl")
                return n >= w ? 0 : (a[0] << n) & m;
            if (op == "shr")
                return n >= w ? 0 : (a[0] & m) >> n;
            return n >= w ? (signed_value(a[0], w) < 0 ? m : 0)
                          : static_cast<uint64_t>(signed_value(a[0], w) >> n) & m;
        }
        // `add`/`sub`/`mul` are float ops too when the binding width is
        // f32/f64 (the verifier resolves the width from the operands); only
        // fdiv and the float comparisons have float-only spellings.
        if (op == "add" || op == "sub" || op == "mul") {
            if (is_float_width(w)) {
                if (w == kF32Width) {
                    const float x = float32_of(a[0]), y = float32_of(a[1]);
                    return float32_bits(op == "add" ? x + y : op == "sub" ? x - y : x * y);
                }
                const double x = float64_of(a[0]), y = float64_of(a[1]);
                return float64_bits(op == "add" ? x + y : op == "sub" ? x - y : x * y);
            }
            return op == "add" ? (a[0] + a[1]) & mask_of(w)
                 : op == "sub" ? (a[0] - a[1]) & mask_of(w)
                               : (a[0] * a[1]) & mask_of(w);
        }
        if (op == "trunc")
            return a[0] & mask_of(w);
        if (op == "zext" || op == "sext" || op == "bitcast")
            return a[0]; // values stay pre-masked in their slots
        if (op == "select")
            return a[0] ? a[1] : a[2]; // the condition is i1
        if (op == "stack")
            return next_slot++ << 16; // base key: the offset-0 cell of its window
        // `vstore`/`vload` are the volatile forms (air.md): same operands and
        // result, and the evaluator models no device, so they access the cell
        // exactly as `store`/`load` do.
        if (op == "store" || op == "vstore") {
            const unsigned vw = inst.args.size() > 1 && inst.args[1].width ? inst.args[1].width : w;
            store_bytes(a[0], a[1], mem_bytes(vw));
            return a[1];
        }
        if (op == "load" || op == "vload") {
            uint64_t v = 0;
            const unsigned n = mem_bytes(w);
            for (unsigned j = 0; j < n; ++j) {
                const auto found = memory.find(a[0] + j);
                if (found != memory.end())
                    v |= uint64_t(found->second) << (8 * j);
            }
            return v & mask_of(w);
        }
        if (op == "gptr")
            return a[0]; // prepared to the global's cell address
        if (op == "addr") {
            // `addr base, index, scale` is `base + index*scale` within the
            // base's 64K window. The base is already a window key (see stack
            // and gptr), so the offset goes in the low 16 bits and a load or
            // store through the base alone hits the same cell as addr(base, 0).
            // Offsets past 16 bits still wrap inside the window.
            // The base may itself carry an offset (addr(tx + 14, 10) is tx + 24),
            // so the offset is added within the window, not XORed into it.
            const uint64_t off = a.size() > 2 ? a[1] * a[2] : a[1];
            const uint64_t window = a[0] & ~uint64_t{0xFFFF};
            return window | (((a[0] & 0xFFFF) + off) & 0xFFFF);
        }
        // fdiv/feq/flt/fle: values are bit patterns in cells; the binding
        // width (kF32Width/kF64Width) picks the interpretation. Single
        // precision computes in float so results round once, as stored.
        if (op == "fdiv" || op == "feq" || op == "flt" || op == "fle") {
            if (w == kF32Width) {
                const float x = float32_of(a[0]), y = float32_of(a[1]);
                if (op == "fdiv") return float32_bits(x / y);
                if (op == "feq") return uint64_t(x == y);
                if (op == "flt") return uint64_t(x < y);
                return uint64_t(x <= y);
            }
            const double x = float64_of(a[0]), y = float64_of(a[1]);
            if (op == "fdiv") return float64_bits(x / y);
            if (op == "feq") return uint64_t(x == y);
            if (op == "flt") return uint64_t(x < y);
            return uint64_t(x <= y);
        }
        if (op == "fpext")
            return float64_bits(static_cast<double>(float32_of(a[0])));
        if (op == "fptrunc")
            return float32_bits(static_cast<float>(float64_of(a[0])));
        if (op == "sitofp" || op == "uitofp") {
            const unsigned in_width = inst.args[0].width;
            const double d = op == "sitofp"
                                 ? static_cast<double>(signed_value(a[0], in_width))
                                 : static_cast<double>(a[0] & mask_of(in_width));
            return w == kF32Width ? float32_bits(static_cast<float>(d)) : float64_bits(d);
        }
        if (op == "fptosi" || op == "fptoui") {
            const double d = inst.args[0].width == kF32Width
                                 ? static_cast<double>(float32_of(a[0]))
                                 : float64_of(a[0]);
            if (std::isnan(d))
                return 0;
            if (op == "fptosi") {
                if (w >= 64)
                    return d >= 9223372036854775808.0 ? static_cast<uint64_t>(INT64_MAX)
                         : d < -9223372036854775808.0 ? static_cast<uint64_t>(INT64_MIN)
                                                      : static_cast<uint64_t>(static_cast<int64_t>(d));
                const double hi = std::ldexp(1.0, int(w) - 1) - 1.0;
                const double lo = -std::ldexp(1.0, int(w) - 1);
                return static_cast<uint64_t>(
                    static_cast<int64_t>(d > hi ? hi : d < lo ? lo : d)) & mask_of(w);
            }
            if (d <= 0)
                return 0;
            if (w >= 64)
                return d >= 18446744073709551616.0 ? ~uint64_t{0} : static_cast<uint64_t>(d);
            const double hi = std::ldexp(1.0, int(w)) - 1.0;
            return static_cast<uint64_t>(d > hi ? hi : d) & mask_of(w);
        }
        throw std::runtime_error("unknown primitive: " + op);
    }
};

Module load(const std::string& source) {
    auto m = read(source);
    verify(m);
    if (!m.low)
        lower(m);
    verify(m);
    return m;
}
} // namespace

int main(int argc, char** argv) {
    if (argc >= 2 && (std::string_view(argv[1]) == "--version" || std::string_view(argv[1]) == "-V")) {
        std::cout << "aireval (Pridec) " << air4::pride_version << '\n'
                  << "  AIR 4 value interpreter (not a backend: sweeps one integer parameter,"
                     " or evaluates once with --at)" << '\n';
        return 0;
    }
    if (argc < 3) {
        std::cerr << "usage: aireval FILE FN [LO HI]      (FN takes one integer parameter)\n"
                     "       aireval FILE FN --at A,B,...  (one evaluation; `--at \"\"` for none)\n"
                     "  evaluates FN over the inclusive sweep LO..HI (default 0..8),\n"
                     "  or once with the arguments given to --at, whose count must equal FN's\n"
                     "  arity. Prints `FN(x) = value` per case, then `steps N checksum 0x...`\n";
        return 2;
    }
    const std::string path = argv[1];
    const std::string want = argv[2];
    long long lo = 0, hi = 8;
    /*
     Two shapes, because a value table needs both: a SWEEP of one parameter
     (what `pride-run` does, and what the eight match-dispatch tables pin) and a
     single call with the arguments written out (`--at`). Without the second,
     only programs that happen to expose a unary `i64 -> i64` function can have
     expected values at all -- 12 of the 64 in tests/exec.

     The sweep stays the default and keeps its exact output, including the
     checksum, which `make test-run` pins.
    */
    bool at_mode = false;
    std::vector<uint64_t> at_args;
    if (argc >= 4 && std::string_view(argv[3]) == "--at") {
        at_mode = true;
        std::string_view list = argc >= 5 ? std::string_view(argv[4]) : std::string_view{};
        while (!list.empty()) {
            const auto comma = list.find(','); 
            const std::string_view item = list.substr(0, comma);
            at_args.push_back(static_cast<uint64_t>(
                std::strtoll(std::string(item).c_str(), nullptr, 10)));
            if (comma == std::string_view::npos)
                break;
            list.remove_prefix(comma + 1);
        }
    } else if (argc >= 5) {
        lo = std::strtoll(argv[3], nullptr, 10);
        hi = std::strtoll(argv[4], nullptr, 10);
    }
    std::ifstream in(path);
    if (!in) {
        std::cerr << "aireval: cannot read " << path << "\n";
        return 2;
    }
    std::stringstream ss;
    ss << in.rdbuf();
    Module m;
    Prepared prepared;
    try {
        m = load(ss.str());
        prepared = prepare(m);
    } catch (const std::exception& e) {
        std::cerr << "aireval: " << path << ": " << e.what() << "\n";
        return 1;
    }
    size_t fn_index = m.functions.size();
    for (size_t i = 0; i < m.functions.size(); ++i)
        if (m.functions[i].name == want)
            fn_index = i;
    if (fn_index == m.functions.size()) {
        std::cerr << "aireval: no function " << want << " in " << path << " (have:";
        for (const auto& f : m.functions)
            std::cerr << ' ' << f.name;
        std::cerr << ")\n";
        return 1;
    }
    const Function& fn = m.functions[fn_index];
    if (at_mode) {
        if (at_args.size() != fn.params.size()) {
            std::cerr << "aireval: " << want << " takes " << fn.params.size()
                      << " parameters; --at was given " << at_args.size() << '\n';
            return 2;
        }
    } else if (fn.params.size() != 1) {
        std::cerr << "aireval: " << want << " takes " << fn.params.size()
                      << " parameters; the sweep form takes one integer parameter"
                     " (use --at A,B,... for the rest)\n";
        return 2;
    }
    Machine machine(prepared, m); // global initializers were verified literals
    uint64_t checksum = 1469598103934665603ull; // FNV-1a over every observation
    auto mix = [&](uint64_t v) {
        checksum = (checksum ^ v) * 1099511628211ull;
    };
    size_t trapped = 0;
    /*
     One code path for both shapes: a case is a label plus its arguments, so a
     sweep is a run of one-argument cases and `--at` is a run of one case. The
     checksum mixes the same fields in the same order either way.
    */
    std::vector<std::pair<std::string, std::vector<uint64_t>>> cases;
    if (at_mode) {
        std::string label;
        for (size_t i = 0; i < at_args.size(); ++i) {
            if (i != 0)
                label += ", ";
            label += std::to_string(static_cast<long long>(at_args[i]));
        }
        cases.emplace_back(label, at_args);
    } else {
        for (long long x = lo; x <= hi; ++x)
            cases.emplace_back(std::to_string(x),
                               std::vector<uint64_t>{static_cast<uint64_t>(x)});
    }
    for (const auto& [label, argv_case] : cases) {
        std::cout << want << '(' << label << ") = ";
        try {
            const uint64_t y = machine.run(fn_index, argv_case);
            std::cout << static_cast<long long>(y) << '\n';
            mix(1);
            mix(y);
        } catch (const std::out_of_range&) {
            std::cout << "trap\n";
            ++trapped;
            mix(2);
            mix(0);
        } catch (const std::exception& e) {
            std::cout << "error: " << e.what() << '\n';
            mix(3);
            mix(0);
            trapped++;
        }
        for (uint64_t a : argv_case)
            mix(a);
    }
    std::cout << "steps " << machine.steps << " checksum 0x" << std::hex << checksum << std::dec;
    if (trapped != 0)
        std::cout << " traps " << trapped;
    std::cout << '\n';
    return 0;
}
