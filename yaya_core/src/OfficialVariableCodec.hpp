#pragma once

#include "Value.hpp"

#include <map>
#include <optional>
#include <string>
#include <string_view>

namespace yaya {

struct OfficialSavedVariable {
    Value value;
    std::string delimiter;
    // Empty or the original watcher|setter|destroyer metadata.
    std::string callbacks;
};

using OfficialSavedVariables = std::map<std::string, OfficialSavedVariable>;

// Text and .ays share a wire format. The input/output strings contain raw file bytes.
// Unrepresentable or malformed data fails atomically, without applying any variables.
std::optional<OfficialSavedVariables> decodeOfficialVariables(
    std::string_view bytes, bool encoded, std::string_view fallbackCharset);
std::optional<std::string> encodeOfficialVariables(
    const OfficialSavedVariables& values, bool encoded, std::string_view charset);

// SERIALIZEVAR / DESERIALIZEVAR: 変数 1 個ぶんの値を、変数ファイルと同じ書式の
// 文字列へ直す・戻す。表現できない値や壊れた文字列は nullopt。
std::optional<std::string> encodeOfficialValue(const Value& value);
std::optional<Value> decodeOfficialValue(std::string_view text);

} // namespace yaya
