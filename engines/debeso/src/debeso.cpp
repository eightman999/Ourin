#include <sandbox.h>
#include <sqlite.h>

#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <iconv.h>
#include <iostream>
#include <memory>
#include <optional>
#include <random>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

extern "C" const char* sqlite_temp_directory;

namespace {

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

constexpr std::size_t maxSQLBytes = 32 * 1024;
constexpr std::size_t maxRequestBytes = 2 * maxSQLBytes + 64;
constexpr std::size_t maxResponseBytes = 1024 * 1024;
constexpr std::size_t maxValues = 4096;

struct Response {
    int status = 200;
    std::string result = "0";
    std::vector<std::string> values;
};

Response failure(int code, std::string description, int status = 200) {
    return {status, "-" + std::to_string(code), {std::move(description)}};
}

Response sqliteFailure(int code) {
    return failure(code, sqlite_error_string(code));
}

void appendJSONString(std::string& json, std::string_view value) {
    constexpr char digits[] = "0123456789abcdef";
    json += '"';
    for (unsigned char byte : value) {
        if (byte == '"' || byte == '\\') {
            json += '\\';
            json += static_cast<char>(byte);
        } else if (byte < 0x20) {
            json += "\\u00";
            json += digits[byte >> 4];
            json += digits[byte & 0x0f];
        } else {
            json += static_cast<char>(byte);
        }
    }
    json += '"';
}

std::string jsonResponse(const Response& response) {
    std::string json = "{\"status\":" + std::to_string(response.status) + ",\"result\":";
    appendJSONString(json, response.result);
    json += ",\"values\":[";
    bool first = true;
    for (const auto& value : response.values) {
        if (!first) json += ',';
        appendJSONString(json, value);
        if (json.size() > maxResponseBytes) return {};
        first = false;
    }
    json += "]}";
    return json.size() <= maxResponseBytes ? std::move(json) : std::string();
}

std::optional<std::string> transcode(std::string_view input, const char* destination, const char* source) {
    iconv_t converter = iconv_open(destination, source);
    if (converter == reinterpret_cast<iconv_t>(-1)) return std::nullopt;
    std::string converted(input.size() * 4 + 8, '\0');
    auto* in = const_cast<char*>(input.data());
    auto* out = converted.data();
    auto inputLeft = input.size();
    auto outputLeft = converted.size();
    const auto status = iconv(converter, &in, &inputLeft, &out, &outputLeft);
    iconv_close(converter);
    if (status == static_cast<std::size_t>(-1) || inputLeft != 0) return std::nullopt;
    converted.resize(converted.size() - outputLeft);
    return converted;
}

int nibble(char byte) {
    if (byte >= '0' && byte <= '9') return byte - '0';
    if (byte >= 'a' && byte <= 'f') return byte - 'a' + 10;
    if (byte >= 'A' && byte <= 'F') return byte - 'A' + 10;
    return -1;
}

std::optional<std::string> decodeHex(std::string_view hex) {
    if (hex.size() % 2 || hex.size() > 2 * maxSQLBytes) return std::nullopt;
    std::string result;
    result.reserve(hex.size() / 2);
    for (std::size_t i = 0; i < hex.size(); i += 2) {
        const auto high = nibble(hex[i]), low = nibble(hex[i + 1]);
        if (high < 0 || low < 0 || (high == 0 && low == 0)) return std::nullopt;
        result += static_cast<char>(high * 16 + low);
    }
    return result;
}

struct Options {
    bool everyFirstColumn = false;
    bool join = false;
};

std::optional<Options> parseOptions(std::string_view arguments) {
    Options options;
    while (!arguments.empty()) {
        if (arguments.front() == ' ' || arguments.front() == '\t') {
            arguments.remove_prefix(1);
            continue;
        }
        if (arguments.front() != '-') return std::nullopt;
        arguments.remove_prefix(1);
        const auto next = arguments.find_first_of(" \t");
        const auto flags = arguments.substr(0, next);
        if (flags.empty()) return std::nullopt;
        for (char flag : flags) {
            switch (flag) {
                case 'f': options.everyFirstColumn = true; break;
                case 'r': options.everyFirstColumn = false; break;
                case 'j': options.join = true; break;
                default: return std::nullopt;
            }
        }
        arguments.remove_prefix(flags.size());
    }
    return options;
}

/// Only host-independent SQL operations on the selected database and its temporary tables.
int authorize(void*, int operation, const char*, const char*, const char* database, const char*) {
    if (database && std::strcmp(database, "main") && std::strcmp(database, "temp")) return SQLITE_DENY;
    switch (operation) {
        case SQLITE_SELECT:
        case SQLITE_READ:
        case SQLITE_INSERT:
        case SQLITE_UPDATE:
        case SQLITE_DELETE:
        case SQLITE_CREATE_TABLE:
        case SQLITE_DROP_TABLE:
        case SQLITE_CREATE_INDEX:
        case SQLITE_DROP_INDEX:
        case SQLITE_CREATE_TEMP_TABLE:
        case SQLITE_DROP_TEMP_TABLE:
        case SQLITE_CREATE_TEMP_INDEX:
        case SQLITE_DROP_TEMP_INDEX:
        case SQLITE_TRANSACTION:
            return SQLITE_OK;
        default:
            return SQLITE_DENY;
    }
}

bool isOnlySQLTrivia(std::string_view tail) {
    while (!tail.empty()) {
        if (std::isspace(static_cast<unsigned char>(tail.front()))) {
            tail.remove_prefix(1);
        } else if (tail.substr(0, 2) == "--") {
            const auto nextLine = tail.find_first_of("\r\n");
            if (nextLine == std::string_view::npos) return true;
            tail.remove_prefix(nextLine);
        } else if (tail.substr(0, 2) == "/*") {
            const auto endComment = tail.find("*/", 2);
            if (endComment == std::string_view::npos) return false;
            tail.remove_prefix(endComment + 2);
        } else {
            return false;
        }
    }
    return true;
}

struct QueryDeadline {
    sqlite* database;
    Clock::time_point end = Clock::now() + std::chrono::seconds(1);
    bool expired = false;

    explicit QueryDeadline(sqlite* database) : database(database) {
        sqlite_progress_handler(database, 1000, check, this);
    }
    ~QueryDeadline() { sqlite_progress_handler(database, 0, nullptr, nullptr); }

    static int check(void* context) {
        auto& deadline = *static_cast<QueryDeadline*>(context);
        deadline.expired = Clock::now() >= deadline.end;
        return deadline.expired ? 1 : 0;
    }
};

Response execute(sqlite* database, std::string_view sql, const Options& options, bool retrySchemaChange = true) {
    auto legacySQL = transcode(sql, "GB18030", "UTF-8");
    if (!legacySQL || legacySQL->size() > maxSQLBytes) return failure(SQLITE_ERROR, "invalid SQL encoding or size");

    QueryDeadline deadline(database);
    sqlite_vm* compiled = nullptr;
    const char* tail = nullptr;
    const auto compiledStatus = sqlite_compile(database, legacySQL->c_str(), &tail, &compiled, nullptr);
    if (compiledStatus == SQLITE_SCHEMA && retrySchemaChange && !compiled) {
        return execute(database, sql, options, false);
    }
    if (compiledStatus != SQLITE_OK) return sqliteFailure(compiledStatus);
    if (!compiled) return {};

    const auto finish = [](sqlite_vm* query) { sqlite_finalize(query, nullptr); };
    std::unique_ptr<sqlite_vm, decltype(finish)> statement(compiled, finish);
    if (tail && !isOnlySQLTrivia(tail)) return failure(SQLITE_ERROR, "one SQL statement per request");

    Response response;
    std::size_t rows = 0, totalBytes = 0;
    int columnCount = 0, status = SQLITE_OK;
    const char** columns = nullptr;
    static thread_local std::mt19937_64 random(std::random_device{}());
    while ((status = sqlite_step(statement.get(), &columnCount, &columns, nullptr)) == SQLITE_ROW) {
        ++rows;
        if (!options.everyFirstColumn && std::uniform_int_distribution<std::size_t>(1, rows)(random) != 1) continue;
        if (!options.everyFirstColumn) {
            response.values.clear();
            totalBytes = 0;
        }
        const auto width = options.everyFirstColumn ? std::min(1, columnCount) : columnCount;
        for (int i = 0; i < width; ++i) {
            const auto* raw = columns[i] ? columns[i] : "";
            const auto size = strnlen(raw, maxResponseBytes + 1);
            if (size > maxResponseBytes || response.values.size() == maxValues) return sqliteFailure(SQLITE_TOOBIG);
            auto value = transcode(std::string_view(raw, size), "UTF-8", "GB18030");
            if (!value) return failure(SQLITE_ERROR, "invalid GB18030 database value");
            totalBytes += value->size();
            if (totalBytes > maxResponseBytes) return sqliteFailure(SQLITE_TOOBIG);
            response.values.push_back(std::move(*value));
        }
    }
    const auto finalizedStatus = sqlite_finalize(statement.release(), nullptr);
    if (deadline.expired) return sqliteFailure(SQLITE_INTERRUPT);
    // Like sqlite_exec, recompile when SQLite rejects a stale schema before emitting any rows.
    if (finalizedStatus == SQLITE_SCHEMA && rows == 0 && retrySchemaChange) {
        return execute(database, sql, options, false);
    }
    if (finalizedStatus != SQLITE_OK) return sqliteFailure(finalizedStatus);
    if (status != SQLITE_DONE) return sqliteFailure(status);

    if (!options.join || columnCount <= 0) {
        response.result = std::to_string(options.everyFirstColumn ? rows : std::min<std::size_t>(rows, 1));
        return response;
    }
    response.result.clear();
    for (std::size_t index = 0; index < response.values.size(); ++index) {
        if (index != 0) response.result += '\x01';
        response.result += response.values[index];
    }
    response.values.clear();
    return response;
}

Response request(sqlite* database, std::string_view line) {
    if (line == "V" || line == "Q") return {};
    if (line.substr(0, 2) != "Q\t") return failure(1, "invalid request frame", 400);
    line.remove_prefix(2);
    const auto separator = line.find('\t');
    auto first = decodeHex(line.substr(0, separator));
    if (!first) return failure(1, "invalid request argument", 400);
    if (separator == std::string_view::npos) {
        return first->empty() ? Response{} : execute(database, *first, {});
    }

    auto second = decodeHex(line.substr(separator + 1));
    if (!second) return failure(1, "invalid request argument", 400);
    if (second->empty()) return first->empty() ? Response{} : execute(database, *first, {});
    const auto options = parseOptions(*first);
    return options ? execute(database, *second, *options) : failure(1, "invalid query options", 400);
}

std::optional<std::string> quotedPath(const fs::path& path) {
    std::string result = "\"";
    for (unsigned char byte : path.native()) {
        if (byte < 0x20 || byte == 0x7f) return std::nullopt;
        if (byte == '\\' || byte == '"') result += '\\';
        result += static_cast<char>(byte);
    }
    return result + '"';
}

bool enterSandbox(const fs::path& database, const fs::path& journal, const fs::path& scratch) {
    const auto db = quotedPath(database), wal = quotedPath(journal), tmp = quotedPath(scratch);
    const auto directory = quotedPath(database.parent_path());
    if (!db || !wal || !tmp || !directory) return false;
    const std::string profile =
        "(version 1) (deny default) (allow sysctl-read)"
        "(allow file-read* file-map-executable (subpath \"/usr/lib\") (subpath \"/System/Library\"))"
        "(allow file-read* (subpath \"/usr/share/i18n\"))"
        "(allow file-read-metadata (literal " + *directory + "))"
        "(allow file-read* file-write* (literal " + *db + ") (literal " + *wal + ") (subpath " + *tmp + "))";
    char* error = nullptr;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const auto status = sandbox_init(profile.c_str(), 0, &error);
    if (error) sandbox_free_error(error);
#pragma clang diagnostic pop
    return status == 0;
}

bool regularOwnedFile(const fs::path& path, bool allowAbsent, struct stat* details = nullptr) {
    struct stat info {};
    if (lstat(path.c_str(), &info) != 0) return allowAbsent && errno == ENOENT;
    if (!S_ISREG(info.st_mode) || info.st_uid != geteuid() || info.st_nlink != 1) return false;
    if (details) *details = info;
    return true;
}

struct TemporaryDirectory {
    fs::path path;
    ~TemporaryDirectory() {
        if (!path.empty()) {
            std::error_code ignored;
            fs::remove_all(path, ignored);
        }
    }
};

int startupError(std::string_view message) {
    std::string json = "{\"ready\":false,\"error\":";
    appendJSONString(json, message);
    std::cout << json << "}" << std::endl;
    return 1;
}

} // namespace

int main(int argc, char** argv) {
    try {
        if (argc != 3 || std::string_view(argv[1]) != "--ghost-root" || !fs::path(argv[2]).is_absolute()) {
            return startupError("expected --ghost-root and an absolute path");
        }

        std::error_code error;
        const auto master = fs::canonical(argv[2], error);
        if (error || master.filename() != "master" || master.parent_path().filename() != "ghost") {
            return startupError("expected the installed ghost/master directory");
        }
        const auto saori = master / "saori";
        if (!fs::is_directory(fs::symlink_status(saori, error)) || error) {
            return startupError("expected the ghost's saori directory");
        }
        const auto databasePath = saori / "debeso.db";
        const auto journal = saori / "debeso.db-journal";
        struct stat openedFile {};
        if (!regularOwnedFile(databasePath, false, &openedFile) || !regularOwnedFile(journal, true)) {
            return startupError("unsafe or missing ghost database");
        }

        const auto parent = fs::canonical(fs::temp_directory_path(error), error);
        if (error) return startupError("temporary directory unavailable");
        auto name = (parent / "ourin-debeso-XXXXXX").native();
        TemporaryDirectory scratch;
        if (!mkdtemp(name.data())) return startupError("temporary directory unavailable");
        scratch.path = name;
        if (!enterSandbox(databasePath, journal, scratch.path)) return startupError("required macOS sandbox unavailable");
        sqlite_temp_directory = scratch.path.c_str();

        const auto close = [](sqlite* database) { sqlite_close(database); };
        std::unique_ptr<sqlite, decltype(close)> database(sqlite_open(databasePath.c_str(), 0, nullptr), close);
        if (!database) return startupError("unable to open SQLite 2 database");
        if (sqlite_set_authorizer(database.get(), authorize, nullptr) != SQLITE_OK) {
            return startupError("unable to restrict database operations");
        }
        sqlite_busy_timeout(database.get(), 1000);
        std::cout << "{\"ready\":true}" << std::endl;

        std::string line;
        for (int character = std::cin.get(); character != EOF; character = std::cin.get()) {
            if (character != '\n') {
                if (line.size() > maxRequestBytes) return 2;
                line += static_cast<char>(character);
                continue;
            }
            struct stat current {};
            if (line.size() > maxRequestBytes) return 2;
            if (!regularOwnedFile(databasePath, false, &current) || current.st_dev != openedFile.st_dev ||
                current.st_ino != openedFile.st_ino || !regularOwnedFile(journal, true)) {
                std::cout << jsonResponse(failure(SQLITE_CANTOPEN, "ghost database changed")) << std::endl;
                return 1;
            }
            auto output = jsonResponse(request(database.get(), line));
            if (output.empty()) output = jsonResponse(sqliteFailure(SQLITE_TOOBIG));
            std::cout << output << std::endl;
            line.clear();
        }
        return line.empty() ? 0 : 2;
    } catch (const std::exception&) {
        // Exceptions may contain host paths and must not become protocol output.
        return 1;
    }
}
