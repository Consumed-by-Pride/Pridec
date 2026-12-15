#pragma once
#include "../ir.hpp"

namespace air4::syntax {
enum class View { Tokens, Tree, Diagnostics, Recover };
string inspect_fragment(std::string_view production, std::string_view input);
string inspect(std::string_view input, View view);
} // namespace air4::syntax
