// The C backend refuses every construct it cannot carry, and says which one.
//
// tests/cbackend.sh proves that for modules read from text: a memory module, a
// float module, a pointer module and an extern call are each refused with a
// reason. This test pins the rest of the classification — the constructs a
// hand-written .air file makes awkward to spell, like inline assembly, an
// indirect call, a multi-result binding, a variadic signature or an unlowered
// transfer — and it checks the wording the table in IMPLEMENTATION.md promises.
//
// A refusal that names the construct is the contract: a caller can act on it.
// `cbackend` throwing for an accepted module would mean this table had a gap,
// so the accepted cases go through the emitter too.
#include "cbackend.hpp"
#include "ir.hpp"
#include <iostream>

using namespace air4;

namespace {

int failures = 0;

void fail(const std::string& what, const std::string& why) {
    std::cerr << "  FAIL " << what << ": " << why << '\n';
    ++failures;
}

// A one-block module whose single block returns its only binding. `result` is the
// function's result width; 0 means "the same as the binding", which is the shape
// a well-typed module has. The negative controls that are about a *binding* pass
// an integer result, so the signature is not what gets refused first.
Module binding_module(const std::string& op, unsigned width, unsigned arg_width = 64,
                      size_t nargs = 2, unsigned result = 0) {
    Binding b;
    b.name = "%r";
    b.op = op;
    b.width = width;
    Params params;
    for (size_t i = 0; i < nargs; ++i) {
        params.push_back(Param{"%a" + std::to_string(i), arg_width});
        Value v;
        v.text = "%a" + std::to_string(i);
        v.width = arg_width;
        b.args.push_back(v);
    }
    Block blk;
    blk.label = "^done";
    blk.bindings.push_back(b);
    blk.end.kind = Kind::Return;
    blk.end.value.text = "%r";
    blk.end.value.width = result == 0 ? width : result;
    Function f;
    f.name = "@f";
    f.params = params;
    f.result = result == 0 ? width : result;
    f.blocks.push_back(blk);
    Module m;
    m.name = "@Test";
    // Already lowered: the module is built in the shape the emitter takes, so
    // nothing here goes through `lower`.
    m.low = true;
    m.functions.push_back(f);
    return m;
}

// The same shape with literal operands and no parameters: for the cases where
// the *operation* is the thing being refused and a parameter list would be a
// different, earlier reason. A pointer-width literal is a null pointer; a
// float-width literal is a float the caller wrote down.
Module literal_module(const std::string& op, unsigned width, unsigned arg_width, size_t nargs,
                      unsigned result) {
    Module m = binding_module(op, width, arg_width, 0, result);
    Binding& b = m.functions[0].blocks[0].bindings[0];
    for (size_t i = 0; i < nargs; ++i) {
        Value v;
        v.text = "0";
        v.width = arg_width;
        b.args.push_back(v);
    }
    return m;
}

void refused(const char* what, const Module& m, const char* needle) {
    const std::string why = cbackend_refusal(m);
    if (why.empty()) {
        fail(what, "not refused");
        return;
    }
    if (why.find(needle) == std::string::npos) {
        fail(what, "refused without saying [" + std::string(needle) + "]: " + why);
        return;
    }
    std::cout << "  ok   " << what << ": " << why << '\n';
}

void accepted(const char* what, Module m) {
    const std::string why = cbackend_refusal(m);
    if (!why.empty()) {
        fail(what, "refused: " + why);
        return;
    }
    try {
        const std::string c = cbackend(m);
        if (c.find("air_f0") == std::string::npos) fail(what, "emitted C names no function");
    } catch (const std::exception& e) {
        fail(what, std::string("emitting threw: ") + e.what());
    }
}

} // namespace

int main() {
    // Inside the subset.
    accepted("add", binding_module("add", 64));
    accepted("and at i8", binding_module("and", 8, 8));
    {
        Module m = binding_module("select", 64, 64, 2);
        Value cond;
        cond.text = "%c";
        cond.width = 1;
        auto& b = m.functions[0].blocks[0].bindings[0];
        b.args.insert(b.args.begin(), cond);
        m.functions[0].params.push_back(Param{"%c", 1});
        accepted("select", m);
    }
    accepted("shift", binding_module("shl", 32, 32));
    accepted("trunc", binding_module("trunc", 8, 64, 1));

    // Memory: the interpreter's cell map is not a target memory model.
    refused("stack", binding_module("stack", kPtrWidth, 64, 1, 64), "memory operation `stack`");
    refused("load", literal_module("load", 64, kPtrWidth, 1, 64), "memory operation `load`");
    refused("store", binding_module("store", 64, 64), "memory operation `store`");
    refused("addr", literal_module("addr", kPtrWidth, kPtrWidth, 2, 64), "memory operation `addr`");
    refused("gptr", binding_module("gptr", kPtrWidth, 64, 0, 64), "memory operation `gptr`");

    // The target's language, and calls whose callee is a value.
    refused("asm", binding_module("asm", 64), "inline asm");
    refused("calli", binding_module("calli", 64), "indirect call");
    refused("unknown primitive", binding_module("rotl", 64), "primitive `rotl`");
    refused("unknown callee", binding_module("@nowhere", 64), "unknown function @nowhere");

    // Widths C cannot carry as bits.
    refused("float result", binding_module("fadd", kF32Width, kF32Width), "float result");
    refused("float operand", literal_module("add", 64, kF32Width, 2, 64), "float operand");
    refused("pointer result", binding_module("add", kPtrWidth, 64), "pointer result");

    // A binding with extra results is an asm output list; nothing else makes one,
    // and zeroing them would be a silent wrong answer.
    {
        Module m = binding_module("add", 64);
        m.functions[0].blocks[0].bindings[0].extras.push_back("%q");
        refused("multi-result binding", m, "multi-result binding");
    }

    // A pointer block parameter, which a lowered join can carry.
    {
        Module m = binding_module("add", 64);
        m.functions[0].blocks[0].params.push_back(Param{"%p", kPtrWidth});
        refused("pointer block parameter", m, "pointer block parameter");
    }

    // An unlowered transfer: the backend takes LAIR, and says so if it is handed
    // AIR bodies instead of quietly ignoring the structure.
    {
        Module m = binding_module("add", 64);
        m.functions[0].blocks[0].end = End{};
        m.functions[0].blocks[0].end.kind = Kind::If;
        refused("unlowered transfer", m, "unlowered transfer");
    }

    // Signatures the subset has no answer for.
    {
        Module m = binding_module("add", 64);
        m.functions[0].variadic = true;
        refused("variadic", m, "variadic function @f");
    }
    {
        Module m = binding_module("add", 64);
        m.functions[0].params.push_back(Param{"%p", kPtrWidth});
        refused("pointer parameter", m, "pointer parameter");
    }
    {
        Module m = binding_module("add", 64);
        m.functions[0].result = kF64Width;
        refused("float function result", m, "float result");
    }
    {
        Module m = binding_module("add", 64);
        m.globals.push_back(Global{});
        refused("global", m, "globals");
    }

    // An extern callee has no body to link against.
    {
        Module m = binding_module("@abs", 64);
        Function ext;
        ext.name = "@abs";
        ext.is_extern = true;
        ext.result = 64;
        ext.params.push_back(Param{"%x", 64});
        m.functions.insert(m.functions.begin(), ext);
        refused("extern callee", m, "call to extern function @abs");
    }

    if (failures != 0) {
        std::cerr << "cbackend refusal: FAILED (" << failures << " problem(s))\n";
        return 1;
    }
    std::cout << "C backend refusal classification: PASS\n";
    return 0;
}
