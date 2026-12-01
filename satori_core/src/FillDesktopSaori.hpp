#pragma once

#include <algorithm>
#include <array>
#include <cstdlib>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "SaoriClient.h"

namespace fill_desktop {

struct Effect {
    std::optional<std::array<int, 3>> color;
};

// The helper runs SATORI synchronously, one request at a time. Only the last
// color/reset in that request needs to be presented by the host.
inline bool allowed = false;
inline std::optional<Effect> pending;

inline bool matches(std::string name) {
    for (char& ch : name) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
    }
    return name == "fill_desktop.dll";
}

inline int component(const std::string& value) {
    // The DLL reads decimal components and clamps each one before drawing.
    return static_cast<int>(std::clamp(std::strtol(value.c_str(), nullptr, 10), 0L, 255L));
}

class Client final : public SaoriClient {
public:
    void unload() override {}

    int request(const std::vector<std::string>& arguments, bool isSecure, std::string& result,
                std::vector<std::string>& values) override {
        result.clear();
        values.clear();
        if (!allowed || !isSecure) return 311;
        if (arguments.size() == 3) {
            pending = Effect{std::array<int, 3>{
                component(arguments[0]), component(arguments[1]), component(arguments[2]),
            }};
        } else {
            pending = Effect{};
        }
        return 200;
    }
};

} // namespace fill_desktop
