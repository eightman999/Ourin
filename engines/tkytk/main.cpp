#include <lua.hpp>

#include <cerrno>
#include <cstdio>
#include <fcntl.h>
#include <iconv.h>
#include <iostream>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <unistd.h>
#include <utility>

namespace {
constexpr size_t maxMessageBytes = 1'048'576;
constexpr std::string_view requestError = "SHIORI/3.0 500 Internal Server Error\r\n\r\n";

enum class LineStatus { complete, eof, invalid };

LineStatus readLine(std::string& line) {
    line.clear();
    for (int byte; (byte = std::cin.get()) != EOF;) {
        if (byte == '\n') {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            return LineStatus::complete;
        }
        if (line.size() == maxMessageBytes) return LineStatus::invalid;
        line.push_back(static_cast<char>(byte));
    }
    return std::cin.eof() && line.empty() ? LineStatus::eof : LineStatus::invalid;
}

bool readRequest(std::string& wire) {
    std::string line;
    while (readLine(line) == LineStatus::complete) {
        if (wire.size() + line.size() + 2 > maxMessageBytes) return false;
        wire.append(line).append("\r\n");
        if (line.empty()) return true;
    }
    return false;
}

bool isResponse(std::string_view wire) {
    if (wire.size() > maxMessageBytes || wire.substr(0, 7) != "SHIORI/" || wire.find('\0') != wire.npos) {
        return false;
    }
    for (size_t begin = 0; begin < wire.size();) {
        const size_t end = wire.find('\n', begin);
        if (end == wire.npos) return false;
        if (end == begin || (end == begin + 1 && wire[begin] == '\r')) return end + 1 == wire.size();
        begin = end + 1;
    }
    return false;
}

bool writeWire(FILE* pipe, std::string_view wire) {
    return std::fwrite(wire.data(), 1, wire.size(), pipe) == wire.size() && std::fflush(pipe) == 0;
}

// Lua's print and io.stdout must not become SHIOLINK reply bytes.
using ProtocolPipe = std::unique_ptr<FILE, decltype(&std::fclose)>;

ProtocolPipe openProtocolPipe() {
    const int saved = dup(STDOUT_FILENO);
    if (saved < 0) return {nullptr, std::fclose};
    if (fcntl(saved, F_SETFD, FD_CLOEXEC) >= 0 && dup2(STDERR_FILENO, STDOUT_FILENO) >= 0) {
        if (FILE* pipe = fdopen(saved, "wb")) return {pipe, std::fclose};
    }
    close(saved);
    return {nullptr, std::fclose};
}

std::optional<std::string> transcode(std::string_view text, const char* from, const char* to) {
    if (!from || !to || text.size() > maxMessageBytes) return std::nullopt;
    const iconv_t converter = iconv_open(to, from);
    if (converter == reinterpret_cast<iconv_t>(-1)) return std::nullopt;

    std::string result;
    char* input = const_cast<char*>(text.data());
    size_t unread = text.size();
    while (true) {
        char buffer[4096];
        char* output = buffer;
        size_t space = sizeof(buffer);
        const bool flushing = unread == 0;
        const size_t status = flushing ? iconv(converter, nullptr, nullptr, &output, &space)
                                       : iconv(converter, &input, &unread, &output, &space);
        const size_t produced = sizeof(buffer) - space;
        if (produced > maxMessageBytes - result.size() || (status == size_t(-1) && errno != E2BIG)) break;
        result.append(buffer, produced);
        if (flushing && status != size_t(-1)) {
            iconv_close(converter);
            return result;
        }
    }
    iconv_close(converter);
    return std::nullopt;
}

const char* legacyEncodingName(std::string_view name) {
    if (name.size() > 16) return nullptr;
    std::string normalized(name);
    for (char& byte : normalized) {
        if (byte >= 'a' && byte <= 'z') byte = byte - 'a' + 'A';
    }
    if (normalized == "UTF-8" || normalized == "UTF8") return "UTF-8";
    if (normalized == "SHIFT_JIS" || normalized == "CP932" || normalized == "WINDOWS-31J") return "CP932";
    if (normalized == "EUC-JP") return "EUC-JP";
    if (normalized == "ISO-2022-JP") return "ISO-2022-JP";
    return nullptr;
}

std::string_view luaString(lua_State* state, int index) {
    size_t size = 0;
    const char* bytes = luaL_checklstring(state, index, &size);
    return {bytes, size};
}

int legacyEncoding(lua_State* state) {
    const auto text = luaString(state, 1);
    const auto from = luaString(state, 2);
    const auto to = luaString(state, 3);
    const auto result = transcode(text, legacyEncodingName(from), legacyEncodingName(to));
    if (result) lua_pushlstring(state, result->data(), result->size());
    else lua_pushnil(state);
    return 1;
}

std::string_view nextLegacyLine(std::string_view& text) {
    const size_t newline = text.find('\n');
    if (newline == text.npos) {
        return std::exchange(text, {});
    }
    std::string_view line = text.substr(0, newline);
    text.remove_prefix(newline + 1);
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    return line;
}

void setLegacyField(lua_State* state, std::string_view key, std::string_view value) {
    lua_pushlstring(state, key.data(), key.size());
    lua_pushlstring(state, value.data(), value.size());
    lua_rawset(state, -3);
}

int legacyRequestTable(lua_State* state) {
    auto wire = luaString(state, 1);
    if (wire.size() > maxMessageBytes || wire.find('\0') != wire.npos) {
        return luaL_error(state, "invalid SHIORI request");
    }
    const auto firstLine = nextLegacyLine(wire);
    const size_t separator = firstLine.rfind(' ');
    if (separator == 0 || separator == firstLine.npos ||
        firstLine.substr(separator + 1, 7) != "SHIORI/") {
        return luaL_error(state, "invalid SHIORI request line");
    }

    lua_newtable(state);
    setLegacyField(state, "command", firstLine.substr(0, separator));
    setLegacyField(state, "version", firstLine.substr(separator + 1));
    while (!wire.empty()) {
        const auto line = nextLegacyLine(wire);
        if (line.empty()) break;
        const size_t colon = line.find(':');
        if (colon == 0 || colon == line.npos) continue;
        auto value = line.substr(colon + 1);
        const size_t start = value.find_first_not_of(" \t");
        value.remove_prefix(start == value.npos ? value.size() : start);
        setLegacyField(state, line.substr(0, colon), value);
    }
    return 1;
}

// SHIOLINK may send CP932 filesystem names. Darwin and Lua IO need UTF-8.
bool decodeLoadPath(std::string& directory, bool cp932) {
    if (directory.empty() || directory.front() != '/' || directory.find('\0') != directory.npos) return false;
    if (cp932) {
        auto converted = transcode(directory, "CP932", "UTF-8");
        if (!converted) return false;
        directory = std::move(*converted);
    }
    if (directory.back() != '/') directory.push_back('/');
    return true;
}

class LuaSession {
public:
    ~LuaSession() { finish(); }

    bool start(const std::string& directory) {
        state_.reset(luaL_newstate());
        if (!state_) return false;
        luaL_openlibs(state_.get());
        lua_register(state_.get(), "reqparse", legacyRequestTable);
        lua_register(state_.get(), "encoding", legacyEncoding);
        lua_register(state_.get(), "conv_enc", legacyEncoding);
        lua_getglobal(state_.get(), "package");
        lua_pushstring(state_.get(), (directory + "?.lua").c_str());
        lua_setfield(state_.get(), -2, "path");
        lua_pop(state_.get(), 1);

        const std::string entry = directory + "index.lua";
        if (luaL_loadfile(state_.get(), entry.c_str()) != LUA_OK || lua_pcall(state_.get(), 0, 0, 0) != LUA_OK) {
            std::cerr << "tkytk: index.lua failed\n";
            return false;
        }
        if (!call("load", directory)) return false;
        active_ = lua_toboolean(state_.get(), -1);
        lua_pop(state_.get(), 1);
        return active_;
    }

    std::optional<std::string> request(const std::string& wire) {
        // The legacy host reopens the standard libraries before each request.
        luaL_openlibs(state_.get());
        if (!call("request", wire)) return std::nullopt;
        size_t length = 0;
        const char* text = lua_tolstring(state_.get(), -1, &length);
        std::optional<std::string> response;
        if (text && isResponse(std::string_view(text, length))) response.emplace(text, length);
        lua_pop(state_.get(), 1);
        return response;
    }

    bool finish() {
        if (!active_) return true;
        active_ = false;
        if (!call("unload")) return false;
        const bool success = lua_toboolean(state_.get(), -1);
        lua_pop(state_.get(), 1);
        return success;
    }

private:
    std::unique_ptr<lua_State, decltype(&lua_close)> state_{nullptr, lua_close};
    bool active_ = false;

    bool call(const char* name, std::optional<std::string_view> argument = std::nullopt) {
        lua_getglobal(state_.get(), name);
        if (argument) lua_pushlstring(state_.get(), argument->data(), argument->size());
        if (lua_pcall(state_.get(), argument ? 1 : 0, 1, 0) == LUA_OK) return true;
        lua_pop(state_.get(), 1);
        std::cerr << "tkytk: " << name << " callback failed\n";
        return false;
    }
};
} // namespace

int main(int argc, char** argv) {
    const bool cp932 = argc == 3 && std::string_view(argv[1]) == "--load-path-charset"
        && std::string_view(argv[2]) == "CP932";
    if (argc != 1 && !cp932) {
        std::cerr << "usage: tkytk-shiolink [--load-path-charset CP932]\n";
        return 2;
    }
    auto output = openProtocolPipe();
    if (!output) return 3;

    std::string control;
    if (readLine(control) != LineStatus::complete || control.compare(0, 3, "*L:") != 0) return 4;
    std::string directory = control.substr(3);
    LuaSession session;
    if (!decodeLoadPath(directory, cp932) || !session.start(directory)) return 5;
    while (true) {
        const LineStatus status = readLine(control);
        if (status == LineStatus::eof || (status == LineStatus::complete && control == "*U:")) {
            return session.finish() ? 0 : 6;
        }
        if (status != LineStatus::complete || control.compare(0, 3, "*S:") != 0 || control.size() == 3) return 7;
        if (!writeWire(output.get(), control + "\r\n")) return 8;
        std::string wire;
        if (!readRequest(wire)) return 7;
        const auto response = session.request(wire);
        if (!writeWire(output.get(), response ? std::string_view(*response) : requestError)) return 8;
    }
}
