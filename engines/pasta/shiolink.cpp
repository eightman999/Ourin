// SHIOLINK v3 process boundary for the official Pasta SHIORI.
#include "sandbox.hpp"
#include "shiori4_abi.h"

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <fcntl.h>
#include <iostream>
#include <memory>
#include <mach-o/dyld.h>
#include <string>
#include <string_view>
#include <unistd.h>

namespace {

namespace fs = std::filesystem;

constexpr std::size_t maximumBytes = 1'048'576;
constexpr std::string_view noContent = "SHIORI/3.0 204 No Content\r\n\r\n";
constexpr std::string_view requestError = "SHIORI/3.0 500 Internal Server Error\r\n\r\n";
enum class ReadStatus { complete, end, invalid };

ReadStatus readLine(std::string& line) {
    line.clear();
    for (int byte; (byte = std::cin.get()) != EOF;) {
        if (byte == '\n') {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            return ReadStatus::complete;
        }
        if (byte == 0 || line.size() == maximumBytes) return ReadStatus::invalid;
        line.push_back(static_cast<char>(byte));
    }
    return std::cin.eof() && line.empty() ? ReadStatus::end : ReadStatus::invalid;
}

ReadStatus readRequest(std::string& wire) {
    std::string line;
    for (;;) {
        const auto status = readLine(line);
        if (status == ReadStatus::end && !wire.empty()) return ReadStatus::invalid;
        if (status != ReadStatus::complete) return status;
        if (wire.size() + line.size() + 2 > maximumBytes) return ReadStatus::invalid;
        wire.append(line).append("\r\n");
        if (line.empty()) return ReadStatus::complete;
    }
}

bool isResponse(std::string_view wire) {
    if (wire.size() > maximumBytes || wire.rfind("SHIORI/3.0 ", 0) != 0 || wire.find('\0') != wire.npos) return false;
    for (std::size_t begin = 0; begin < wire.size();) {
        const auto end = wire.find('\n', begin);
        if (end == wire.npos) return false;
        if (end == begin || (end == begin + 1 && wire[begin] == '\r')) return end + 1 == wire.size();
        begin = end + 1;
    }
    return false;
}

// Upstream diagnostics can use stdout. Duplicate the protocol stream before dlopen.
using ProtocolPipe = std::unique_ptr<FILE, decltype(&std::fclose)>;

ProtocolPipe openProtocolPipe() {
    const int fd = dup(STDOUT_FILENO);
    if (fd < 0) return {nullptr, std::fclose};
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) >= 0 && dup2(STDERR_FILENO, STDOUT_FILENO) >= 0) {
        if (FILE* stream = fdopen(fd, "wb")) return {stream, std::fclose};
    }
    close(fd);
    return {nullptr, std::fclose};
}

bool writeWire(FILE* output, std::string_view wire) {
    return std::fwrite(wire.data(), 1, wire.size(), output) == wire.size() && std::fflush(output) == 0;
}

void releaseBytes(ShioriBytes* bytes) noexcept {
    std::free(bytes->owner);
    *bytes = SHIORI_BYTES_EMPTY;
}

void copyFromSlice(void*, const uint8_t* source, std::size_t size, ShioriBytes* out) noexcept {
    if (!out) return;
    *out = SHIORI_BYTES_EMPTY;
    if (size == 0) return;
    // Keep a failure sentinel distinct from a valid zero-length response.
    out->len = maximumBytes + 1;
    if (!source || size > maximumBytes) return;
    auto* copy = static_cast<uint8_t*>(std::malloc(size));
    if (!copy) return;
    std::memcpy(copy, source, size);
    *out = {copy, size, copy, releaseBytes};
}

struct Response {
    ShioriBytes bytes = SHIORI_BYTES_EMPTY;
    ~Response() { shiori_bytes_release(&bytes); }
};

constexpr ShioriHostApi host {
    sizeof(ShioriHostApi), SHIORI_ABI_VERSION_3, nullptr, nullptr, nullptr, nullptr, copyFromSlice
};

class Session {
public:
    explicit Session(const ShioriApi& api) : api_(api) {}
    ~Session() { if (instance_) api_.unload(instance_); }

    bool load(std::string_view directory) {
        instance_ = api_.load(&host, reinterpret_cast<const uint8_t*>(directory.data()), directory.size());
        return instance_ != nullptr;
    }

    int reply(FILE* output, std::string_view request) const {
        Response response;
        // The v3 request function accepts both GET and NOTIFY and preserves the complete response.
        const auto status = api_.request(instance_, reinterpret_cast<const uint8_t*>(request.data()), request.size(),
                                         &response.bytes);
        auto wire = requestError;
        const auto& bytes = response.bytes;
        if (status == SHIORI_204_NO_CONTENT && bytes.len == 0) {
            wire = noContent;
        } else if (!SHIORI_IS_ABI_ERROR(status) && bytes.ptr && bytes.len <= maximumBytes) {
            const std::string_view raw(reinterpret_cast<const char*>(bytes.ptr), bytes.len);
            if (isResponse(raw)) wire = raw;
        }
        if (!writeWire(output, wire)) return 8;
        // The ABI requires retiring an instance that reported a panic.
        return status == SHIORI_E_PANIC ? 9 : 0;
    }

private:
    const ShioriApi& api_;
    void* instance_ = nullptr;
};

int run(FILE* output, const ShioriApi& api) {
    Session session(api);
    std::string control;
    if (readLine(control) != ReadStatus::complete || control.compare(0, 4, "*L:/") != 0 ||
        control.find('\r') != control.npos) return 4;
    const auto scope = ourin::pasta::GhostScope::forModule(fs::path(control.substr(3)));
    if (!scope) return 4;
    if (!scope->enter()) return 77;
    if (!session.load(scope->module.native() + '/')) return 5;

    for (;;) {
        const auto status = readLine(control);
        if (status == ReadStatus::end || (status == ReadStatus::complete && control == "*U:")) return 0;
        if (status != ReadStatus::complete || control.compare(0, 3, "*S:") != 0 ||
            control.size() == 3 || control.find('\r') != control.npos) return 7;
        if (!writeWire(output, control + "\r\n")) return 8;

        std::string request;
        const auto read = readRequest(request);
        if (read == ReadStatus::end) return 0;
        if (read != ReadStatus::complete) return 7;
        if (const int result = session.reply(output, request)) return result;
    }
}

std::optional<fs::path> bundledLibrary(const fs::path& requested) {
    uint32_t size = 0;
    if (_NSGetExecutablePath(nullptr, &size) != -1 || size == 0) return std::nullopt;
    std::string executable(size, '\0');
    if (_NSGetExecutablePath(executable.data(), &size) != 0) return std::nullopt;
    std::error_code error;
    const auto binary = fs::canonical(executable.c_str(), error);
    if (error) return std::nullopt;
    const auto library = fs::canonical(requested, error);
    if (error || library != binary.parent_path() / "libpasta.dylib" ||
        !fs::is_regular_file(library, error) || error) return std::nullopt;
    return library;
}

} // namespace

int main(int argc, char** argv) {
    if (argc != 3 || std::string_view(argv[1]) != "--library" || argv[2][0] != '/') {
        std::cerr << "usage: pasta-shiolink --library /absolute/path/to/bundled/libpasta.dylib\n";
        return 2;
    }
    std::signal(SIGPIPE, SIG_IGN);
    if (!ourin::pasta::closeInheritedDescriptors()) return 77;
    auto output = openProtocolPipe();
    if (!output) return 3;
    const auto library = bundledLibrary(argv[2]);
    if (!library) {
        std::cerr << "[Pasta] Expected the physical sibling libpasta.dylib\n";
        return 3;
    }
    // The process keeps the image loaded because upstream can detach a timed-out
    // actor. Session teardown still calls unload on the ABI instance.
    void* module = dlopen(library->c_str(), RTLD_NOW | RTLD_LOCAL);
    if (!module) {
        std::cerr << "[Pasta] " << dlerror() << '\n';
        return 3;
    }
    const auto getAPI = reinterpret_cast<ShioriGetApiFn>(dlsym(module, SHIORI_GET_API_SYMBOL));
    const auto* api = getAPI ? getAPI(SHIORI_ABI_VERSION_3) : nullptr;
    if (!api || !SHIORI_HAS_FIELD(api, ShioriApi, notify) || api->abi_version != SHIORI_ABI_VERSION_3 ||
        !api->load || !api->unload || !api->request || !api->notify) {
        std::cerr << "[Pasta] Missing SHIORI v3 API\n";
        return 3;
    }
    try {
        return run(output.get(), *api);
    } catch (const std::exception& error) {
        std::cerr << "[Pasta] " << error.what() << '\n';
        return 9;
    }
}
