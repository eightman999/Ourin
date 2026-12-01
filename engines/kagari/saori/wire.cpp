#include "module.hpp"

#include <charconv>
#include <fstream>
#include <iconv.h>
#include <optional>

namespace ourin::kagari::saori {
namespace {

namespace fs = std::filesystem;
using Factory = std::unique_ptr<Module> (*)(const fs::path&);

constexpr std::size_t maximumRequest = 64 * 1024;
constexpr std::size_t maximumArguments = 256;

std::string asciiLower(std::string_view text) {
    std::string result(text);
    for (auto& ch : result) {
        if (ch >= 'A' && ch <= 'Z') ch += 'a' - 'A';
    }
    return result;
}

std::string_view nextLine(std::string_view& wire) {
    const auto end = wire.find('\n');
    auto line = wire.substr(0, end);
    wire.remove_prefix(end == std::string_view::npos ? wire.size() : end + 1);
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    return line;
}

std::optional<std::string> utf8(std::string_view value, const std::string& charset) {
    auto converter = iconv_open("UTF-8", charset.c_str());
    if (converter == reinterpret_cast<iconv_t>(-1)) return std::nullopt;
    std::string output(value.size() * 4 + 16, '\0');
    char* from = const_cast<char*>(value.data());
    char* to = output.data();
    auto remaining = value.size();
    auto capacity = output.size();
    const auto status = iconv(converter, &from, &remaining, &to, &capacity);
    iconv_close(converter);
    if (status == static_cast<std::size_t>(-1) || remaining != 0) return std::nullopt;
    output.resize(output.size() - capacity);
    return output;
}

std::string singleLine(std::string text) {
    for (auto& ch : text) {
        if (ch == '\r' || ch == '\n' || ch == '\0') ch = ' ';
    }
    return text;
}

std::string render(const Reply& response) {
    switch (response.status) {
        case 204: return "SAORI/1.0 204 No Content\r\n\r\n";
        case 400: return "SAORI/1.0 400 Bad Request\r\n\r\n";
        case 503: return "SAORI/1.0 503 Service Unavailable\r\n\r\n";
        case 200: break;
        default: return "SAORI/1.0 500 Internal Server Error\r\n\r\n";
    }
    auto wire = "SAORI/1.0 200 OK\r\nCharset: UTF-8\r\nResult: " + singleLine(response.result) + "\r\n";
    for (std::size_t index = 0; index < response.values.size(); ++index) {
        wire += "Value" + std::to_string(index) + ": " + singleLine(response.values[index]) + "\r\n";
    }
    return wire + "\r\n";
}

class OSDetect final : public Module {
public:
    Reply request(const std::vector<std::string>& arguments) override {
        if (arguments.size() != 1 || arguments.front() != "getOSName") return {400, {}, {}};
        return {200, "Darwin", {}};
    }
};

std::unique_ptr<Module> openOSDetect(const fs::path&) {
    return std::make_unique<OSDetect>();
}

}

std::unique_ptr<Module> openBuiltin(const fs::path& root, const fs::path& dll) {
    const auto lower = asciiLower(dll.filename().string());
    Factory factory = nullptr;
    if (lower == "budoux.dll") factory = openBudouX;
    else if (lower == "charlotte.dll") factory = openCharlotte;
    else if (lower == "cocoa.dll") factory = openCocoa;
    else if (lower == "kay.dll") factory = openKay;
    else if (lower == "mahjongutilcustom.dll") factory = openMahjongUtil;
    else if (lower == "mio.dll") factory = openConnect6;
    else if (lower == "sharo.dll") factory = openSharo;
    else if (lower == "texasholdemutil.dll") factory = openTexasHoldem;
    else if (lower == "os_detect.dll") factory = openOSDetect;
    else if (lower == "saori_word2vec.dll") factory = openWord2Vec;
    else return nullptr;

    std::error_code error;
    const auto physicalRoot = fs::canonical(root, error);
    if (error || !fs::is_regular_file(fs::symlink_status(dll, error))) return nullptr;
    const auto marker = fs::canonical(dll, error);
    if (error) return nullptr;
    const auto relative = marker.lexically_relative(physicalRoot);
    if (relative.empty() || relative.is_absolute() || *relative.begin() == "..") return nullptr;
    char magic[2]{};
    std::ifstream file(marker, std::ios::binary);
    if (!file.read(magic, sizeof(magic)) || magic[0] != 'M' || magic[1] != 'Z') return nullptr;
    return factory(marker.parent_path());
}

std::string requestBuiltin(Module& module, std::string_view wire) {
    if (wire.size() > maximumRequest || wire.find('\0') != std::string_view::npos) return render({400, {}, {}});
    const auto command = asciiLower(nextLine(wire));
    if (command == "get version saori/1.0") return render({204, {}, {}});
    if (command != "execute saori/1.0") return render({400, {}, {}});

    std::string charset = "UTF-8";
    std::vector<std::string_view> fields;
    while (!wire.empty()) {
        const auto line = nextLine(wire);
        if (line.empty()) break;
        const auto colon = line.find(':');
        if (colon == std::string_view::npos) continue;
        const auto name = asciiLower(line.substr(0, colon));
        auto value = line.substr(colon + 1);
        if (!value.empty() && (value.front() == ' ' || value.front() == '\t')) value.remove_prefix(1);
        if (name == "charset") {
            if (value.empty() || value.size() > 32) return render({400, {}, {}});
            charset = std::string(value);
        } else if (name.rfind("argument", 0) == 0) {
            std::size_t index = 0;
            const auto end = name.data() + name.size();
            auto parsed = std::from_chars(name.data() + 8, end, index);
            if (parsed.ec != std::errc{} || parsed.ptr != end || index >= maximumArguments) {
                return render({400, {}, {}});
            }
            if (fields.size() <= index) fields.resize(index + 1);
            fields[index] = value;
        }
    }
    const auto lower = asciiLower(charset);
    if (lower == "shift_jis" || lower == "shift-jis" || lower == "sjis" || lower == "windows-31j") {
        charset = "CP932";
    }
    std::vector<std::string> arguments;
    arguments.reserve(fields.size());
    for (const auto field : fields) {
        // Missing numbered arguments occupy their original position.
        if (field.empty()) {
            arguments.emplace_back();
            continue;
        }
        auto decoded = utf8(field, charset);
        if (!decoded) return render({400, {}, {}});
        arguments.push_back(std::move(*decoded));
    }
    return render(module.request(arguments));
}

} // namespace ourin::kagari::saori
