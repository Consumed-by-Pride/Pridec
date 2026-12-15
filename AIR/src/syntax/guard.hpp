#pragma once
#include "air4.h"
#include <stdexcept>
namespace air4::abi {
template <class F> int protect(F operation) noexcept {
    try {
        operation();
        return AIR4_OK;
    } catch (const std::invalid_argument&) {
        return AIR4_INVALID;
    } catch (...) {
        return AIR4_INTERNAL;
    }
}

} // namespace air4::abi
