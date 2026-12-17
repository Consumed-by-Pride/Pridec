#include "ir.hpp"
#include "result.hpp"
#include "syntax/read.hpp"

extern "C" int air4_process(int action, const char* source, size_t len, char** out) {
    using air4::abi::copy_result;
    return air4::abi::respond(out, [&]() -> int {
        if (!source || action < AIR4_CHECK || action > AIR4_RECOVER)
            return copy_result(out, "invalid AIR4 request", AIR4_INVALID);
        if (action >= AIR4_TOKENS) {
            using air4::syntax::View;
            auto view = action == AIR4_TOKENS    ? View::Tokens
                        : action == AIR4_TREE    ? View::Tree
                        : action == AIR4_RECOVER ? View::Recover
                                                 : View::Diagnostics;
            return copy_result(out, air4::syntax::inspect({source, len}, view), AIR4_OK);
        }
        auto m = air4::read({source, len});
        air4::verify(m);
        if (action == AIR4_CHECK)
            return AIR4_OK;
        if (action == AIR4_LOWER)
            air4::lower(m);
        return copy_result(out, air4::write(m), AIR4_OK);
    });
}
extern "C" void air4_free(char* text) { std::free(text); }
