#include "OfficialVariableCodec.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <cmath>
#include <cstdlib>
#include <iomanip>
#include <iconv.h>
#include <limits>
#include <locale>
#include <locale.h>
#include <memory>
#include <sstream>
#include <type_traits>
#include <utility>
#include <vector>

namespace yaya {
namespace {

constexpr std::string_view charsetHeader = "//savefile_charset,";
constexpr std::string_view quoteEscape = "_EsC_DoUbLe_QuOtE_";
constexpr std::string_view controlEscape = "_EsC_CtRl_CoDe_";
constexpr std::string_view arrayMarker = "IARRAY";
constexpr std::string_view hashMarker = "IHASH=IHASH";
constexpr size_t maxFileSize = 16 * 1024 * 1024;
constexpr size_t maxDepth = 64;
constexpr size_t maxFieldCount = 65536;

// SERIALIZEVAR / DESERIALIZEVAR は巨大な配列（数十万要素）も 1 行にする。変数ファイル
// 向けの上限はファイルを読むときの防御なので、値単体の変換では緩める。
constexpr size_t relaxedFileSize = 512 * 1024 * 1024;
constexpr size_t relaxedFieldCount = 64 * 1024 * 1024;
thread_local bool relaxedLimits = false;
size_t fileSizeLimit() { return relaxedLimits ? relaxedFileSize : maxFileSize; }
size_t fieldCountLimit() { return relaxedLimits ? relaxedFieldCount : maxFieldCount; }
struct RelaxedLimitScope {
    bool saved;
    RelaxedLimitScope() : saved(relaxedLimits) { relaxedLimits = true; }
    ~RelaxedLimitScope() { relaxedLimits = saved; }
};

enum class Charset { UTF8, CP932 };

std::optional<Charset> parseCharset(std::string_view charset) {
    std::string name;
    for (char ch : charset) {
        if (ch == '-' || ch == '_' || ch == '.' || ch == ' ' || ch == '\t') continue;
        name += (ch >= 'A' && ch <= 'Z') ? static_cast<char>(ch - 'A' + 'a') : ch;
    }
    if (name == "utf8" || name == "utf8n" || name == "csutf8" || name == "cp65001") {
        return Charset::UTF8;
    }
    if (name.empty() || name == "default" || name == "osnative" || name == "ansi" ||
        name == "shiftjis" || name == "sjis" || name == "xsjis" || name == "cp932" || name == "ms932" ||
        name == "mskanji" || name == "windows31j" || name == "windows932" || name == "csshiftjis" ||
        name == "cswindows31j" || name == "xmscp932") {
        return Charset::CP932;
    }
    return std::nullopt;
}

std::optional<std::string> convertCharset(std::string_view bytes, const char* from, const char* to) {
    const auto converter = iconv_open(to, from);
    if (converter == (iconv_t)-1) return std::nullopt;
    struct ConverterGuard {
        iconv_t handle;
        ~ConverterGuard() { iconv_close(handle); }
    } guard{converter};

    std::string output;
    output.reserve(bytes.size());
    char* source = const_cast<char*>(bytes.data());
    size_t sourceLeft = bytes.size();
    while (sourceLeft != 0) {
        std::array<char, 4096> buffer;
        char* target = buffer.data();
        size_t targetLeft = buffer.size();
        const auto count = iconv(converter, &source, &sourceLeft, &target, &targetLeft);
        if ((count == static_cast<size_t>(-1) && errno != E2BIG) ||
            (count != static_cast<size_t>(-1) && count != 0)) return std::nullopt;
        output.append(buffer.data(), buffer.size() - targetLeft);
        if (output.size() > maxFileSize) return std::nullopt;
    }
    return output;
}

void transformBytes(std::string& bytes, bool encode) {
    for (char& ch : bytes) {
        const auto byte = static_cast<unsigned char>(ch);
        if (encode) {
            const auto masked = byte ^ 0x5a;
            ch = static_cast<char>((masked << 3) | (masked >> 5));
        } else {
            ch = static_cast<char>(((byte >> 3) | ((byte & 7) << 5)) ^ 0x5a);
        }
    }
}

bool hasPrefix(std::string_view text, std::string_view prefix) {
    return text.substr(0, prefix.size()) == prefix;
}

std::string_view trim(std::string_view text) {
    const auto first = text.find_first_not_of(" \t");
    if (first == std::string_view::npos) return {};
    return text.substr(first, text.find_last_not_of(" \t") - first + 1);
}

bool isControl(unsigned char ch) { return ch < 0x20; }
bool isDigit(char ch) { return ch >= '0' && ch <= '9'; }

bool validName(std::string_view name) {
    if (name.empty() || name.front() == '_' || std::all_of(name.begin(), name.end(), isDigit)) return false;
    return std::all_of(name.begin(), name.end(), [](unsigned char ch) {
        return ch >= 0x80 || (ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= 'a' && ch <= 'z') || ch == '_' || ch == '.' || ch == '\'' || ch == '\\';
    });
}

bool validCallbacks(std::string_view callbacks) {
    return callbacks.empty() || (std::count(callbacks.begin(), callbacks.end(), '|') == 2 &&
        callbacks.find_first_of(",\"") == std::string_view::npos &&
        std::none_of(callbacks.begin(), callbacks.end(), isControl));
}

std::optional<std::vector<std::string_view>> splitOutside(std::string_view text, char separator) {
    std::vector<std::string_view> parts;
    size_t start = 0;
    size_t braceDepth = 0;
    bool quoted = false;
    for (size_t i = 0; i < text.size(); ++i) {
        const char ch = text[i];
        if (ch == '"') {
            quoted = !quoted;
        } else if (!quoted) {
            if (ch == '{') {
                if (++braceDepth > maxDepth) return std::nullopt;
            } else if (ch == '}') {
                if (braceDepth == 0) return std::nullopt;
                --braceDepth;
            } else if (ch == separator && braceDepth == 0) {
                if (parts.size() >= fieldCountLimit() - 1) return std::nullopt;
                parts.push_back(text.substr(start, i - start));
                start = i + 1;
            }
        }
    }
    if (quoted || braceDepth != 0) return std::nullopt;
    parts.push_back(text.substr(start));
    return parts;
}

bool escapedControl(std::string_view text) {
    return text.size() > controlEscape.size() && hasPrefix(text, controlEscape) &&
        text[controlEscape.size()] > '@' && text[controlEscape.size()] <= '_';
}

std::optional<std::string> unquote(std::string_view token) {
    if (token.size() < 2 || token.front() != '"' || token.back() != '"') return std::nullopt;
    token.remove_prefix(1);
    token.remove_suffix(1);
    if (token.find('"') != std::string_view::npos || std::any_of(token.begin(), token.end(), isControl)) {
        return std::nullopt;
    }
    std::string result;
    result.reserve(token.size());
    while (!token.empty()) {
        if (hasPrefix(token, quoteEscape)) {
            result += '"';
            token.remove_prefix(quoteEscape.size());
        } else if (escapedControl(token)) {
            result += static_cast<char>(token[controlEscape.size()] - '@');
            token.remove_prefix(controlEscape.size() + 1);
        } else {
            result += token.front();
            token.remove_prefix(1);
        }
    }
    return result;
}

std::optional<double> parseFiniteDouble(const std::string& token) {
    static const std::unique_ptr<std::remove_pointer_t<locale_t>, decltype(&freelocale)> locale(
        newlocale(LC_NUMERIC_MASK, "C", nullptr), freelocale);
    if (!locale) return std::nullopt;
    char* end = nullptr;
    errno = 0;
    const double number = strtod_l(token.c_str(), &end, locale.get());
    if (end == token.c_str() || end != token.c_str() + token.size() || !std::isfinite(number) ||
        (errno == ERANGE && number == 0)) return std::nullopt;
    return number;
}

std::optional<Value> decodeScalar(std::string_view token) {
    if (token.empty()) return std::nullopt;
    if (token.front() == '"') {
        const auto text = unquote(token);
        return text ? std::optional<Value>(Value(*text)) : std::nullopt;
    }
    if (token == "inf" || token == "1.#INF00") return Value(std::numeric_limits<double>::infinity());
    if (token == "-inf" || token == "-1.#INF00") return Value(-std::numeric_limits<double>::infinity());
    if (token == "nan" || token == "-nan" || token == "1.#QNAN0" || token == "-1.#QNAN0" ||
        token == "1.#IND00" || token == "-1.#IND00") return Value(std::numeric_limits<double>::quiet_NaN());
    if (token.find('.') != std::string_view::npos) {
        const auto digits = (token.front() == '+' || token.front() == '-') ? token.substr(1) : token;
        if (std::count(digits.begin(), digits.end(), '.') != 1 ||
            !std::all_of(digits.begin(), digits.end(), [](char ch) { return isDigit(ch) || ch == '.'; })) {
            return std::nullopt;
        }
        const auto number = parseFiniteDouble(std::string(token));
        return number ? std::optional<Value>(Value(*number)) : std::nullopt;
    }
    if (token.front() == '+') {
        token.remove_prefix(1);
        if (token.empty() || !isDigit(token.front())) return std::nullopt;
    }
    if (token.empty()) return std::nullopt;
    std::int64_t number = 0;
    const char* end = token.data() + token.size();
    const auto parsed = std::from_chars(token.data(), end, number);
    return parsed.ec == std::errc{} && parsed.ptr == end ? std::optional<Value>(Value(number)) : std::nullopt;
}

std::optional<Value> decodeElement(std::string_view text, size_t depth);

std::optional<Value> decodeCollection(const std::vector<std::string_view>& parts, bool dictionary, size_t depth) {
    if (depth > maxDepth || parts.size() < 2) return std::nullopt;
    const auto sentinel = dictionary ? hashMarker : arrayMarker;
    size_t elementCount = parts.size();
    if (parts.size() == 2 && trim(parts[1]) == sentinel) {
        elementCount = trim(parts[0]) == sentinel ? 0 : 1;
    }
    if (dictionary) {
        std::map<std::string, Value> values;
        for (size_t i = 0; i < elementCount; ++i) {
            const auto fields = splitOutside(parts[i], '=');
            if (!fields || fields->size() != 2) return std::nullopt;
            // The upstream map permits typed keys. Value::Dictionary only represents strings.
            // 本家は整数キーを引用符なしで書く。文字列キーと同じ表へ正規化して受け取る。
            const auto keyToken = trim((*fields)[0]);
            std::optional<std::string> key;
            if (!keyToken.empty() && keyToken.front() == '"') {
                key = unquote(keyToken);
            } else if (const auto scalar = decodeScalar(keyToken)) {
                key = Value::hashKey(*scalar);
            }
            auto value = decodeElement(trim((*fields)[1]), depth);
            if (!key || !value || !values.emplace(std::move(*key), std::move(*value)).second) return std::nullopt;
        }
        return Value(values);
    }
    std::vector<Value> values;
    values.reserve(elementCount);
    for (size_t i = 0; i < elementCount; ++i) {
        auto value = decodeElement(trim(parts[i]), depth);
        if (!value) return std::nullopt;
        values.push_back(std::move(*value));
    }
    return Value(values);
}

std::optional<Value> decodeElement(std::string_view text, size_t depth) {
    if (text == "IVOID") return Value();
    const bool array = hasPrefix(text, "IARRAY{");
    const bool dictionary = hasPrefix(text, "IHASH{");
    if (!array && !dictionary) return decodeScalar(text);
    if (depth >= maxDepth || text.back() != '}') return std::nullopt;
    const size_t prefix = array ? 7 : 6;
    const auto parts = splitOutside(text.substr(prefix, text.size() - prefix - 1), ':');
    return parts ? decodeCollection(*parts, dictionary, depth + 1) : std::nullopt;
}

std::optional<Value> decodeRootValue(std::string_view text) {
    const auto parts = splitOutside(text, ':');
    if (!parts) return std::nullopt;
    if (parts->size() == 1) return decodeScalar(trim(text));
    const auto equals = splitOutside(parts->front(), '=');
    if (!equals) return std::nullopt;
    return decodeCollection(*parts, equals->size() > 1, 1);
}

bool decodeRecord(std::string_view row, OfficialSavedVariables& values) {
    const auto fields = splitOutside(row, ',');
    if (!fields || fields->size() < 3 || !validName((*fields)[0]) || values.size() >= maxFieldCount) return false;
    auto value = decodeRootValue((*fields)[1]);
    if (!value) return false;

    const auto delimiterField = trim((*fields)[2]);
    std::string delimiter;
    std::string callbacks;
    if (!delimiterField.empty() && delimiterField.front() == '"') {
        auto decoded = unquote(delimiterField);
        if (!decoded || fields->size() > 4) return false;
        delimiter = std::move(*decoded);
        if (fields->size() == 4) callbacks = (*fields)[3];
    } else {
        // Older builds wrote the delimiter as the unquoted remainder, even when it was a comma.
        const size_t offset = static_cast<size_t>((*fields)[2].data() - row.data());
        const auto remainder = row.substr(offset);
        if (remainder.find('"') != std::string_view::npos || std::any_of(remainder.begin(), remainder.end(), isControl)) {
            return false;
        }
        delimiter = remainder;
    }
    if (delimiter.empty() || !validCallbacks(callbacks)) return false;
    return values.emplace((*fields)[0], OfficialSavedVariable{std::move(*value), std::move(delimiter), std::move(callbacks)}).second;
}

bool appendQuoted(std::string& output, std::string_view text) {
    if (text.size() >= fileSizeLimit()) return false;
    const size_t start = output.size();
    output += '"';
    for (unsigned char ch : text) {
        if (ch == '"') {
            output += quoteEscape;
        } else if (isControl(ch)) {
            output += controlEscape;
            output += static_cast<char>('@' + ch);
        } else {
            output += static_cast<char>(ch);
        }
        if (output.size() > fileSizeLimit()) return false;
    }
    output += '"';
    // These escape spellings are reserved by YAYA. Reject text that its reader would change.
    const auto decoded = unquote(std::string_view(output).substr(start));
    return decoded && *decoded == text;
}

std::string fixedDouble(double number) {
    if (std::isnan(number)) return "nan";
    if (!std::isfinite(number)) return number < 0 ? "-inf" : "inf";

    std::ostringstream stream;
    stream.imbue(std::locale::classic());
    stream << std::setprecision(15) << number;
    auto mantissa = stream.str();
    if (parseFiniteDouble(mantissa) != number) {
        stream.str("");
        stream << std::setprecision(17) << number;
        mantissa = stream.str();
    }
    // Older YAYA readers require a decimal point and do not recognize exponent notation.
    const size_t exponentStart = mantissa.find('e');
    if (exponentStart == std::string::npos) {
        if (mantissa.find('.') == std::string::npos) mantissa += ".0";
        return mantissa;
    }
    const int exponent = std::stoi(mantissa.substr(exponentStart + 1));
    mantissa.resize(exponentStart);
    std::string output;
    if (mantissa.front() == '-') {
        output += '-';
        mantissa.erase(0, 1);
    }
    size_t dot = mantissa.find('.');
    if (dot == std::string::npos) dot = mantissa.size();
    else mantissa.erase(dot, 1);
    const int point = static_cast<int>(dot) + exponent;
    if (point <= 0) {
        output += "0.";
        output.append(static_cast<size_t>(-point), '0');
        output += mantissa;
    } else if (static_cast<size_t>(point) >= mantissa.size()) {
        output += mantissa;
        output.append(static_cast<size_t>(point) - mantissa.size(), '0');
        output += ".0";
    } else {
        mantissa.insert(static_cast<size_t>(point), 1, '.');
        output += mantissa;
    }
    return output;
}

bool appendValue(std::string& output, const Value& value, bool nested, size_t depth) {
    switch (value.getType()) {
        case Value::Type::Void:
            output += "IVOID";
            break;
        case Value::Type::String:
            return appendQuoted(output, value.asString());
        case Value::Type::Integer:
            output += std::to_string(value.asInt64());
            break;
        case Value::Type::Real:
            output += fixedDouble(value.asReal());
            break;
        case Value::Type::Array: {
            const auto& items = value.asArray();
            if (depth > maxDepth || items.size() > fieldCountLimit()) return false;
            if (nested) output += "IARRAY{";
            if (items.empty()) output += "IARRAY";
            for (size_t i = 0; i < items.size(); ++i) {
                if (i != 0) output += ':';
                if (!appendValue(output, items[i], true, depth + 1)) return false;
            }
            if (items.size() <= 1) output += ":IARRAY";
            if (nested) output += '}';
            break;
        }
        case Value::Type::Dictionary: {
            const auto& items = value.asDict();
            if (depth > maxDepth || items.size() > fieldCountLimit()) return false;
            if (nested) output += "IHASH{";
            if (items.empty()) output += "IHASH=IHASH";
            for (auto item = items.begin(); item != items.end(); ++item) {
                if (item != items.begin()) output += ':';
                if (!appendQuoted(output, item->first)) return false;
                output += '=';
                if (!appendValue(output, item->second, true, depth + 1)) return false;
            }
            if (items.size() <= 1) output += ":IHASH=IHASH";
            if (nested) output += '}';
            break;
        }
    }
    return output.size() <= fileSizeLimit();
}

} // namespace

std::optional<OfficialSavedVariables> decodeOfficialVariables(
    std::string_view bytes, bool encoded, std::string_view fallbackCharset) {
    if (bytes.empty() || bytes.size() > maxFileSize) return std::nullopt;
    std::string decoded;
    if (encoded) {
        decoded = bytes;
        transformBytes(decoded, false);
        bytes = decoded;
    }
    const bool utf8BOM = hasPrefix(bytes, "\xef\xbb\xbf");
    if (utf8BOM) bytes.remove_prefix(3);
    if (bytes.empty()) return std::nullopt;

    auto charset = utf8BOM ? std::optional<Charset>(Charset::UTF8)
        : parseCharset(fallbackCharset.empty() ? "CP932" : fallbackCharset);
    const bool header = hasPrefix(bytes, charsetHeader);
    if (header) {
        const auto newline = bytes.find('\n');
        auto label = bytes.substr(charsetHeader.size(), newline - charsetHeader.size());
        if (!label.empty() && label.back() == '\r') label.remove_suffix(1);
        if (trim(label).empty()) return std::nullopt;
        charset = parseCharset(label);
        if (utf8BOM && charset != Charset::UTF8) return std::nullopt;
        bytes = newline == std::string_view::npos ? std::string_view{} : bytes.substr(newline + 1);
    }
    if (!charset || bytes.find('\0') != std::string_view::npos) return std::nullopt;
    const auto text = convertCharset(bytes, *charset == Charset::UTF8 ? "UTF-8" : "CP932", "UTF-8");
    if (!text) return std::nullopt;

    OfficialSavedVariables values;
    std::string_view rows(*text);
    while (!rows.empty()) {
        const auto newline = rows.find('\n');
        auto row = rows.substr(0, newline);
        rows = newline == std::string_view::npos ? std::string_view{} : rows.substr(newline + 1);
        if (!row.empty() && row.back() == '\r') row.remove_suffix(1);
        if (!row.empty() && !decodeRecord(row, values)) return std::nullopt;
    }
    if (!header && values.empty()) return std::nullopt;
    return values;
}

std::optional<std::string> encodeOfficialVariables(
    const OfficialSavedVariables& values, bool encoded, std::string_view charsetName) {
    const auto charset = parseCharset(charsetName);
    if (!charset || values.size() > maxFieldCount) return std::nullopt;

    std::string text(charsetHeader);
    text += *charset == Charset::UTF8 ? "UTF-8\n" : "Shift_JIS\n";
    for (const auto& [name, entry] : values) {
        // The official writer skips erased/VOID variables at the top level.
        if (entry.value.isVoid()) continue;
        if (name.size() > maxFileSize || !validName(name) || entry.delimiter.empty() ||
            entry.callbacks.size() > maxFileSize || !validCallbacks(entry.callbacks)) return std::nullopt;
        text += name;
        text += ',';
        if (!appendValue(text, entry.value, false, 1)) return std::nullopt;
        text += ',';
        if (!appendQuoted(text, entry.delimiter)) return std::nullopt;
        text += ',';
        if (entry.callbacks != "||") text += entry.callbacks;
        text += '\n';
        if (text.size() > maxFileSize) return std::nullopt;
    }
    auto bytes = convertCharset(text, "UTF-8", *charset == Charset::UTF8 ? "UTF-8" : "CP932");
    if (!bytes) return std::nullopt;
    if (*charset == Charset::CP932 && convertCharset(*bytes, "CP932", "UTF-8") != text) {
        return std::nullopt;
    }
    if (encoded) transformBytes(*bytes, true);
    return bytes;
}

std::optional<std::string> encodeOfficialValue(const Value& value) {
    RelaxedLimitScope relaxed;
    std::string output;
    if (!appendValue(output, value, false, 1)) return std::nullopt;
    return output;
}

std::optional<Value> decodeOfficialValue(std::string_view text) {
    RelaxedLimitScope relaxed;
    if (text.size() > fileSizeLimit()) return std::nullopt;
    const auto trimmed = trim(text);
    if (trimmed.empty()) return std::nullopt;
    if (trimmed == "IVOID") return Value();
    return decodeRootValue(trimmed);
}

} // namespace yaya
