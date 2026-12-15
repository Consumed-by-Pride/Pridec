#pragma once
#include "air4.h"
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string_view>

namespace air4::abi {
inline int copy_result(char** out, std::string_view text, int code) {
    *out = static_cast<char*>(std::malloc(text.size() + 1));
    if (!*out)
        return AIR4_INTERNAL;
    std::memcpy(*out, text.data(), text.size());
    (*out)[text.size()] = 0;
    return code;
}

template <class F> int respond(char** out, F action) noexcept {
    if (!out)
        return AIR4_INVALID;
    *out = nullptr;
    try {
        return action();
    } catch (const std::invalid_argument& e) {
        return copy_result(out, e.what(), AIR4_INVALID);
    } catch (...) {
        return copy_result(out, "AIR4 internal failure", AIR4_INTERNAL);
    }
}
} // namespace air4::abi
