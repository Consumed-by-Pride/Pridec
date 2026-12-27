// air4c — AIR 4 to C. Reads a module, lowers it, and writes one C translation
// unit whose `main` runs a named AIR function with the arguments written on the
// command line, so a shell gate can compare it with build/aireval case by case.
#include "cbackend.hpp"
#include "ir.hpp"
#include "version.hpp"
#include <cstring>
#include <fstream>
#include <iostream>
#include <sstream>

namespace {
int usage() {
    std::cerr << "usage: air4c FILE [-o OUT.c] [--fn]\n"
                 "  writes C for the module in FILE (AIR 4 or LAIR); the program it\n"
                 "  produces takes FUNCTION ARG... and prints `FUNCTION(ARG...) = value`\n"
                 "  or `= trap`, the same text build/aireval prints for one case.\n"
                 "  --fn lists the functions the module defines and exits.\n";
    return 2;
}
} // namespace

int main(int argc, char** argv) {
    std::string path, output;
    bool list = false;
    for (int i = 1; i < argc; ++i) {
        const std::string_view arg = argv[i];
        if (arg == "--version" || arg == "-V") {
            std::cout << "air4c (Pridec) " << air4::pride_version << '\n'
                      << "  AIR 4 to C: the scalar integer subset, checked against build/aireval\n";
            return 0;
        }
        if (arg == "-o") {
            if (++i >= argc) return usage();
            output = argv[i];
        } else if (arg == "--fn") {
            list = true;
        } else if (arg == "-h" || arg == "--help") {
            return usage();
        } else if (path.empty()) {
            path = arg;
        } else {
            return usage();
        }
    }
    if (path.empty()) return usage();
    std::ifstream in(path);
    if (!in) {
        std::cerr << "air4c: cannot read " << path << '\n';
        return 2;
    }
    std::stringstream buffer;
    buffer << in.rdbuf();

    air4::Module module;
    try {
        module = air4::read(buffer.str());
        air4::verify(module);
    } catch (const std::exception& e) {
        std::cerr << "air4c: " << path << ": " << e.what() << '\n';
        return 1;
    }
    if (list) {
        for (const auto& f : module.functions) {
            if (f.is_extern) continue;
            std::cout << f.name << ' ' << f.params.size() << '\n';
        }
        return 0;
    }

    // Refusals are a normal answer, not an error: the gate counts what the
    // subset covered and prints the reason for the rest.
    std::string refusal = module.low ? air4::cbackend_refusal(module) : std::string{};
    if (!module.low) {
        try {
            air4::lower(module);
        } catch (const std::exception& e) {
            refusal = std::string("lowering failed: ") + e.what();
        }
        if (refusal.empty()) refusal = air4::cbackend_refusal(module);
    }
    if (!refusal.empty()) {
        std::cerr << "air4c: " << path << ": outside the scalar subset: " << refusal << '\n';
        return 3;
    }
    std::string text;
    try {
        text = air4::cbackend(module);
    } catch (const std::exception& e) {
        std::cerr << "air4c: " << path << ": " << e.what() << '\n';
        return 1;
    }
    if (output.empty()) {
        std::cout << text;
        return 0;
    }
    std::ofstream out(output);
    if (!out) {
        std::cerr << "air4c: cannot write " << output << '\n';
        return 2;
    }
    out << text;
    return 0;
}
