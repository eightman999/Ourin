// Ourin SHIOLINK process boundary for the original POSIX AYA5 ABI.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <iconv.h>
#include <iostream>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <unistd.h>

extern "C" int load(char*, long);
extern "C" char* request(char*, long*);
extern "C" int unload();

namespace {

constexpr size_t maximumBytes = 1'048'576;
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
    return std::cin.eof() ? ReadStatus::end : ReadStatus::invalid;
}

ReadStatus readRequest(std::string& wire) {
    std::string line;
    while (true) {
        const auto status = readLine(line);
        if (status != ReadStatus::complete) return status;
        if (wire.size() + line.size() + 2 > maximumBytes) return ReadStatus::invalid;
        wire.append(line).append("\r\n");
        if (line.empty()) return ReadStatus::complete;
    }
}

bool isResponse(std::string_view wire) {
    if (wire.size() > maximumBytes || wire.substr(0, 7) != "SHIORI/" || wire.find('\0') != wire.npos) return false;
    for (size_t begin = 0; begin < wire.size();) {
        const size_t end = wire.find('\n', begin);
        if (end == wire.npos) return false;
        if (end == begin || (end == begin + 1 && wire[begin] == '\r')) return end + 1 == wire.size();
        begin = end + 1;
    }
    return false;
}

// The author runtime may write diagnostics with std::cout. Keep that separate
// from the bytes written to the baseware over the original stdout.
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

bool writeWire(FILE* pipe, std::string_view wire) {
    return std::fwrite(wire.data(), 1, wire.size(), pipe) == wire.size() && std::fflush(pipe) == 0;
}

std::optional<std::string> loadPath(std::string directory, bool cp932) {
    if (directory.empty() || directory.front() != '/' || directory.find('\r') != directory.npos) return std::nullopt;
    if (cp932) {
        const auto converter = iconv_open("UTF-8", "CP932");
        if (converter == reinterpret_cast<iconv_t>(-1)) return std::nullopt;
        std::string converted(directory.size() * 3, '\0');
        char* input = directory.data();
        char* output = converted.data();
        size_t unread = directory.size();
        size_t space = converted.size();
        const auto status = iconv(converter, &input, &unread, &output, &space);
        iconv_close(converter);
        if (status == static_cast<size_t>(-1) || unread != 0) return std::nullopt;
        converted.resize(converted.size() - space);
        directory = std::move(converted);
    }
    return directory;
}

char* copyOwned(std::string_view wire) {
    auto* owned = static_cast<char*>(std::malloc(wire.size() + 1));
    if (owned) {
        std::memcpy(owned, wire.data(), wire.size());
        owned[wire.size()] = 0;
    }
    return owned;
}

class Session {
public:
    ~Session() { finish(); }

    bool start(std::string_view directory) {
        auto* data = copyOwned(directory);
        return data && (active_ = load(data, static_cast<long>(directory.size())) == 1);
    }

    bool finish() noexcept {
        if (!active_) return true;
        active_ = false;
        try {
            return unload() == 1;
        } catch (...) {
            return false;
        }
    }

    bool reply(FILE* pipe, std::string_view wire) const {
        auto* data = copyOwned(wire);
        if (!data) return writeWire(pipe, requestError);
        auto size = static_cast<long>(wire.size());
        std::unique_ptr<char, decltype(&std::free)> output(request(data, &size), std::free);
        if (!output || size == 0) return writeWire(pipe, noContent);
        if (size < 0 || size > static_cast<long>(maximumBytes)) return writeWire(pipe, requestError);
        const std::string_view response(output.get(), static_cast<size_t>(size));
        return writeWire(pipe, isResponse(response) ? response : requestError);
    }

private:
    bool active_ = false;
};

int run(FILE* output, bool cp932) {
    Session session;
    std::string control;
    if (readLine(control) != ReadStatus::complete || control.compare(0, 3, "*L:") != 0) return 4;
    const auto directory = loadPath(control.substr(3), cp932);
    if (!directory || !session.start(*directory)) return 5;

    while (true) {
        const auto status = readLine(control);
        if (status == ReadStatus::end || (status == ReadStatus::complete && control == "*U:")) {
            return session.finish() ? 0 : 6;
        }
        if (status != ReadStatus::complete || control.compare(0, 3, "*S:") != 0 || control.size() == 3) return 7;
        if (!writeWire(output, control + "\r\n")) return 8;
        std::string wire;
        const auto read = readRequest(wire);
        if (read == ReadStatus::end) return session.finish() ? 0 : 6;
        if (read != ReadStatus::complete) return 7;
        if (!session.reply(output, wire)) return 8;
    }
}

} // namespace

int main(int argc, char** argv) {
    const bool cp932 = argc == 3 && std::string_view(argv[1]) == "--load-path-charset"
                  && std::string_view(argv[2]) == "CP932";
    if (argc != 1 && !cp932) {
        std::cerr << "usage: aya5-original-shiolink [--load-path-charset CP932]\n";
        return 2;
    }
    auto output = openProtocolPipe();
    if (!output) return 3;
    try {
        return run(output.get(), cp932);
    } catch (const std::exception& error) {
        std::cerr << "[AYA 5.8] " << error.what() << '\n';
        return 9;
    } catch (...) {
        std::cerr << "[AYA 5.8] original interpreter failed\n";
        return 9;
    }
}
