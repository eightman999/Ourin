#include "sandbox.hpp"

#include <cerrno>
#include <climits>
#include <cstdlib>
#include <dirent.h>
#include <iostream>
#include <sandbox.h>
#include <string>
#include <string_view>
#include <unistd.h>

namespace ourin::pasta {
namespace {

namespace fs = std::filesystem;

bool matchesASCII(std::string_view name, std::string_view lowercase) {
    if (name.size() != lowercase.size()) return false;
    for (std::size_t i = 0; i < name.size(); ++i) {
        const char c = name[i];
        if ((c >= 'A' && c <= 'Z' ? c - 'A' + 'a' : c) != lowercase[i]) return false;
    }
    return true;
}

std::optional<std::string> quotedPath(const fs::path& path) {
    std::string quoted = "\"";
    for (unsigned char byte : path.native()) {
        if (byte < 0x20 || byte == 0x7f) return std::nullopt;
        if (byte == '\\' || byte == '"') quoted += '\\';
        quoted += static_cast<char>(byte);
    }
    return quoted + '"';
}

} // namespace

std::optional<GhostScope> GhostScope::forModule(const fs::path& requested) {
    if (!requested.is_absolute()) return std::nullopt;
    std::error_code error;
    const auto module = fs::canonical(requested, error);
    if (error || !fs::is_directory(module, error) || error) return std::nullopt;
    for (auto path = module; path.has_relative_path(); path = path.parent_path()) {
        const auto ghost = path.parent_path();
        if (matchesASCII(path.filename().native(), "master") && matchesASCII(ghost.filename().native(), "ghost")) {
            const auto package = ghost.parent_path();
            if (package.has_relative_path()) return GhostScope{module, package};
        }
    }
    return std::nullopt;
}

bool GhostScope::enter() const {
    const auto read = quotedPath(package);
    const auto write = quotedPath(module);
    if (!read || !write || chdir(module.c_str()) != 0) return false;
    std::string policy =
        "(version 1) (deny default) (allow sysctl-read)"
        "(allow file-read* file-map-executable (subpath \"/usr/lib\") (subpath \"/System/Library\"))"
        "(allow file-read* (literal \"/private/etc/localtime\") (subpath \"/usr/share/zoneinfo\")"
        " (subpath \"/private/var/db/timezone/zoneinfo\") (subpath \"/usr/share/i18n\"))"
        "(allow file-read* (subpath " + *read + "))"
        "(allow file-write* (subpath " + *write + "))"
        "(deny file-map-executable (subpath " + *read + "))"
        "(deny network*) (deny process-fork) (deny process-exec) (deny mach-lookup)";
    // Canonical paths in Pasta may stat these ancestors. Their data is still denied.
    for (auto path = package.parent_path(); !path.empty(); path = path.parent_path()) {
        const auto quoted = quotedPath(path);
        if (!quoted) return false;
        policy += "(allow file-read-metadata (literal " + *quoted + "))";
        if (path == path.root_path()) break;
    }
    char* error = nullptr;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const auto status = sandbox_init(policy.c_str(), 0, &error);
    if (status != 0 && error) std::cerr << "[Pasta] Seatbelt: " << error << '\n';
    if (error) sandbox_free_error(error);
#pragma clang diagnostic pop
    return status == 0;
}

bool closeInheritedDescriptors() {
    auto* directory = opendir("/dev/fd");
    if (!directory) return false;
    const auto directoryFD = dirfd(directory);
    bool complete = false;
    bool closed = true;
    for (;;) {
        errno = 0;
        const auto* entry = readdir(directory);
        if (!entry) {
            complete = errno == 0;
            break;
        }
        char* end = nullptr;
        const auto descriptor = std::strtol(entry->d_name, &end, 10);
        if (end != entry->d_name && *end == '\0' && descriptor > STDERR_FILENO &&
            descriptor <= INT_MAX && descriptor != directoryFD) {
            if (close(static_cast<int>(descriptor)) != 0 && errno != EBADF) closed = false;
        }
    }
    return closedir(directory) == 0 && complete && closed;
}

} // namespace ourin::pasta
