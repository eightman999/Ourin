#pragma once

#include <filesystem>
#include <optional>

namespace ourin::pasta {

struct GhostScope {
    std::filesystem::path module;
    std::filesystem::path package;

    static std::optional<GhostScope> forModule(const std::filesystem::path& requested);
    bool enter() const;
};

bool closeInheritedDescriptors();

} // namespace ourin::pasta
