#include "VM.hpp"
#include "Lexer.hpp"
#include "Parser.hpp"
#include "OfficialVariableCodec.hpp"
#include <random>
#include <stdexcept>
#include <ctime>
#include <cmath>
#include <algorithm>
#include <charconv>
#include <cctype>
#include <cstdint>
#include <limits>
#include <chrono>
#include <set>
#include <optional>
#include <cstdlib>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <string_view>
#include <thread>
#include <sys/wait.h>
#include <regex>
#include <unordered_set>
#include <unordered_map>
#include <mutex>
#include <iconv.h>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include "Digest.hpp"
#include "Base64.hpp"
#include "JsonValue.hpp"
#include <unistd.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <sys/sysctl.h>
#endif

namespace {

constexpr std::size_t fixedSaoriValueCount = 16;

std::optional<std::size_t> extendedSaoriValueIndex(std::string_view name) {
    constexpr std::string_view prefix = "valueex";
    if (name.substr(0, prefix.size()) != prefix) return std::nullopt;
    name.remove_prefix(prefix.size());
    if (name.empty() || name.front() == '0') return std::nullopt;
    std::size_t index = 0;
    const char* end = name.data() + name.size();
    const auto parsed = std::from_chars(name.data(), end, index);
    if (parsed.ec != std::errc{} || parsed.ptr != end || index < fixedSaoriValueCount) {
        return std::nullopt;
    }
    return index;
}

std::string saoriCharsetLabel(const Value& value) {
    if (value.getType() != Value::Type::Integer) return value.asString();
    switch (value.asInt64()) {
        case 0: return "Shift_JIS";
        case 1: return "UTF-8";
        case 2: return "EUC-JP";
        case 3: return "BIG-5";
        case 4: return "GB-2312";
        case 5: return "EUC-KR";
        case 6: return "ISO-2022-JP";
        case 126: return "binary";
        case 127: return "OSNative";
        default: return "";
    }
}

// yaya.txt の charset 表記ゆれを吸収する。戻り値: "UTF-8" / "CP932" / "AUTO"
// (DictionaryManager.cpp の normalizeEncodingName と同等のロジック)
std::string normalizeEncodingNameVM(std::string enc) {
    std::transform(enc.begin(), enc.end(), enc.begin(),
                   [](unsigned char c) { return std::tolower(c); });
    enc.erase(std::remove_if(enc.begin(), enc.end(),
                             [](char c) { return c == '-' || c == '_' || c == ' '; }),
              enc.end());
    if (enc == "utf8") return "UTF-8";
    if (enc == "shiftjis" || enc == "sjis" || enc == "cp932" ||
        enc == "windows31j" || enc == "ms932" || enc == "mskanji") return "CP932";
    if (enc == "big5" || enc == "cp950" || enc == "windows950" || enc == "xbig5") return "CP950";
    if (enc == "gb2312" || enc == "gbk" || enc == "cp936" || enc == "windows936" ||
        enc == "euccn" || enc == "xgbk") return "CP936";
    if (enc == "gb18030") return "GB18030";
    if (enc == "euckr" || enc == "cp949" || enc == "windows949" || enc == "uhc" ||
        enc == "ksc56011987" || enc == "ksc5601") return "CP949";
    if (enc.empty() || enc == "auto" || enc == "default") return "AUTO";
    return "AUTO";
}

// YAYA uses small integer IDs rather than Win32 code page numbers. Keep
// this table shared by GETSTRBYTES and the two conversion functions.
// See Tc608-8 manifest.h and ccct.cpp (CharsetTextToIDStrict).
struct YayaCharset {
    int id;
    const char* label;
    const char* encoding;
    std::string_view aliases;
};

constexpr YayaCharset yayaCharsets[] = {
    {0, "Shift_JIS", "CP932", "|shiftjis|sjis|xsjis|mskanji|csshiftjis|cp932|ms932|windows932|windows31j|cswindows31j|xmscp932|"},
    {1, "UTF-8", "UTF-8", "|utf8|utf8n|cp65001|csutf8|"},
    {2, "EUC_JP", "EUC-JP", "|eucjp|xeucjp|ujis|cseucpkdfmtjapanese|cp20932|cp51932|eucjpms|"},
    {3, "BIG5", "BIG5", "|big5|csbig5|cp950|ms950|windows950|"},
    {4, "GB2312", "GBK", "|gb2312|csgb2312|euccn|xeuccn|gbk|cp936|ms936|windows936|"},
    {5, "EUC_KR", "CP949", "|euckr|cseuckr|ksc5601|ksc56011987|uhc|cp949|ms949|windows949|"},
    {6, "ISO-2022-JP", "ISO-2022-JP", "|iso2022jp|jis|csiso2022jp|cp50220|cp50221|cp50222|"},
    // The emulated Japanese Windows locale uses ACP 932 for these modes.
    {126, "binary", "CP932", "|binary|"},
    {127, "default", "CP932", "||default|ansi|osnative|"}
};

const YayaCharset* findYayaCharset(const Value& value) {
    if (value.getType() == Value::Type::Integer || value.getType() == Value::Type::Real) {
        const auto id = value.asInt64();
        for (const auto& charset : yayaCharsets) {
            if (id == charset.id) return &charset;
        }
    } else if (value.getType() == Value::Type::String) {
        std::string key = "|";
        for (unsigned char c : value.asString()) {
            if (c == '-' || c == '_' || c == '.' || c == ' ' || c == '\t') continue;
            if (c >= 128 || c == '|' || key.size() > 32) return nullptr;
            key += static_cast<char>(std::tolower(c));
        }
        key += '|';
        for (const auto& charset : yayaCharsets) {
            if (charset.aliases.find(key) != std::string_view::npos) return &charset;
        }
    }
    return nullptr;
}

int encodedByteCount(const std::string& text, const char* encoding) {
    if (!encoding) return 0;
    const auto nul = text.find('\0');
    size_t left = nul == std::string::npos ? text.size() : nul;
    if (left == 0 || std::strcmp(encoding, "UTF-8") == 0) return static_cast<int>(left);
    iconv_t cd = iconv_open(encoding, "UTF-8");
    if (cd == (iconv_t)-1) return 0;
    char* in = const_cast<char*>(text.data());
    size_t count = 0;
    while (left > 0) {
        const size_t before = left;
        char buffer[256];
        size_t available = sizeof(buffer);
        char* out = buffer;
        const auto rc = iconv(cd, &in, &left, &out, &available);
        count += sizeof(buffer) - available;
        if (rc != (size_t)-1 || errno == E2BIG) {
            if (left == before) { count = 0; break; }
            continue;
        }
        if (errno != EILSEQ || left == 0) {
            count = 0;
            break;
        }
        // Like the Windows code page conversion, substitute one '?' per
        // unrepresentable Unicode scalar, then continue counting the suffix.
        ++count;
        do { ++in; --left; } while (left && (static_cast<unsigned char>(*in) & 0xc0) == 0x80);
    }
    if (count > 0) {
        // Stateful encodings, notably ISO-2022-JP, switch back to ASCII.
        char reset[16];
        char* out = reset;
        size_t available = sizeof(reset);
        if (iconv(cd, nullptr, nullptr, &out, &available) == (size_t)-1) count = 0;
        else count += sizeof(reset) - available;
    }
    iconv_close(cd);
    return static_cast<int>(count);
}

// YAYA expands the arguments after the key by one level. Keep Ourin’s
// earlier array-first form for callers which pass the array explicitly.
Value searchArrayValues(const Value::Array& parameters, bool all) {
    const auto& args = parameters.size() == 1 && parameters[0].isArray()
        ? parameters[0].asArray() : parameters;
    if (args.size() < 2) return all ? Value(Value::Array{}) : Value(-1);
    if (args.front().isArray()) {
        const auto& items = args.front().asArray();
        const auto start = all && args.size() >= 3 ? std::max(0, args[2].asInt()) : 0;
        for (size_t i = static_cast<size_t>(start); i < items.size(); ++i) {
            if (items[i] == args[1]) return Value(static_cast<int>(i));
        }
        return Value(-1);
    }
    Value::Array found;
    int index = -1;
    auto match = [&](const Value& value) {
        ++index;
        if (!(args.front() == value)) return false;
        if (all) found.emplace_back(index);
        return !all;
    };
    for (size_t i = 1; i < args.size(); ++i) {
        if (args[i].isArray()) {
            for (const auto& value : args[i].asArray()) {
                if (match(value)) return Value(index);
            }
        } else if (match(args[i])) {
            return Value(index);
        }
    }
    return all ? Value(std::move(found)) : Value(-1);
}

// iconv による汎用エンコーディング変換 (from -> to)。失敗時は false。
bool convertEncodingVM(const std::string& input, const char* fromCode, const char* toCode, std::string& output) {
    iconv_t cd = iconv_open(toCode, fromCode);
    if (cd == (iconv_t)-1) {
        return false;
    }
    std::string result;
    result.reserve(input.size() * 2 + 16);
    std::vector<char> buf(65536);
    char* inPtr = const_cast<char*>(input.data());
    size_t inLeft = input.size();
    bool ok = true;
    while (inLeft > 0) {
        char* outPtr = buf.data();
        size_t outLeft = buf.size();
        size_t rc = iconv(cd, &inPtr, &inLeft, &outPtr, &outLeft);
        result.append(buf.data(), buf.size() - outLeft);
        if (rc == (size_t)-1) {
            if (errno == E2BIG) continue; // 出力バッファ満杯 → 続行
            ok = false;
            break;
        }
    }
    iconv_close(cd);
    if (ok) output = std::move(result);
    return ok;
}

// GETMEMINFO と同じ5要素を、ホストOSの実メモリ統計から作る。
// Windows の MEMORYSTATUSEX に対応する値: load, totalPhys, availPhys,
// totalVirtual, availVirtual（バイト単位、loadのみ百分率）。
std::vector<std::int64_t> currentMemoryInfo() {
    std::uint64_t totalPhys = 0;
    std::uint64_t availPhys = 0;
    std::uint64_t totalSwap = 0;
    std::uint64_t availSwap = 0;

#if defined(__APPLE__)
    std::uint64_t hardwareMemory = 0;
    size_t hardwareMemorySize = sizeof(hardwareMemory);
    if (sysctlbyname("hw.memsize", &hardwareMemory, &hardwareMemorySize, nullptr, 0) == 0) {
        totalPhys = hardwareMemory;
    }

    vm_size_t pageSize = 0;
    vm_statistics64_data_t vmStats{};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS &&
        host_statistics64(mach_host_self(), HOST_VM_INFO64,
                          reinterpret_cast<host_info64_t>(&vmStats), &count) == KERN_SUCCESS) {
        const std::uint64_t availablePages =
            static_cast<std::uint64_t>(vmStats.free_count) +
            static_cast<std::uint64_t>(vmStats.inactive_count) +
            static_cast<std::uint64_t>(vmStats.speculative_count);
        availPhys = availablePages * static_cast<std::uint64_t>(pageSize);
    }

    struct xsw_usage swapUsage{};
    size_t swapUsageSize = sizeof(swapUsage);
    if (sysctlbyname("vm.swapusage", &swapUsage, &swapUsageSize, nullptr, 0) == 0) {
        totalSwap = static_cast<std::uint64_t>(swapUsage.xsu_total);
        availSwap = static_cast<std::uint64_t>(swapUsage.xsu_avail);
    }
#else
    const long pageSize = sysconf(_SC_PAGESIZE);
    const long totalPages = sysconf(_SC_PHYS_PAGES);
    const long availablePages = sysconf(_SC_AVPHYS_PAGES);
    if (pageSize > 0 && totalPages > 0) {
        totalPhys = static_cast<std::uint64_t>(pageSize) * static_cast<std::uint64_t>(totalPages);
    }
    if (pageSize > 0 && availablePages > 0) {
        availPhys = static_cast<std::uint64_t>(pageSize) * static_cast<std::uint64_t>(availablePages);
    }
#endif

    // 実行環境や権限で統計の一部が取れない場合も、totalから導ける範囲は返す。
    if (totalPhys == 0) {
        totalPhys = availPhys;
    }
    availPhys = std::min(availPhys, totalPhys);
    const std::uint64_t usedPhys = totalPhys > availPhys ? totalPhys - availPhys : 0;
    const std::uint64_t load = totalPhys == 0 ? 0 : (usedPhys * 100) / totalPhys;
    const std::uint64_t totalVirtual = totalPhys + totalSwap;
    const std::uint64_t availVirtual = availPhys + availSwap;

    return {
        static_cast<std::int64_t>(std::min<std::uint64_t>(load, 100)),
        static_cast<std::int64_t>(totalPhys),
        static_cast<std::int64_t>(availPhys),
        static_cast<std::int64_t>(totalVirtual),
        static_cast<std::int64_t>(std::min(availVirtual, totalVirtual))
    };
}

// UTF-8 バイト列をコードポイント配列にデコードする。
// 不正なバイトは置換せず、そのまま 1 バイト = 1 コードポイントとして扱い、
// 元の文字列を壊さない（往復で同一バイト列に戻せる範囲を優先）。
std::vector<uint32_t> decodeUtf8(const std::string& s) {
    std::vector<uint32_t> out;
    size_t i = 0;
    const size_t n = s.size();
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        uint32_t cp;
        size_t len;
        if (c < 0x80) { cp = c; len = 1; }
        else if ((c & 0xE0) == 0xC0) { cp = c & 0x1F; len = 2; }
        else if ((c & 0xF0) == 0xE0) { cp = c & 0x0F; len = 3; }
        else if ((c & 0xF8) == 0xF0) { cp = c & 0x07; len = 4; }
        else { out.push_back(c); i++; continue; } // 不正な先頭バイト
        if (i + len > n) { out.push_back(c); i++; continue; } // 途中で切れている
        bool valid = true;
        for (size_t k = 1; k < len; k++) {
            unsigned char cc = static_cast<unsigned char>(s[i + k]);
            if ((cc & 0xC0) != 0x80) { valid = false; break; }
            cp = (cp << 6) | (cc & 0x3F);
        }
        if (!valid) { out.push_back(c); i++; continue; }
        out.push_back(cp);
        i += len;
    }
    return out;
}

// 単一コードポイントを UTF-8 バイト列に追記する。
void appendUtf8(std::string& out, uint32_t cp) {
    if (cp < 0x80) {
        out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
        out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

// Windows YAYA uses page 50222 for JIS. SO and SI surround a run of
// halfwidth kana and leave the surrounding ISO-2022-JP state unchanged.
int yayaByteCount(const std::string& text, const YayaCharset& charset) {
    if (charset.id != 6 || text.find('\xef') == std::string::npos) {
        return encodedByteCount(text, charset.encoding);
    }
    std::string unshifted;
    unshifted.reserve(text.size());
    bool shifted = false;
    int extra = 0;
    for (const auto cp : decodeUtf8(text)) {
        if (cp == 0) break;
        if (cp >= 0xff61 && cp <= 0xff9f) {
            extra += shifted ? 1 : 3;
            shifted = true;
        } else {
            appendUtf8(unshifted, cp);
            shifted = false;
        }
    }
    return extra + encodedByteCount(unshifted, charset.encoding);
}

// 全角英数字・記号・空白を半角へ変換する（ZEN2HAN）。
// 対象: 全角 ASCII 変種 U+FF01..U+FF5E と全角スペース U+3000。
// それ以外のコードポイント（漢字・かな等）はそのまま保持する。
std::string convertZenToHan(const std::string& s) {
    std::vector<uint32_t> cps = decodeUtf8(s);
    std::string out;
    out.reserve(s.size());
    for (uint32_t cp : cps) {
        if (cp >= 0xFF01 && cp <= 0xFF5E) {
            cp -= 0xFEE0; // 全角 ASCII -> 半角 ASCII
        } else if (cp == 0x3000) {
            cp = 0x0020; // 全角スペース -> 半角スペース
        }
        appendUtf8(out, cp);
    }
    return out;
}

// 半角英数字・記号・空白を全角へ変換する（HAN2ZEN）。
// 対象: 半角 ASCII U+0021..U+007E と半角スペース U+0020。
std::string convertHanToZen(const std::string& s) {
    std::vector<uint32_t> cps = decodeUtf8(s);
    std::string out;
    out.reserve(s.size() * 2);
    for (uint32_t cp : cps) {
        if (cp >= 0x0021 && cp <= 0x007E) {
            cp += 0xFEE0; // 半角 ASCII -> 全角 ASCII
        } else if (cp == 0x0020) {
            cp = 0x3000; // 半角スペース -> 全角スペース
        }
        appendUtf8(out, cp);
    }
    return out;
}

// UTF-8 文字数（コードポイント数）を返す。
size_t utf8Length(const std::string& s) {
    return decodeUtf8(s).size();
}

// バイト位置 → 文字位置。YAYA の位置・長さは文字単位なので、std::string::find や
// std::regex が返すバイト位置を辞書へ返す前に変換する。
size_t utf8CharIndexFromByte(const std::string& s, size_t bytePos) {
    if (bytePos > s.size()) bytePos = s.size();
    size_t chars = 0;
    for (size_t i = 0; i < bytePos; ++i) {
        if ((static_cast<unsigned char>(s[i]) & 0xC0) != 0x80) ++chars;
    }
    return chars;
}

// 文字位置 → バイト位置。文字数を超える位置は文字列末尾のバイト位置を返す。
size_t utf8ByteIndexFromChar(const std::string& s, size_t charPos) {
    size_t chars = 0;
    for (size_t i = 0; i < s.size(); ++i) {
        if ((static_cast<unsigned char>(s[i]) & 0xC0) != 0x80) {
            if (chars == charPos) return i;
            ++chars;
        }
    }
    return s.size();
}

// コードポイント列を [start, start+count) で切り出して UTF-8 文字列に再構築する。
// start/count は文字（コードポイント）単位。範囲はクランプする。
std::string utf8Slice(const std::vector<uint32_t>& cps, size_t start, size_t count) {
    std::string out;
    size_t n = cps.size();
    if (start > n) start = n;
    size_t end = start + count;
    if (end > n || count > n) end = n; // オーバーフロー対策込み
    for (size_t i = start; i < end; i++) appendUtf8(out, cps[i]);
    return out;
}

// YAYA 範囲左辺値代入の配列実装。arr[start, end] は両端を含む閉区間。
//  - RHS が配列: 閉区間 [start, end] を RHS の要素で置換する（splice）。空配列なら区間を削除する。
//  - RHS がスカラー: 区間の先頭要素がその値になり、残りの区間要素は削除される。
// start が配列サイズを超える場合は必要に応じてパディング/追記する（arraySet と同じ伸長挙動）。
static void rangeAssignArray(Value& arr, int start, int end, const Value& rhs) {
    std::vector<Value>& a = arr.asArrayMutable();
    if (start < 0) start = 0;
    if (end < 0) return;
    if (end < start) std::swap(start, end);
    const int n = static_cast<int>(a.size());

    if (rhs.getType() == Value::Type::Array) {
        const auto& rep = rhs.asArray();
        if (start >= n) {
            a.resize(static_cast<size_t>(start));
            a.insert(a.end(), rep.begin(), rep.end());
        } else if (end >= n) {
            a.erase(a.begin() + start, a.end());
            a.insert(a.end(), rep.begin(), rep.end());
        } else {
            a.erase(a.begin() + start, a.begin() + end + 1);
            a.insert(a.begin() + start, rep.begin(), rep.end());
        }
    } else {
        if (start >= n) {
            a.resize(static_cast<size_t>(start + 1));
            a[start] = rhs;
        } else if (end >= n) {
            a.erase(a.begin() + start, a.end());
            a.push_back(rhs);
        } else {
            a.erase(a.begin() + start + 1, a.begin() + end + 1);
            a[start] = rhs;
        }
    }
}

// YAYA 範囲 `,=` の配列実装。閉区間 [start, end] の現在要素に RHS を連結し、
// その結果を区間に書き戻す（単一要素 `,=` が「現在値 + RHS」を代入するのと同様の拡張）。
static void rangeConcatAssignArray(Value& arr, int start, int end, const Value& rhs) {
    std::vector<Value>& a = arr.asArrayMutable();
    if (start < 0) start = 0;
    if (end < 0) return;
    if (end < start) std::swap(start, end);
    const int n = static_cast<int>(a.size());

    std::vector<Value> sub;
    for (int i = start; i <= end && i < n; i++) sub.push_back(a[i]);
    if (rhs.getType() == Value::Type::Array) {
        const auto& r = rhs.asArray();
        sub.insert(sub.end(), r.begin(), r.end());
    } else {
        sub.push_back(rhs);
    }

    if (start >= n) {
        a.resize(static_cast<size_t>(start));
        a.insert(a.end(), sub.begin(), sub.end());
    } else if (end >= n) {
        a.erase(a.begin() + start, a.end());
        a.insert(a.end(), sub.begin(), sub.end());
    } else {
        a.erase(a.begin() + start, a.begin() + end + 1);
        a.insert(a.begin() + start, sub.begin(), sub.end());
    }
}

// printf 風の書式整形。サポートする変換: d i u s f g e x X o c %。
// フラグ/幅/精度（例: %05d, %-10s, %.2f, %+d）を許容し、各指定子に対して
// 次の引数を消費する。整数系は asInt、f/g/e は asReal、s は asString で型変換する。
std::string formatPrintf(const std::string& format, const std::vector<Value>& args, size_t argStart) {
    std::string result;
    size_t argIndex = argStart;
    size_t i = 0;
    const size_t n = format.size();
    while (i < n) {
        char c = format[i];
        if (c != '%') { result += c; i++; continue; }
        // '%' の解析開始
        size_t specStart = i;
        i++; // skip '%'
        if (i < n && format[i] == '%') { result += '%'; i++; continue; }
        // フラグ・幅・精度・変換文字を含む書式指定子を抽出する
        std::string spec = "%";
        // フラグ
        while (i < n && (format[i] == '-' || format[i] == '+' || format[i] == ' ' ||
                         format[i] == '#' || format[i] == '0')) {
            spec += format[i]; i++;
        }
        // 幅
        while (i < n && std::isdigit(static_cast<unsigned char>(format[i]))) { spec += format[i]; i++; }
        // 精度
        if (i < n && format[i] == '.') {
            spec += format[i]; i++;
            while (i < n && std::isdigit(static_cast<unsigned char>(format[i]))) { spec += format[i]; i++; }
        }
        if (i >= n) { result += format.substr(specStart); break; } // 不完全 -> そのまま出力
        char conv = format[i];
        i++;
        const Value* arg = (argIndex < args.size()) ? &args[argIndex] : nullptr;
        char buf[256];
        switch (conv) {
            case 'd': case 'i': {
                spec += "lld";
                long long v = arg ? static_cast<long long>(arg->asInt()) : 0;
                std::snprintf(buf, sizeof(buf), spec.c_str(), v);
                result += buf; argIndex++;
                break;
            }
            case 'u': case 'x': case 'X': case 'o': {
                spec += "ll"; spec += conv;
                unsigned long long v = arg ? static_cast<unsigned long long>(static_cast<long long>(arg->asInt())) : 0;
                std::snprintf(buf, sizeof(buf), spec.c_str(), v);
                result += buf; argIndex++;
                break;
            }
            case 'f': case 'g': case 'e': case 'E': case 'G': case 'F': {
                spec += conv;
                double v = arg ? arg->asReal() : 0.0;
                std::snprintf(buf, sizeof(buf), spec.c_str(), v);
                result += buf; argIndex++;
                break;
            }
            case 'c': {
                spec += 'c';
                int v = arg ? arg->asInt() : 0;
                std::snprintf(buf, sizeof(buf), spec.c_str(), v);
                result += buf; argIndex++;
                break;
            }
            case 's': {
                spec += 's';
                std::string sv = arg ? arg->asString() : std::string();
                int needed = std::snprintf(nullptr, 0, spec.c_str(), sv.c_str());
                if (needed < 0) { result += sv; }
                else {
                    std::vector<char> dyn(static_cast<size_t>(needed) + 1);
                    std::snprintf(dyn.data(), dyn.size(), spec.c_str(), sv.c_str());
                    result += dyn.data();
                }
                argIndex++;
                break;
            }
            default:
                // 未知の変換 -> 指定子をそのまま出力する
                result += format.substr(specStart, i - specStart);
                break;
        }
    }
    return result;
}

// STRFORM uses one argument per dollar-delimited part and preserves parts without arguments.
// The upstream buffer holds 1023 characters plus a terminator per conversion.
std::string formatStrform(const std::string& format, const std::vector<Value>& args) {
    constexpr size_t outputLimit = 1023;
    constexpr size_t fieldLimit = outputLimit * 4 + 4;
    size_t dollar = format.find('$');
    std::string result = format.substr(0, dollar);
    for (size_t argIndex = 1; dollar != std::string::npos && argIndex < args.size(); ++argIndex) {
        const size_t next = format.find('$', dollar + 1);
        std::string_view part(format.data() + dollar + 1,
            std::min(next, format.size()) - dollar - 1);
        auto takeLength = [&part, fieldLimit]() {
            size_t length = 0;
            while (!part.empty() && part.front() >= '0' && part.front() <= '9') {
                length = std::min(fieldLimit, length * 10 + (part.front() - '0'));
                part.remove_prefix(1);
            }
            return length;
        };

        std::string spec("%");
        const bool leftAligned = !part.empty() && part.front() == '-';
        if (!part.empty() && std::string_view("-+0 #").find(part.front()) != std::string_view::npos) {
            spec += part.front();
            part.remove_prefix(1);
        }
        if (!part.empty() && part.front() == '0') spec += '0';
        const auto width = takeLength();
        if (width != 0) spec += std::to_string(width);
        size_t precision = fieldLimit;
        if (!part.empty() && part.front() == '.') {
            part.remove_prefix(1);
            precision = takeLength();
            spec += '.' + std::to_string(precision);
        }
        if (!part.empty() && std::string_view("hlL").find(part.front()) != std::string_view::npos) {
            part.remove_prefix(1);
        }
        if (part.substr(0, 3) == "I64") part.remove_prefix(3);

        const char conversion = part.empty() ? '\0' : part.front();
        const auto& arg = args[argIndex];
        char buffer[outputLimit + 1]{};
        switch (conversion) {
        case 'd': case 'i':
            std::snprintf(buffer, sizeof(buffer), (spec + "lld").c_str(),
                          static_cast<long long>(arg.asInt64()));
            break;
        case 'u': case 'o': case 'x': case 'X':
            std::snprintf(buffer, sizeof(buffer), (spec + "ll" + conversion).c_str(),
                          static_cast<unsigned long long>(arg.asInt64()));
            break;
        case 'e': case 'E': case 'f': case 'g': case 'G':
            std::snprintf(buffer, sizeof(buffer), (spec + conversion).c_str(), arg.asReal());
            break;
        case 'c': case 'C': case 's': case 'S': {
            std::string text;
            if (conversion == 's' || conversion == 'S') {
                text = arg.asString();
                text.resize(utf8ByteIndexFromChar(text, precision));
            } else {
                const auto code = arg.asInt64();
                if (code > 0 && code <= 0x10ffff && (code < 0xd800 || code > 0xdfff)) {
                    appendUtf8(text, static_cast<uint32_t>(code));
                }
            }
            const size_t length = utf8CharIndexFromByte(text, text.size());
            const size_t padding = width > length ? width - length : 0;
            if (!leftAligned) result.append(std::min(padding, outputLimit), ' ');
            const size_t remaining = leftAligned ? outputLimit : outputLimit - std::min(padding, outputLimit);
            result.append(text, 0, utf8ByteIndexFromChar(text, remaining));
            if (leftAligned) result.append(std::min(padding, outputLimit - std::min(length, outputLimit)), ' ');
            break;
        }
        case 'n': case 'p':
            break;
        default:
            result.append(part);
            dollar = next;
            continue;
        }
        result += buffer;
        part.remove_prefix(1);
        result.append(part);
        dollar = next;
    }
    if (dollar != std::string::npos) result.append(format, dollar, std::string::npos);
    return result;
}

// YAYA の文字列疑似配列（text[index, delimiter]）を分解する。
// 区切り文字は正規表現ではなくリテラル文字列で、空要素も保持する。
// 空文字列の delimiter は SETDELIM() の既定区切りへ解決してから呼び出す。
static std::vector<std::string> splitPseudoArray(const std::string& text,
                                                  const std::string& delimiter) {
    if (text.empty()) return {};

    std::vector<std::string> parts;
    if (delimiter.empty()) {
        // 念のため無限ループを避ける。通常は呼び出し側で既定区切りへ解決する。
        for (unsigned char c : text) parts.emplace_back(1, static_cast<char>(c));
        return parts;
    }

    size_t start = 0;
    while (true) {
        const size_t separator = text.find(delimiter, start);
        if (separator == std::string::npos) {
            parts.push_back(text.substr(start));
            break;
        }
        parts.push_back(text.substr(start, separator - start));
        start = separator + delimiter.size();
    }
    return parts;
}

static Value pseudoArrayElement(const std::string& text, const std::string& delimiter, int64_t index) {
    if (index < 0 || text.empty() || delimiter.empty()) return Value();
    size_t start = 0;
    while (index-- > 0) {
        const auto found = text.find(delimiter, start);
        if (found == std::string::npos) return Value();
        start = found + delimiter.size();
    }
    return Value(text.substr(start, text.find(delimiter, start) - start));
}

static std::optional<Value> replacePseudoArrayElement(const std::string& text, const std::string& delimiter,
                                                      int64_t index, const Value& replacement) {
    if (delimiter.empty()) return std::nullopt;
    auto parts = splitPseudoArray(text, delimiter);
    const size_t position = index < 0 ? parts.size() : static_cast<size_t>(index);
    // Bound the bytes added by padding before allocating output.
    constexpr size_t maxPadding = 16 * 1024 * 1024;
    if (position > parts.size() && position - parts.size() > maxPadding / delimiter.size()) return std::nullopt;
    std::string result;
    bool first = true;
    auto append = [&](std::string_view part) {
        if (!first) result += delimiter;
        first = false;
        result += part;
    };
    for (size_t i = 0; i < position; ++i) {
        append(i < parts.size() ? std::string_view(parts[i]) : std::string_view());
    }
    if (replacement.getType() == Value::Type::Array) {
        for (const auto& part : replacement.asArray()) append(part.asString());
    } else {
        append(replacement.asString());
    }
    for (size_t i = position + 1; i < parts.size(); ++i) append(parts[i]);
    return Value(result);
}

} // namespace

VM::VM() {
    registerBuiltins();
}

int VM::beginSource(const std::string& sourceName) {
    currentSourceId_ = nextSourceId_++;
    if (!sourceName.empty()) {
        sourceNames_[currentSourceId_] = sourceName;
    }
    return currentSourceId_;
}

void VM::registerFunction(const std::string& name, std::shared_ptr<AST::FunctionNode> func) {
    FunctionDecl decl;
    decl.node = func;
    decl.sourceId = currentSourceId_;
    decl.declarationOrder = nextDeclarationOrder_++;
    // functionType modifiers are encoded in node->functionType; pull attributes out.
    const std::string& ft = func ? func->functionType : "";
    decl.nonoverload = (ft.find("nonoverload") != std::string::npos);
    decl.isWhen = (ft.find("when") != std::string::npos);
    // nonoverload semantics: a name declared nonoverload (now or previously) does
    // NOT accumulate — redefinition replaces. We keep all declarations in the
    // vector (so dicUnload can still retract by source), and the dispatcher picks
    // the last registered enabled declaration. Here we only need to drop earlier
    // declarations of the same name once the name has entered nonoverload mode.
    auto& vec = functions_[name];
    bool nameIsNonoverload = decl.nonoverload;
    for (const auto& d : vec) if (d.nonoverload) { nameIsNonoverload = true; break; }
    if (nameIsNonoverload) {
        vec.clear();
    }
    vec.push_back(std::move(decl));
    ++functionsGen_;
}

void VM::unloadSource(int sourceId) {
    if (sourceId <= 0) return;
    ++functionsGen_;
    for (auto& kv : functions_) {
        auto& vec = kv.second;
        vec.erase(std::remove_if(vec.begin(), vec.end(),
                                 [sourceId](const FunctionDecl& d) { return d.sourceId == sourceId; }),
                  vec.end());
    }
    // Drop empty entries so hasFunction/ISFUNC behave correctly.
    for (auto it = functions_.begin(); it != functions_.end(); ) {
        if (it->second.empty()) it = functions_.erase(it);
        else ++it;
    }
    sourceNames_.erase(sourceId);
}

int VM::findSource(const std::string& sourceName) const {
    if (sourceName.empty()) return -1;
    // Compare by basename so callers can pass "foo.dic" without a full path.
    auto basename = [](const std::string& p) -> std::string {
        auto pos = p.find_last_of("/\\");
        return (pos == std::string::npos) ? p : p.substr(pos + 1);
    };
    std::string want = basename(sourceName);
    for (const auto& kv : sourceNames_) {
        if (basename(kv.second) == want) return kv.first;
    }
    return -1;
}

bool VM::undefFunction(const std::string& name) {
    auto it = functions_.find(name);
    if (it == functions_.end()) return false;
    bool any = false;
    for (auto& d : it->second) {
        if (d.enabled) { d.enabled = false; any = true; }
    }
    ++functionsGen_;
    return any;
}

bool VM::funcDeclRead(const std::string& name, std::string& out) const {
    auto it = functions_.find(name);
    if (it == functions_.end() || it->second.empty()) return false;
    const auto& decl = it->second.front();
    out = decl.node ? decl.node->functionType : "";
    return true;
}

bool VM::funcDeclWrite(const std::string& name, const std::string& decl) {
    auto it = functions_.find(name);
    if (it == functions_.end() || it->second.empty()) return false;
    if (it->second.front().node) {
        it->second.front().node->functionType = decl;
        it->second.front().node->typeFlags = -1;
    }
    ++functionsGen_;
    // re-derive attribute flags
    it->second.front().nonoverload = (decl.find("nonoverload") != std::string::npos);
    it->second.front().isWhen = (decl.find("when") != std::string::npos);
    return true;
}

bool VM::funcDeclErase(const std::string& name) {
    auto it = functions_.find(name);
    if (it == functions_.end()) return false;
    functions_.erase(it);
    ++functionsGen_;
    return true;
}

// ===== 実行系コア =====
//
// 構文木を直接たどって評価する。評価のたびに名前で検索し直さないよう、演算子・
// 変数の格納場所・呼び出し先を構文木のキャッシュ欄へ覚えさせる。代入と添字は
// 変数の格納場所を直接書き換える（値全体のコピーを作らない）。

namespace {

enum CallKind : int {
    CK_Normal = 0,
    CK_ArrayLiteral,
    CK_BlockLiteral,
    CK_ArrayConcatAssign,
    CK_Range,
    CK_Index,
    CK_PostInc,
    CK_PostDec,
    CK_PreInc,
    CK_PreDec,
    CK_RangeAssign,
    CK_RangeConcatAssign,
    CK_Assign,
    CK_PlusAssign,
    CK_MinusAssign,
    CK_StarAssign,
    CK_SlashAssign,
    CK_PercentAssign,
    CK_ConcatAssign,
    CK_ESwap,
    CK_SetDelim,
    CK_GetDelim,
    CK_ArraySize,
    CK_Any
};

enum BinOp : int {
    B_Add = 0, B_Sub, B_Mul, B_Div, B_Mod,
    B_Eq, B_Ne, B_Lt, B_Gt, B_Le, B_Ge,
    B_And, B_Or, B_BitAnd, B_In, B_Unknown
};

enum UnOp : int { U_Not = 0, U_Neg, U_Ref, U_Unknown };

int classifyCall(const std::string& name) {
    static const std::unordered_map<std::string, int> kinds = {
        {"__array_literal__", CK_ArrayLiteral},
        {"__block_literal__", CK_BlockLiteral},
        {"__array_concat_assign__", CK_ArrayConcatAssign},
        {"__range__", CK_Range},
        {"__index__", CK_Index},
        {"__postinc__", CK_PostInc},
        {"__postdec__", CK_PostDec},
        {"__preinc__", CK_PreInc},
        {"__predec__", CK_PreDec},
        {"__range_assign__", CK_RangeAssign},
        {"__range_concat_assign__", CK_RangeConcatAssign},
        {"__assign__", CK_Assign},
        {"__plus_assign__", CK_PlusAssign},
        {"__minus_assign__", CK_MinusAssign},
        {"__star_assign__", CK_StarAssign},
        {"__slash_assign__", CK_SlashAssign},
        {"__percent_assign__", CK_PercentAssign},
        {"__concat_assign__", CK_ConcatAssign},
        {"E.Swap", CK_ESwap},
        {"SETDELIM", CK_SetDelim},
        {"GETDELIM", CK_GetDelim},
        {"ARRAYSIZE", CK_ArraySize},
        {"ANY", CK_Any},
    };
    const auto found = kinds.find(name);
    return found == kinds.end() ? CK_Normal : found->second;
}

int classifyBinOp(const std::string& op) {
    static const std::unordered_map<std::string, int> ops = {
        {"+", B_Add}, {"-", B_Sub}, {"*", B_Mul}, {"/", B_Div}, {"%", B_Mod},
        {"==", B_Eq}, {"!=", B_Ne}, {"<", B_Lt}, {">", B_Gt}, {"<=", B_Le}, {">=", B_Ge},
        {"&&", B_And}, {"||", B_Or}, {"&", B_BitAnd}, {"_in_", B_In},
    };
    const auto found = ops.find(op);
    return found == ops.end() ? B_Unknown : found->second;
}

int classifyUnOp(const std::string& op) {
    if (op == "!") return U_Not;
    if (op == "-") return U_Neg;
    if (op == "&") return U_Ref;
    return U_Unknown;
}

inline int callKindOf(const AST::CallNode* call) {
    if (call->cache.kind < 0) call->cache.kind = classifyCall(call->functionName);
    return call->cache.kind;
}

inline bool isAssignFamily(int kind) {
    return kind == CK_ArrayConcatAssign || (kind >= CK_PostInc && kind <= CK_ConcatAssign);
}

// These AST calls mutate a variable and are statement-like in YAYA. Their
// return value is useful when nested inside an expression, but must not become
// an output candidate when the call is a standalone statement.
bool isOutputSuppressed(const AST::Node* node) {
    if (!node) return true;
    if (node->type == AST::NodeType::Assignment ||
        node->type == AST::NodeType::Void ||
        node->type == AST::NodeType::Combine) {
        return true;
    }
    if (node->type != AST::NodeType::Call) return false;
    const auto* call = static_cast<const AST::CallNode*>(node);
    if (call->cache.suppressOutput >= 0) return call->cache.suppressOutput != 0;

    bool suppressed = isAssignFamily(callKindOf(call));
    if (!suppressed) {
        // Built-ins that perform an operation as a statement must not leak their
        // status/handle value into the function's talk candidates.  The value is
        // still available when the call is nested or assigned to a variable.
        static const std::unordered_set<std::string> statementOnlyBuiltins = {
            "APPEND_RUNTIME_DIC",
            "CLEARERRORLOG", "DICLOAD", "DICUNLOAD",
            "ERASEVAR", "EXECUTE", "EXECUTE_WAIT",
            "FCLOSE", "FCOPY", "FDEL", "FOPEN", "FRENAME",
            "FSEEK", "FWRITE", "FWRITE2", "FWRITEBIN", "FWRITEDECODE", "FWRITEJSON",
            "FUNCDECL_ERASE", "FUNCDECL_WRITE",
            "LETTONAME", "LOADLIB", "LOGGING", "MKDIR", "RMDIR",
            "REGISTERTEMPVAR", "RESTOREVAR", "SAVEVAR", "SETDELIM",
            "SETGLOBALDEFINE", "SETLASTERROR", "SETSETTING", "SETTAMAHWND",
            "SLEEP", "SRAND", "UNDEFFUNC", "UNDEFGLOBALDEFINE",
            "UNLOADLIB", "UNREGISTERTEMPVAR"
        };
        suppressed = statementOnlyBuiltins.count(call->functionName) != 0;
    }
    call->cache.suppressOutput = suppressed ? 1 : 0;
    return suppressed;
}

const Value& voidValue() {
    static const Value kVoid;
    return kVoid;
}

const int kArgvId = yaya_names::intern("_argv");
const int kArgcId = yaya_names::intern("_argc");

// 構造上、副作用のない整数式になりうるか（実際の型は評価時に確かめる）。
bool structurallyPure(const AST::Node* node, int depth = 0) {
    if (!node || depth > 24) return false;
    switch (node->type) {
        case AST::NodeType::Literal:
            return !static_cast<const AST::LiteralNode*>(node)->isString;
        case AST::NodeType::Variable:
            return true;
        case AST::NodeType::ArrayAccess:
            return structurallyPure(static_cast<const AST::ArrayAccessNode*>(node)->index.get(), depth + 1);
        case AST::NodeType::BinaryOp: {
            const auto* bin = static_cast<const AST::BinaryOpNode*>(node);
            if (bin->opcode < 0) bin->opcode = classifyBinOp(bin->op);
            if (bin->opcode >= B_In) return false;
            return structurallyPure(bin->left.get(), depth + 1) &&
                   structurallyPure(bin->right.get(), depth + 1);
        }
        case AST::NodeType::UnaryOp: {
            const auto* unary = static_cast<const AST::UnaryOpNode*>(node);
            if (unary->opcode < 0) unary->opcode = classifyUnOp(unary->op);
            if (unary->opcode != U_Not && unary->opcode != U_Neg) return false;
            return structurallyPure(unary->operand.get(), depth + 1);
        }
        default:
            return false;
    }
}

inline bool wantsIntAttempt(AST::IntHint& hint, const AST::Node* node) {
    if (hint.pure < 0) hint.pure = structurallyPure(node) ? 1 : 0;
    return hint.pure > 0;
}

inline void noteIntFailure(AST::IntHint& hint, bool hard) {
    // 文字列や実数を扱う式で毎回二度評価しないよう、型違いの失敗が続いたら試行をやめる。
    if (hard && ++hint.failures >= 16) hint.pure = 0;
}

inline std::int64_t wrapAdd(std::int64_t a, std::int64_t b) {
    return static_cast<std::int64_t>(static_cast<std::uint64_t>(a) + static_cast<std::uint64_t>(b));
}
inline std::int64_t wrapSub(std::int64_t a, std::int64_t b) {
    return static_cast<std::int64_t>(static_cast<std::uint64_t>(a) - static_cast<std::uint64_t>(b));
}
inline std::int64_t wrapMul(std::int64_t a, std::int64_t b) {
    return static_cast<std::int64_t>(static_cast<std::uint64_t>(a) * static_cast<std::uint64_t>(b));
}

inline bool intBinary(int opcode, std::int64_t a, std::int64_t b, std::int64_t& out) {
    switch (opcode) {
        case B_Add: out = wrapAdd(a, b); return true;
        case B_Sub: out = wrapSub(a, b); return true;
        case B_Mul: out = wrapMul(a, b); return true;
        case B_Div:
            if (b == 0) out = 0;
            else if (b == -1) out = wrapSub(0, a);
            else out = a / b;
            return true;
        case B_Mod:
            out = (b == 0 || b == -1) ? 0 : a % b;
            return true;
        case B_Eq: out = a == b; return true;
        case B_Ne: out = a != b; return true;
        case B_Lt: out = a < b; return true;
        case B_Gt: out = a > b; return true;
        case B_Le: out = a <= b; return true;
        case B_Ge: out = a >= b; return true;
        case B_And: out = (a != 0 && b != 0); return true;
        case B_Or: out = (a != 0 || b != 0); return true;
        case B_BitAnd: out = static_cast<int>(a) & static_cast<int>(b); return true;
        default: return false;
    }
}

} // namespace

bool yayaTraceEnabled() {
    static const bool enabled = [] {
        const char* value = std::getenv("OURIN_YAYA_TRACE");
        return value != nullptr && value[0] != '\0' && value[0] != '0';
    }();
    return enabled;
}

// ---- 名前の intern ----

namespace yaya_names {
namespace {
struct Table {
    std::unordered_map<std::string, int> ids;
    std::vector<std::unique_ptr<std::string>> names;
    std::mutex mutex;
};
Table& table() {
    static Table instance;
    return instance;
}
} // namespace

int intern(std::string_view name) {
    auto& t = table();
    std::lock_guard<std::mutex> lock(t.mutex);
    const auto found = t.ids.find(std::string(name));
    if (found != t.ids.end()) return found->second;
    const int id = static_cast<int>(t.names.size());
    t.names.push_back(std::make_unique<std::string>(name));
    t.ids.emplace(*t.names.back(), id);
    return id;
}

const std::string& lookup(int id) {
    auto& t = table();
    std::lock_guard<std::mutex> lock(t.mutex);
    static const std::string empty;
    if (id < 0 || static_cast<size_t>(id) >= t.names.size()) return empty;
    return *t.names[static_cast<size_t>(id)];
}
} // namespace yaya_names

// ---- 変数の格納場所 ----

Value* VM::findSlot(const std::string& name, AST::VarCache& cache) {
    if (cache.nameId < 0) {
        cache.nameId = yaya_names::intern(name);
        cache.isLocalName = !name.empty() && name[0] == '_';
    }
    if (cache.isLocalName && !localScopes_.empty()) {
        return localScopes_.back().values.find(cache.nameId, cache.localHint);
    }
    if (cache.globalSlot != nullptr && cache.globalGen == globalsGen_) {
        return cache.globalSlot;
    }
    if (cache.missGen == globalsGen_ && cache.missCount == variables_.size()) return nullptr;
    const auto found = variables_.find(name);
    if (found == variables_.end()) {
        cache.missGen = globalsGen_;
        cache.missCount = variables_.size();
        return nullptr;
    }
    cache.globalSlot = &found->second;
    cache.globalGen = globalsGen_;
    return cache.globalSlot;
}

Value& VM::makeSlot(const std::string& name, AST::VarCache& cache) {
    if (cache.nameId < 0) {
        cache.nameId = yaya_names::intern(name);
        cache.isLocalName = !name.empty() && name[0] == '_';
    }
    if (cache.isLocalName && !localScopes_.empty()) {
        return localScopes_.back().values.slot(cache.nameId, cache.localHint);
    }
    if (cache.globalSlot != nullptr && cache.globalGen == globalsGen_) {
        return *cache.globalSlot;
    }
    Value& slot = variables_[name];
    cache.globalSlot = &slot;
    cache.globalGen = globalsGen_;
    return slot;
}

void VM::setVariable(const std::string& name, const Value& value) {
    if (!name.empty() && name[0] == '_' && !localScopes_.empty()) {
        localScopes_.back().values.slot(yaya_names::intern(name)) = value;
    } else {
        variables_[name] = value;
    }
}

Value VM::getVariable(const std::string& name) const {
    if (!name.empty() && name[0] == '_' && !localScopes_.empty()) {
        const Value* found = localScopes_.back().values.find(yaya_names::intern(name));
        return found ? *found : Value();
    }
    auto it = variables_.find(name);
    if (it != variables_.end()) {
        return it->second;
    }
    const auto index = extendedSaoriValueIndex(name);
    if (index && *index < saoriValueex_.size() && functions_.find(name) == functions_.end()) {
        return saoriValueex_[*index];
    }
    return Value(); // Return void for undefined variables
}

const std::string* VM::configuredDelimiter(const std::string& name) const {
    if (!name.empty() && name[0] == '_' && !localScopes_.empty()) {
        const auto& delimiters = localScopes_.back().delimiters;
        if (delimiters.empty()) return nullptr;
        const auto found = delimiters.find(name);
        return found == delimiters.end() ? nullptr : &found->second;
    }
    if (savedVariableAttributes_.empty()) return nullptr;
    const auto found = savedVariableAttributes_.find(name);
    return found == savedVariableAttributes_.end() ? nullptr : &found->second.delimiter;
}

std::string VM::variableDelimiter(const std::string& name) const {
    if (const auto* delimiter = configuredDelimiter(name)) return *delimiter;
    if (!name.empty() && name[0] == '_' && !localScopes_.empty() &&
        !localScopes_.back().values.contains(yaya_names::intern(name))) return "";
    return ",";
}

void VM::setVariableDelimiter(const std::string& name, const std::string& delimiter) {
    if (!name.empty() && name[0] == '_' && !localScopes_.empty()) {
        auto& scope = localScopes_.back();
        scope.values.slot(yaya_names::intern(name));
        scope.delimiters[name] = delimiter;
    } else {
        variables_.try_emplace(name);
        savedVariableAttributes_[name].delimiter = delimiter;
    }
}

void VM::setReferences(const std::vector<std::string>& refs) {
    references_.clear();
    for (const auto& ref : refs) {
        references_.push_back(Value(ref));
    }
}

bool VM::hasFunction(const std::string& name) const {
    auto it = functions_.find(name);
    if (it == functions_.end()) return false;
    // Must have at least one enabled declaration.
    for (const auto& d : it->second) {
        if (d.enabled) return true;
    }
    return false;
}

// ---- 関数呼び出し ----

void VM::pushLocalScope() {
    localScopes_.emplace_back();
    auto& storage = localScopes_.back().values.storage();
    if (!localStoragePool_.empty()) {
        storage = std::move(localStoragePool_.back());
        localStoragePool_.pop_back();
    } else {
        storage.reserve(8);
    }
}

void VM::popLocalScope() {
    if (localScopes_.empty()) return;
    auto& storage = localScopes_.back().values.storage();
    storage.clear();
    if (localStoragePool_.size() < 64 && storage.capacity() <= 256) {
        localStoragePool_.push_back(std::move(storage));
    }
    localScopes_.pop_back();
}

void VM::resolveCall(const std::string& name, AST::CallCache& cache) {
    if (cache.resolved && cache.functionGen == functionsGen_) return;
    cache.builtin = nullptr;
    cache.decls = nullptr;
    // Check if it's a built-in function
    const auto builtin = builtins_.find(name);
    if (builtin != builtins_.end()) {
        cache.builtin = &builtin->second;
    } else {
        const auto found = functions_.find(name);
        if (found != functions_.end() && !found->second.empty()) {
            cache.decls = &found->second;
        }
    }
    cache.functionGen = functionsGen_;
    cache.resolved = true;
}

Value VM::execute(const std::string& functionName, const std::vector<Value>& args) {
    // 空の関数名は無視（EVALで空文字列が渡されることがある）
    if (functionName.empty()) {
        return Value();
    }

    // Check if it's a built-in function
    const auto builtin = builtins_.find(functionName);
    if (builtin != builtins_.end()) {
        // Call sites move reference arguments into a pending frame before entering a
        // user function; a built-in never consumes one.
        return builtin->second(args);
    }

    // Check if it's a user-defined function
    auto it = functions_.find(functionName);
    if (it == functions_.end() || it->second.empty()) {
        if (!pendingReferenceArguments_.empty() && recursion_depth_ == 0) {
            pendingReferenceArguments_.clear();
        }
        const auto index = extendedSaoriValueIndex(functionName);
        if (index && *index < saoriValueex_.size()) {
            return saoriValueex_[*index];
        }
        static std::unordered_set<std::string> reported;
        if (reported.size() < 256 && reported.insert(functionName).second) {
            std::cerr << "[VM::execute] WARNING: Function not found: \"" << functionName
                      << "\", returning void" << std::endl;
        }
        return Value();
    }

    std::vector<Value> ownedArgs(args);
    return callUser(functionName, it->second, std::move(ownedArgs));
}

Value VM::callUser(const std::string& functionName, std::vector<FunctionDecl>& decls,
                   std::vector<Value>&& args) {
    // Call sites move reference arguments into a pending frame before entering this function.
    std::vector<ReferenceArgument> referenceArguments;
    if (!pendingReferenceArguments_.empty()) {
        referenceArguments = std::move(pendingReferenceArguments_.back());
        pendingReferenceArguments_.pop_back();
    }
    if (ctl_ == CtlStop) return Value();

    struct CallDepth {
        int& depth;
        explicit CallDepth(int& depth) : depth(depth) { ++depth; }
        ~CallDepth() { --depth; }
    } callDepth(recursion_depth_);
    if (recursion_depth_ > MAX_RECURSION_DEPTH) {
        std::cerr << "[VM::execute] ERROR: Maximum recursion depth (" << MAX_RECURSION_DEPTH
                  << ") exceeded while calling: " << functionName << std::endl;
        return Value();
    }

    // Gather enabled declarations in declaration order.
    const FunctionDecl* first = nullptr;
    size_t enabledCount = 0;
    bool anyNonoverload = false;
    for (const auto& d : decls) {
        if (!d.enabled) continue;
        if (!first) first = &d;
        ++enabledCount;
        if (d.nonoverload) anyNonoverload = true;
    }
    if (enabledCount == 0) {
        static std::unordered_set<std::string> reported;
        if (reported.size() < 256 && reported.insert(functionName).second) {
            std::cerr << "[VM::execute] WARNING: Function disabled: \"" << functionName
                      << "\", returning void" << std::endl;
        }
        return Value();
    }

    // fncdepth: 上限を超えた呼び出しは本体を実行せずに空を返す（yaya-shiori の CFunction::Execute）。
    // shiori.OnCallLimit があれば上限を一時的に外して呼ぶ（_argv[0] は辞書名。本家の _argv[1] の
    // 行番号は持っていないので空）。無ければエラー E_E 97 を記録する。
    struct FunctionDepthGuard {
        int& depth;
        explicit FunctionDepthGuard(int& d) : depth(d) { ++depth; }
        ~FunctionDepthGuard() { --depth; }
    } functionDepthGuard(functionDepth_);
    if (maxFunctionDepth_ > 0 && functionDepth_ > maxFunctionDepth_) {
        std::cerr << "[VM::execute] ERROR: function call depth limit (fncdepth " << maxFunctionDepth_
                  << ") exceeded while calling: " << functionName << std::endl;
        const auto source = sourceNames_.find(first->sourceId);
        const std::string dicName = source == sourceNames_.end() ? "" : source->second;
        if (functionName != "shiori.OnCallLimit" && hasFunction("shiori.OnCallLimit")) {
            const int savedLimit = maxFunctionDepth_;
            maxFunctionDepth_ = 0;
            execute("shiori.OnCallLimit", {Value(dicName), Value(std::string())});
            maxFunctionDepth_ = savedLimit;
        } else {
            lastError_ = 97;
            errorLog_.push_back("E_E 97: function call depth limit exceeded: " + functionName);
        }
        return Value();
    }

    // トップレベル関数の場合、実行開始時刻を記録
    const bool topLevel = recursion_depth_ == 1;
    if (topLevel) {
        execution_start_time_ = std::chrono::steady_clock::now();
        tickBudget_ = 0;
    }

    // Push new local variable scope (YAYA: variables starting with '_' are function-local)
    pushLocalScope();
    struct LocalScope {
        VM& vm;
        ~LocalScope() { vm.popLocalScope(); }
    } localScope{*this};
    localScopes_.back().functionName = &functionName;

    // User functions receive a single, one-level expansion of array
    // arguments. Builtins keep the original arrays (e.g. ARRAYSIZE).
    // A reference still owns exactly its original range in the expanded list.
    if (std::any_of(args.begin(), args.end(), [](const Value& v) { return v.isArray(); })) {
        Value::Array expanded;
        auto ref = referenceArguments.begin();
        for (size_t i = 0; i < args.size(); ++i) {
            auto& arg = args[i];
            if (ref != referenceArguments.end() && ref->argumentIndex == i) {
                ref->argumentIndex = expanded.size();
                if (arg.isArray()) ref->arrayWidth = arg.asArray().size();
                ++ref;
            }
            if (arg.isArray()) {
                const auto& items = arg.asArray();
                expanded.insert(expanded.end(), items.begin(), items.end());
            } else {
                expanded.push_back(std::move(arg));
            }
        }
        args = std::move(expanded);
    }

    // Set _argv / _argc for this function call (now goes to local scope)
    {
        const auto argc = static_cast<std::int64_t>(args.size());
        auto& scope = localScopes_.back().values;
        scope.slot(kArgvId) = Value(std::move(args));
        scope.slot(kArgcId) = Value(argc);
    }

    // Dispatch: nonoverload (or single declaration) runs only the first enabled
    // declaration. Otherwise (YAYA overload default) every declaration runs in
    // declaration order and their return values concatenate.
    Value result;
    if (enabledCount == 1 || anyNonoverload) {
        // The declaration list can be edited by the callee (UNDEFFUNC / DICUNLOAD);
        // keep the node alive for the duration of the call.
        const FunctionDecl decl = *first;
        result = executeFunctionDecl(decl);
    } else {
        std::vector<FunctionDecl> active;
        for (const auto& d : decls) {
            if (d.enabled) active.push_back(d);
        }
        // Overload concatenation: gather each declaration's result.
        std::vector<Value> collected;
        for (const auto& d : active) {
            Value v = executeFunctionDecl(d);
            if (!v.isVoid()) collected.push_back(v);
            if (ctl_ == CtlStop) break;
        }
        // Determine target type from the first declaration.
        const std::string& ftype0 = active.front().node ? active.front().node->functionType : "";
        if (ftype0.find("array") != std::string::npos) {
            // Flatten: if each overload returns an array, concat their elements.
            std::vector<Value> flat;
            for (const auto& v : collected) {
                if (v.getType() == Value::Type::Array) {
                    for (const auto& e : v.asArray()) flat.push_back(e);
                } else {
                    flat.push_back(v);
                }
            }
            result = Value(std::move(flat));
        } else {
            std::string s;
            for (const auto& v : collected) s += v.asString();
            result = Value(std::move(s));
        }
    }

    // 関数内で `_argv[index] = ...` された値を、参照引数の元の格納場所へ戻す。
    // 書き戻しはローカルスコープをまだ保持している間に行う必要がある。
    if (!referenceArguments.empty()) {
        const Value* found = localScopes_.back().values.find(kArgvId);
        const Value calleeArguments = found ? *found : Value();
        for (const auto& reference : referenceArguments) {
            if (!calleeArguments.isArray()) continue;
            const auto& argv = calleeArguments.asArray();
            if (reference.arrayWidth) {
                const auto begin = std::min(reference.argumentIndex, argv.size());
                const auto end = std::min(begin + *reference.arrayWidth, argv.size());
                writeReference(reference.target, Value(Value::Array(argv.begin() + begin, argv.begin() + end)));
            } else if (reference.argumentIndex < argv.size()) {
                writeReference(reference.target, calleeArguments.arrayGet(reference.argumentIndex));
            }
        }
    }

    // ホストの最上位呼び出しが終わったら打ち切り状態を解く（ワーカーの中断は
    // スレッド終了まで保つ）。
    if (topLevel && activeWorker_ == nullptr && ctl_ == CtlStop) {
        ctl_ = CtlNone;
        ctlValue_ = Value();
    }
    return result;
}

// Execute one function declaration body honoring its type modifier
// (array/sequential/void). Used both for direct and overload calls.
Value VM::executeFunctionDecl(const FunctionDecl& decl) {
    if (!decl.node) return Value();
    const auto& body = decl.node->body;
    if (decl.node->typeFlags < 0) {
        const std::string& ftype = decl.node->functionType;
        int flags = 0;
        if (ftype.find("array") != std::string::npos) flags |= 1;
        if (ftype.find("sequential") != std::string::npos) flags |= 2;
        if (ftype.find("void") != std::string::npos) flags |= 4;
        decl.node->typeFlags = flags;
    }
    const int flags = decl.node->typeFlags;
    const bool isArray = (flags & 1) != 0;
    const bool isSequential = (flags & 2) != 0;

    // 関数の終わりで return / break / continue を消費する（Stop は残す）。
    auto finishControl = [this]() {
        if (ctl_ != CtlNone && ctl_ != CtlStop) {
            ctl_ = CtlNone;
            ctlValue_ = Value();
        }
    };

    if (isArray || isSequential) {
        std::vector<Value> collected;
        for (const auto& stmtPtr : body) {
            const AST::Node* stmt = stmtPtr.get();
            if (!stmt) continue;
            tick();
            if (ctl_ == CtlStop) break;
            // parallel 文: 式の返す配列を個々の候補として展開（1段フラット化）
            if (stmt->type == AST::NodeType::Parallel) {
                const auto* par = static_cast<const AST::ParallelNode*>(stmt);
                Value pv = exec(par->expr.get());
                if (pv.getType() == Value::Type::Array) {
                    for (const auto& elem : pv.asArray()) {
                        collected.push_back(elem);
                    }
                } else if (!pv.isVoid()) {
                    collected.push_back(pv);
                }
                continue;
            }
            Value v = exec(stmt);
            if (ctl_ == CtlReturn) {
                collected.clear();
                collected.push_back(std::move(ctlValue_));
                break;
            }
            if (ctl_ != CtlNone) break;
            if (!isOutputSuppressed(stmt) && !v.isVoid()) {
                // YAYA の array は「出力候補をすべて結合した汎用配列」。配列の候補は
                // 入れ子にせず要素を連結する（空配列 IARRAY は何も足さない）。
                if (isArray && v.getType() == Value::Type::Array) {
                    for (const auto& elem : v.asArray()) collected.push_back(elem);
                } else {
                    collected.push_back(std::move(v));
                }
            }
        }
        finishControl();
        // OUTPUTNUM() 用: この array/sequential 関数が収集した候補数を記録する。
        lastOutputNum_ = static_cast<int>(collected.size());
        if (isArray) {
            return Value(std::move(collected));
        } else {
            std::string s;
            for (const auto& v : collected) s += v.asString();
            return Value(std::move(s));
        }
    }

    Value result = executeBlock(body);
    if (ctl_ == CtlReturn) {
        result = std::move(ctlValue_);
    }
    finishControl();
    if ((flags & 4) != 0) {
        result = Value();
    }
    // OUTPUTNUM() 用: array/sequential でない通常関数は候補数1として扱う。
    lastOutputNum_ = 1;
    return result;
}

// ---- 実行時間の監視とスレッドの譲り合い ----

void VM::slowTick() {
    tickBudget_ = 4096;
    if (activeWorker_ != nullptr) {
        if (activeWorker_->stopRequested.load(std::memory_order_relaxed)) {
            ctl_ = CtlStop;
            return;
        }
        if (yieldRequested_.load(std::memory_order_relaxed) || workersWaiting_.load(std::memory_order_relaxed) > 0) {
            workerYield();
            if (activeWorker_ != nullptr &&
                activeWorker_->stopRequested.load(std::memory_order_relaxed)) {
                ctl_ = CtlStop;
            }
        }
        return;
    }
    // タイムアウトチェック（無限ループ防止）。ホストの request 処理だけが対象。
    if (recursion_depth_ > 0 && ctl_ != CtlStop) {
        const auto now = std::chrono::steady_clock::now();
        const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
            now - execution_start_time_).count();
        // 調査用に OURIN_YAYA_TIMEOUT_MS で上書きできる。
        static const long long limitMs = [] {
            const char* value = std::getenv("OURIN_YAYA_TIMEOUT_MS");
            const long long parsed = value ? std::atoll(value) : 0;
            return parsed > 0 ? parsed : static_cast<long long>(MAX_EXECUTION_TIME_MS);
        }();
        if (elapsed > limitMs) {
            std::cerr << "[VM] ERROR: Execution timeout (" << limitMs
                      << "ms) exceeded. Aborting..." << std::endl;
            std::string path;
            for (const auto& scope : localScopes_) {
                if (scope.functionName == nullptr) continue;
                if (!path.empty()) path += " > ";
                path += *scope.functionName;
            }
            std::cerr << "[VM] call path at timeout: " << path << std::endl;
            ctl_ = CtlStop;
        }
    }
}

// ---- 式の評価 ----

void VM::prepareLiteral(const AST::LiteralNode* lit) {
    if (lit->isString) {
        // Interpolate embedded elements (%(…), %name, %[n]) in double-quoted string literals.
        // シングルクォートの文字列は YAYA でも埋め込み要素を持たない（F_TAG_STRING_PLAIN）。
        if (!lit->plainString && lit->value.find('%') != std::string::npos) {
            lit->prepared = 2;
            return;
        }
        lit->constant = std::make_shared<Value>(lit->value);
        lit->prepared = 1;
        return;
    }
    Value parsed;
    try {
        const std::string& s = lit->value;
        if (s.size() > 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
            // Support hex literals like 0xFF / 0Xff (skip 0x prefix)
            parsed = Value(std::stoi(s.substr(2), nullptr, 16));
        } else if (s.find('.') != std::string::npos) {
            // Real literal: contains a decimal point
            parsed = Value(std::stod(s));
        } else {
            // Decimal fallback
            parsed = Value(static_cast<std::int64_t>(std::stoll(s, nullptr, 10)));
        }
    } catch (...) {
        parsed = Value(0);
    }
    lit->constant = std::make_shared<Value>(std::move(parsed));
    lit->prepared = 1;
}

bool VM::tryEvalInt(const AST::Node* node, std::int64_t& out) {
    switch (node->type) {
        case AST::NodeType::Literal: {
            const auto* lit = static_cast<const AST::LiteralNode*>(node);
            if (lit->prepared == 0) prepareLiteral(lit);
            if (lit->prepared != 1 || !lit->constant->isInt()) return false;
            out = lit->constant->rawInt();
            return true;
        }
        case AST::NodeType::Variable: {
            const auto* var = static_cast<const AST::VariableNode*>(node);
            const Value* slot = findSlot(var->name, var->cache);
            if (!slot || !slot->isInt()) {
                // 未定義・void は後で整数になりうるので、型が違う場合だけ「向かない式」と数える。
                if (slot && !slot->isVoid()) intFailHard_ = true;
                return false;
            }
            out = slot->rawInt();
            return true;
        }
        case AST::NodeType::ArrayAccess: {
            const auto* access = static_cast<const AST::ArrayAccessNode*>(node);
            std::int64_t index = 0;
            if (!tryEvalInt(access->index.get(), index)) return false;
            const Value* root = findSlot(access->arrayName, access->cache);
            if (!root || !root->isArray()) {
                if (root && !root->isVoid()) intFailHard_ = true;
                return false;
            }
            const Value* element = root->arrayPtr(static_cast<size_t>(static_cast<int>(index)));
            if (!element || !element->isInt()) {
                if (element && !element->isVoid()) intFailHard_ = true;
                return false;
            }
            out = element->rawInt();
            return true;
        }
        case AST::NodeType::BinaryOp: {
            const auto* bin = static_cast<const AST::BinaryOpNode*>(node);
            if (bin->opcode < 0) bin->opcode = classifyBinOp(bin->op);
            std::int64_t a = 0;
            std::int64_t b = 0;
            if (!tryEvalInt(bin->left.get(), a) || !tryEvalInt(bin->right.get(), b)) return false;
            return intBinary(bin->opcode, a, b, out);
        }
        case AST::NodeType::UnaryOp: {
            const auto* unary = static_cast<const AST::UnaryOpNode*>(node);
            if (unary->opcode < 0) unary->opcode = classifyUnOp(unary->op);
            std::int64_t a = 0;
            if (unary->opcode == U_Not) {
                if (!tryEvalInt(unary->operand.get(), a)) return false;
                out = (a == 0);
                return true;
            }
            if (unary->opcode == U_Neg) {
                if (!tryEvalInt(unary->operand.get(), a)) return false;
                out = (a == std::numeric_limits<std::int64_t>::min()) ? a : -a;
                return true;
            }
            return false;
        }
        default:
            return false;
    }
}

const Value* VM::peek(const AST::Node* node) {
    switch (node->type) {
        case AST::NodeType::Literal: {
            const auto* lit = static_cast<const AST::LiteralNode*>(node);
            if (lit->prepared == 0) prepareLiteral(lit);
            return lit->prepared == 1 ? lit->constant.get() : nullptr;
        }
        case AST::NodeType::Variable: {
            const auto* var = static_cast<const AST::VariableNode*>(node);
            const Value* slot = findSlot(var->name, var->cache);
            return (slot && !slot->isVoid()) ? slot : nullptr;
        }
        case AST::NodeType::ArrayAccess: {
            const auto* access = static_cast<const AST::ArrayAccessNode*>(node);
            if (!wantsIntAttempt(access->indexHint, access->index.get())) return nullptr;
            std::int64_t index = 0;
            if (!tryEvalInt(access->index.get(), index)) return nullptr;
            const Value* root = findSlot(access->arrayName, access->cache);
            if (!root || !root->isArray()) return nullptr;
            const Value* element = root->arrayPtr(static_cast<size_t>(static_cast<int>(index)));
            return element ? element : &voidValue();
        }
        default:
            return nullptr;
    }
}

bool VM::execBool(const AST::Node* node) {
    if (!node) return false;
    if (node->type == AST::NodeType::BinaryOp) {
        const auto* bin = static_cast<const AST::BinaryOpNode*>(node);
        if (wantsIntAttempt(bin->intHint, node)) {
            std::int64_t value = 0;
            intFailHard_ = false;
            if (tryEvalInt(node, value)) return value != 0;
            noteIntFailure(bin->intHint, intFailHard_);
        }
    } else if (const Value* direct = peek(node)) {
        return direct->toBool();
    }
    return exec(node).toBool();
}

Value VM::binaryOp(int opcode, const Value& left, const Value& right) {
    if (left.isInt() && right.isInt()) {
        std::int64_t out = 0;
        if (intBinary(opcode, left.rawInt(), right.rawInt(), out)) return Value(out);
    }
    switch (opcode) {
        case B_Add: return left + right;
        case B_Sub: return left - right;
        case B_Mul: return left * right;
        case B_Div: return left / right;
        case B_Mod: return left % right;
        case B_Eq: return Value(left == right ? 1 : 0);
        case B_Ne: return Value(left != right ? 1 : 0);
        case B_Lt: return Value(left < right ? 1 : 0);
        case B_Gt: return Value(left > right ? 1 : 0);
        case B_Le: return Value(left <= right ? 1 : 0);
        case B_Ge: return Value(left >= right ? 1 : 0);
        case B_And: return Value(left.toBool() && right.toBool() ? 1 : 0);
        case B_Or: return Value(left.toBool() || right.toBool() ? 1 : 0);
        // '&' is integer bitwise-AND (per Ourin/YAYA spec: BitwiseAnd)
        case B_BitAnd: return Value(left.asInt() & right.asInt());
        case B_In: {
            // String contains check: "substring" _in_ "full string"
            // or array contains check: "value" _in_ array
            if (right.getType() == Value::Type::Array) {
                for (const auto& elem : right.asArray()) {
                    if (elem == left) return Value(1);
                }
                return Value(0);
            }
            const std::string haystack = right.asString();
            const std::string needle = left.asString();
            return Value(haystack.find(needle) != std::string::npos ? 1 : 0);
        }
        default:
            return Value();
    }
}

Value VM::evaluateBinaryOp(const std::string& op, const Value& left, const Value& right) {
    return binaryOp(classifyBinOp(op), left, right);
}

Value VM::evaluateUnaryOp(const std::string& op, const Value& operand) {
    if (op == "!") return Value(!operand.toBool() ? 1 : 0);
    if (op == "-") {
        if (operand.isReal()) return Value(-operand.asReal());
        const auto integer = operand.asInt64();
        // Match YAYA's 64-bit wrap at the only signed value whose negation is out of range.
        if (integer == std::numeric_limits<std::int64_t>::min()) return Value(integer);
        return Value(-integer);
    }
    // 前置 '&'（YAYA 参照演算子）: 汎用フォールバック。
    // 真の参照渡しは Call サイトで tryResolveReference 経由で解決し、参照を取る
    // ビルトイン（E.Swap 等）が in-place で格納場所へ書き戻す。ここに到達するのは
    // 「参照を受け取らない関数へ &x を渡した」等のケースで、値渡し（恒等）が正しい挙動。
    if (op == "&") return operand;
    return Value();
}

Value VM::execArrayAccess(const AST::ArrayAccessNode* access) {
    Value indexValue;
    std::int64_t index64 = 0;
    bool indexIsInt = false;
    if (wantsIntAttempt(access->indexHint, access->index.get())) {
        intFailHard_ = false;
        indexIsInt = tryEvalInt(access->index.get(), index64);
        if (!indexIsInt) noteIntFailure(access->indexHint, intFailHard_);
    }
    if (!indexIsInt) {
        indexValue = exec(access->index.get());
        if (indexValue.isInt()) {
            indexIsInt = true;
            index64 = indexValue.rawInt();
        }
    }
    const int index = indexIsInt ? static_cast<int>(index64) : indexValue.asInt();

    // The framework stores parsed Reference* headers in the global
    // `reference` array. Prefer that variable; `references_` is only
    // the direct-call fallback used by simple dictionaries without a
    // framework. This also prevents reference[0] from exposing the
    // raw request string and recursively feeding dynamic EVAL calls.
    const Value* root = findSlot(access->arrayName, access->cache);
    Value fallback;
    if (!root && !(access->cache.isLocalName && !localScopes_.empty())) {
        const auto extended = extendedSaoriValueIndex(access->arrayName);
        if (extended && *extended < saoriValueex_.size() &&
            functions_.find(access->arrayName) == functions_.end()) {
            fallback = saoriValueex_[*extended];
            root = &fallback;
        }
    }
    if (root) {
        switch (root->getType()) {
            case Value::Type::Array: {
                const Value* element = root->arrayPtr(static_cast<size_t>(index));
                return element ? *element : Value();
            }
            case Value::Type::Dictionary: {
                const Value* element = indexIsInt ? root->dictFind(Value(index64))
                                                  : root->dictFind(indexValue);
                return element ? *element : Value();
            }
            case Value::Type::String:
                return pseudoArrayElement(root->rawString(), variableDelimiter(access->arrayName),
                                          indexIsInt ? index64 : indexValue.asInt64());
            default:
                break;
        }
    }

    if (access->arrayName == "reference" &&
        index >= 0 && index < static_cast<int>(references_.size())) {
        return references_[static_cast<size_t>(index)];
    }

    // 変数が無く関数名なら、裸の関数名と同じく引数なしで呼んで添字を取る
    // （YAYA では `GETTIME[4]` のように関数の戻り値へ直接添字を付けられる）。
    if (!root || root->isVoid()) {
        resolveCall(access->arrayName, access->callCache);
        if (access->callCache.builtin || access->callCache.decls) {
            Value result = execute(access->arrayName, {});
            if (result.getType() == Value::Type::Array) {
                return result.arrayGet(static_cast<size_t>(index));
            }
            if (result.getType() == Value::Type::Dictionary) {
                const Value* element = indexIsInt ? result.dictFind(Value(index64))
                                                  : result.dictFind(indexValue);
                return element ? *element : Value();
            }
        }
    }

    return Value();
}

Value VM::exec(const AST::Node* node) {
    if (!node) return Value();

    switch (node->type) {
        case AST::NodeType::Literal: {
            const auto* lit = static_cast<const AST::LiteralNode*>(node);
            if (lit->prepared == 0) prepareLiteral(lit);
            if (lit->prepared == 1) return *lit->constant;
            return Value(interpolateString(lit->value));
        }

        case AST::NodeType::Variable: {
            const auto* var = static_cast<const AST::VariableNode*>(node);
            // First try as a variable
            const Value* slot = findSlot(var->name, var->cache);
            if (slot) {
                if (!slot->isVoid()) return *slot;
            } else if (!(var->cache.isLocalName && !localScopes_.empty())) {
                const auto index = extendedSaoriValueIndex(var->name);
                if (index && *index < saoriValueex_.size() &&
                    functions_.find(var->name) == functions_.end()) {
                    const Value& extra = saoriValueex_[*index];
                    if (!extra.isVoid()) return extra;
                }
            }
            // If variable doesn't exist, try as a function call (YAYA allows bare function names)
            resolveCall(var->name, var->callCache);
            if (var->callCache.builtin) {
                static const std::vector<Value> noArgs;
                return (*static_cast<const BuiltinFn*>(var->callCache.builtin))(noArgs);
            }
            if (var->callCache.decls) {
                return callUser(var->name, *static_cast<std::vector<FunctionDecl>*>(var->callCache.decls), {});
            }
            return Value();
        }

        case AST::NodeType::BinaryOp: {
            const auto* bin = static_cast<const AST::BinaryOpNode*>(node);
            if (bin->opcode < 0) bin->opcode = classifyBinOp(bin->op);
            if (wantsIntAttempt(bin->intHint, node)) {
                std::int64_t value = 0;
                intFailHard_ = false;
                if (tryEvalInt(node, value)) return Value(value);
                noteIntFailure(bin->intHint, intFailHard_);
            }
            const AST::Node* leftNode = bin->left.get();
            const AST::Node* rightNode = bin->right.get();
            if (!leftNode || !rightNode) {
                Value left = exec(leftNode);
                Value right = exec(rightNode);
                return binaryOp(bin->opcode, left, right);
            }
            // 両辺とも副作用なしで参照できるなら、値をコピーせずに演算する。
            if (const Value* left = peek(leftNode)) {
                if (const Value* right = peek(rightNode)) {
                    return binaryOp(bin->opcode, *left, *right);
                }
                // 右辺の評価が左辺の変数を書き換えうるので、左辺は先に複製する。
                const Value leftCopy = *left;
                const Value right = exec(rightNode);
                return binaryOp(bin->opcode, leftCopy, right);
            }
            const Value left = exec(leftNode);
            if (const Value* right = peek(rightNode)) {
                return binaryOp(bin->opcode, left, *right);
            }
            const Value right = exec(rightNode);
            return binaryOp(bin->opcode, left, right);
        }

        case AST::NodeType::UnaryOp: {
            const auto* unary = static_cast<const AST::UnaryOpNode*>(node);
            if (unary->opcode < 0) unary->opcode = classifyUnOp(unary->op);
            const Value operand = exec(unary->operand.get());
            switch (unary->opcode) {
                case U_Not:
                    return Value(!operand.toBool() ? 1 : 0);
                case U_Neg: {
                    if (operand.isReal()) return Value(-operand.asReal());
                    const auto integer = operand.asInt64();
                    if (integer == std::numeric_limits<std::int64_t>::min()) return Value(integer);
                    return Value(-integer);
                }
                case U_Ref:
                    return operand;
                default:
                    return Value();
            }
        }

        case AST::NodeType::Ternary: {
            const auto* ternary = static_cast<const AST::TernaryNode*>(node);
            if (execBool(ternary->condition.get())) {
                return exec(ternary->trueBranch.get());
            }
            return exec(ternary->falseBranch.get());
        }

        case AST::NodeType::Assignment: {
            const auto* assign = static_cast<const AST::AssignmentNode*>(node);
            Value value = exec(assign->value.get());
            makeSlot(assign->variableName, assign->cache) = value;
            return value;
        }

        case AST::NodeType::If: {
            const auto* ifNode = static_cast<const AST::IfNode*>(node);
            if (execBool(ifNode->condition.get())) {
                return executeBlock(ifNode->thenBody);
            }
            if (ifNode->elseBody.empty()) return Value();
            return executeBlock(ifNode->elseBody);
        }

        case AST::NodeType::Parallel: {
            // 非 array 文脈の parallel: 配列から1要素を等確率で選択して返す
            // （array/sequential 関数の候補収集は executeFunctionDecl 側で展開する）
            // 本家 YAYA の {a,b,c} ランダム選択構文に相当するため、選ばれたインデックスを
            // LSO() 用に記録する。
            const auto* par = static_cast<const AST::ParallelNode*>(node);
            Value v = exec(par->expr.get());
            if (v.getType() == Value::Type::Array) {
                const auto& arr = v.asArray();
                if (arr.empty()) return Value();
                std::uniform_int_distribution<size_t> dis(0, arr.size() - 1);
                size_t idx = dis(yaya_rng::engine());
                lastSelectedIndex_ = static_cast<int>(idx);
                return arr[idx];
            }
            return v;
        }

        case AST::NodeType::While: {
            const auto* whileNode = static_cast<const AST::WhileNode*>(node);
            Value result;
            for (;;) {
                tick();
                if (ctl_ == CtlStop) return Value();
                if (!execBool(whileNode->condition.get())) break;
                Value bodyValue = executeBlock(whileNode->body);
                if (ctl_ == CtlNone) {
                    result = std::move(bodyValue);
                    continue;
                }
                if (ctl_ == CtlContinue) {
                    ctl_ = CtlNone;
                    continue;
                }
                if (ctl_ == CtlBreak) {
                    ctl_ = CtlNone;
                    if (!ctlValue_.isVoid()) result = std::move(ctlValue_);
                    ctlValue_ = Value();
                    break;
                }
                return Value(); // return / stop は外へ伝える
            }
            return result;
        }

        case AST::NodeType::For: {
            const auto* forNode = static_cast<const AST::ForNode*>(node);
            Value result;
            // Run the initializer once.
            if (forNode->init) {
                if (forNode->init->type == AST::NodeType::Call) {
                    (void)execCall(static_cast<const AST::CallNode*>(forNode->init.get()), false);
                } else {
                    (void)exec(forNode->init.get());
                }
            }
            for (;;) {
                tick();
                if (ctl_ == CtlStop) return Value();
                // Missing condition is treated as always true.
                if (forNode->cond && !execBool(forNode->cond.get())) break;
                Value bodyValue = executeBlock(forNode->body);
                if (ctl_ == CtlNone) {
                    result = std::move(bodyValue);
                } else if (ctl_ == CtlContinue) {
                    ctl_ = CtlNone; // fall through to increment
                } else if (ctl_ == CtlBreak) {
                    ctl_ = CtlNone;
                    if (!ctlValue_.isVoid()) result = std::move(ctlValue_);
                    ctlValue_ = Value();
                    break;
                } else {
                    return Value();
                }
                if (forNode->incr) {
                    if (forNode->incr->type == AST::NodeType::Call) {
                        (void)execCall(static_cast<const AST::CallNode*>(forNode->incr.get()), false);
                    } else {
                        (void)exec(forNode->incr.get());
                    }
                }
            }
            return result;
        }

        case AST::NodeType::Foreach: {
            const auto* feNode = static_cast<const AST::ForeachNode*>(node);
            Value result;
            // YAYA 600 snapshots the source before entering the loop. The two-variable form
            // (`foreach src; _key, _value`) also receives the hash key or the zero-based index.
            Value arrayVal = exec(feNode->arrayExpr.get());
            std::vector<Value> hashKeys;
            if (arrayVal.getType() == Value::Type::String) {
                const std::string* delimiter = nullptr;
                if (feNode->arrayExpr->type == AST::NodeType::Variable) {
                    delimiter = configuredDelimiter(
                        static_cast<const AST::VariableNode*>(feNode->arrayExpr.get())->name);
                } else if (feNode->arrayExpr->type == AST::NodeType::ArrayAccess) {
                    delimiter = configuredDelimiter(
                        static_cast<const AST::ArrayAccessNode*>(feNode->arrayExpr.get())->arrayName);
                }
                std::vector<Value> elements;
                for (const auto& part : splitPseudoArray(arrayVal.asString(), delimiter ? *delimiter : arrayDelimiter_)) {
                    elements.emplace_back(part);
                }
                arrayVal = Value(std::move(elements));
            } else if (arrayVal.getType() == Value::Type::Dictionary) {
                // ハッシュは値をキー順に列挙する。`foreach h; _key, _value`（YAYA 600）ではキーも渡す。
                const auto& dict = arrayVal.asDict();
                std::vector<Value> elements;
                for (const auto* key : Value::sortedHashKeys(dict)) {
                    elements.push_back(dict.at(*key));
                    if (!feNode->keyName.empty()) hashKeys.emplace_back(*key);
                }
                arrayVal = Value(std::move(elements));
            }
            if (arrayVal.getType() == Value::Type::Array) {
                // arrayVal holds its own reference to the element storage, so mutation of
                // the source variable mid-loop cannot invalidate the iteration.
                const auto& elems = arrayVal.asArray();
                for (size_t position = 0; position < elems.size(); ++position) {
                    tick();
                    if (ctl_ == CtlStop) return Value();
                    if (!feNode->keyName.empty()) {
                        setVariable(feNode->keyName, position < hashKeys.size()
                            ? hashKeys[position] : Value(static_cast<std::int64_t>(position)));
                    }
                    makeSlot(feNode->varName, feNode->cache) = elems[position];
                    Value bodyValue = executeBlock(feNode->body);
                    if (ctl_ == CtlNone) {
                        result = std::move(bodyValue);
                        continue;
                    }
                    if (ctl_ == CtlContinue) {
                        ctl_ = CtlNone;
                        continue;
                    }
                    if (ctl_ == CtlBreak) {
                        ctl_ = CtlNone;
                        if (!ctlValue_.isVoid()) result = std::move(ctlValue_);
                        ctlValue_ = Value();
                        break;
                    }
                    return Value();
                }
            }
            return result;
        }

        case AST::NodeType::Call:
            return execCall(static_cast<const AST::CallNode*>(node), true);

        case AST::NodeType::ArrayAccess:
            return execArrayAccess(static_cast<const AST::ArrayAccessNode*>(node));

        case AST::NodeType::Switch: {
            const auto* switchNode = static_cast<const AST::SwitchNode*>(node);
            const auto index = exec(switchNode->expression.get()).asInt64();
            if (index < 0) return Value();

            const auto position = static_cast<size_t>(index);
            Value result;
            for (const auto& area : switchNode->areas) {
                if (position >= area.size()) continue;
                auto value = exec(area[position].get());
                if (ctl_ != CtlNone) return Value();
                if (value.isVoid()) continue;
                if (result.isVoid()) {
                    result = std::move(value);
                } else {
                    result = Value(result.asString() + value.asString());
                }
            }
            return result;
        }

        case AST::NodeType::Case: {
            // YAYA case/when: evaluate the case expression EXACTLY ONCE, then run the
            // first 'when' clause whose match values contain an equal value. If none match,
            // run the 'others'/'default' fallback. Non-selected bodies must not execute.
            const auto* caseNode = static_cast<const AST::CaseNode*>(node);
            const Value testValue = exec(caseNode->expression.get());

            for (const auto& clause : caseNode->whenClauses) {
                bool matched = false;
                for (const auto& mv : clause->matchValues) {
                    if (const Value* direct = peek(mv.get())) {
                        if (testValue == *direct) {
                            matched = true;
                            break;
                        }
                        continue;
                    }
                    const Value mvValue = exec(mv.get());
                    if (testValue == mvValue) {
                        matched = true;
                        break;
                    }
                }
                if (matched) {
                    return executeBlock(clause->body);
                }
            }

            // Fallback: others/default
            if (!caseNode->othersBody.empty()) {
                return executeBlock(caseNode->othersBody);
            }
            return Value();
        }

        case AST::NodeType::WhenClause: {
            // case 式の外に現れた standalone `when` 句。
            // YAYA では `when` は常に case のディスパッチ対象であり、単独で現れることは
            // 仕様上ない。case コンテキストを欠く WhenClause は対応する switch 値が存在しない
            // ためマッチ判定できない。したがって本体を無条件に実行するのは誤り（重複発話や
            // 副作用の誘発になる）であり、ここでは何も実行しない。
            // ※ case 内の when は CaseNode ハンドラが処理するため、ここへは到達しない。
            // ※ {{LABEL}} ブロック内で漏れ出た when も同様に安全のためスキップする。
            return Value();
        }

        case AST::NodeType::Return: {
            const auto* returnNode = static_cast<const AST::ReturnNode*>(node);
            Value returnValue = returnNode->value ? exec(returnNode->value.get()) : Value();
            if (ctl_ != CtlStop) {
                ctlValue_ = std::move(returnValue);
                ctl_ = CtlReturn;
            }
            return Value();
        }

        case AST::NodeType::Block: {
            const auto* block = static_cast<const AST::BlockNode*>(node);
            return executeBlock(block->statements);
        }

        case AST::NodeType::Break: {
            // Unwind to the nearest enclosing loop (handled in While/For/Foreach).
            if (ctl_ != CtlStop) {
                ctlValue_ = Value();
                ctl_ = CtlBreak;
            }
            return Value();
        }

        case AST::NodeType::Continue: {
            // Skip to the next iteration of the nearest enclosing loop.
            if (ctl_ != CtlStop) {
                ctlValue_ = Value();
                ctl_ = CtlContinue;
            }
            return Value();
        }

        case AST::NodeType::Combine:
            // The separator is consumed by executeBlock(), where output areas
            // are selected. It is a no-op in contexts that collect candidates
            // directly (array/sequential functions).
            return Value();

        case AST::NodeType::Void: {
            const auto* voidNode = static_cast<const AST::VoidNode*>(node);
            if (voidNode->expression) {
                if (voidNode->expression->type == AST::NodeType::Call) {
                    (void)execCall(static_cast<const AST::CallNode*>(voidNode->expression.get()), false);
                } else {
                    (void)exec(voidNode->expression.get());
                }
            }
            return Value();
        }

        default:
            return Value();
    }
}

namespace {

// 複合代入を格納場所の上で直接行う。
void applyCompound(VM* vm, int kind, Value& current, const Value& rhs,
                   Value (VM::*binary)(int, const Value&, const Value&)) {
    switch (kind) {
        case CK_PlusAssign:
            if (current.isInt() && rhs.isInt()) {
                current.setInt(wrapAdd(current.rawInt(), rhs.rawInt()));
            } else if (current.isString()) {
                // 文字列への追記は元の文字列をコピーせずに伸ばす。
                if (rhs.isString()) {
                    if (&current == &rhs) {
                        const std::string copy = rhs.rawString();
                        current.rawStringMutable() += copy;
                    } else {
                        current.rawStringMutable() += rhs.rawString();
                    }
                } else {
                    current.rawStringMutable() += rhs.asString();
                }
            } else {
                current = (vm->*binary)(B_Add, current, rhs);
            }
            break;
        case CK_MinusAssign:
            if (current.isInt() && rhs.isInt()) current.setInt(wrapSub(current.rawInt(), rhs.rawInt()));
            else current = (vm->*binary)(B_Sub, current, rhs);
            break;
        case CK_StarAssign:
            if (current.isInt() && rhs.isInt()) current.setInt(wrapMul(current.rawInt(), rhs.rawInt()));
            else current = (vm->*binary)(B_Mul, current, rhs);
            break;
        case CK_SlashAssign:
            current = (vm->*binary)(B_Div, current, rhs);
            break;
        case CK_PercentAssign:
            current = (vm->*binary)(B_Mod, current, rhs);
            break;
        case CK_ConcatAssign:
            // YAYA ,= operator: array append or string concat
            if (current.getType() == Value::Type::Array) {
                current.arrayConcat(rhs);
            } else {
                current = Value(current.asString() + rhs.asString());
            }
            break;
        default:
            current = rhs;
            break;
    }
}

// 汎用配列の要素への代入。本家 CValue::SetArrayValue（範囲指定なし）と同じ規則:
//  - 代入する値が配列なら、その位置へ要素を展開して差し込む（空配列なら要素を削除する）。
//    ただし書き換える要素がすでに配列・ハッシュなら、展開せず丸ごと置き換える（入れ子への代入）。
//  - 末尾より先の添字は、間を VOID で埋めてから追加する。
void assignArrayElement(Value::Array& elements, size_t position, Value&& value) {
    const bool spread = value.isArray();
    if (position < elements.size()) {
        Value& current = elements[position];
        if (!spread || current.isArray() || current.isDict()) {
            current = std::move(value);
            return;
        }
        const Value held = std::move(value);
        const auto& source = held.asArray();
        if (source.size() == 1) {
            Value single = source.front();
            elements[position] = std::move(single);
            return;
        }
        elements.erase(elements.begin() + static_cast<std::ptrdiff_t>(position));
        elements.insert(elements.begin() + static_cast<std::ptrdiff_t>(position), source.begin(), source.end());
        return;
    }
    if (position > elements.size()) elements.resize(position);
    if (spread) {
        const Value held = std::move(value);
        const auto& source = held.asArray();
        elements.insert(elements.end(), source.begin(), source.end());
    } else {
        elements.push_back(std::move(value));
    }
}

} // namespace

// 多次元の要素への代入（`a[i][j] = x`、`a[i][j] += x`、`a[i][j]++`）。Parser は変数の最初の添字を
// ArrayAccessNode、2 つ目からを __index__ の入れ子で表す。手前の次元から順に要素を取り出し、一番内側を
// 書き換えてから手前の次元へ書き戻す（本家 CValue::SubstToArray）。手前の次元へ書き戻すときは、
// 入れ子が崩れないよう配列を展開しない。簡易配列の区切りは、変数に直接付けた添字だけがその変数の区切り。
Value VM::assignNestedElement(const AST::Node* lhs, int kind, Value rhs, bool wantResult) {
    std::string rootName;
    std::vector<const AST::Node*> indexNodes;
    const AST::Node* current = lhs;
    while (current && current->type == AST::NodeType::Call) {
        const auto* call = static_cast<const AST::CallNode*>(current);
        if (callKindOf(call) != CK_Index || call->arguments.size() != 2) return Value();
        indexNodes.push_back(call->arguments[1].get());
        current = call->arguments[0].get();
    }
    if (!current) return Value();
    if (current->type == AST::NodeType::ArrayAccess) {
        const auto* access = static_cast<const AST::ArrayAccessNode*>(current);
        rootName = access->arrayName;
        indexNodes.push_back(access->index.get());
    } else if (current->type == AST::NodeType::Variable) {
        rootName = static_cast<const AST::VariableNode*>(current)->name;
    } else {
        return Value();
    }
    if (rootName.empty() || indexNodes.empty()) return Value();
    std::vector<Value> indices;
    indices.reserve(indexNodes.size());
    for (auto it = indexNodes.rbegin(); it != indexNodes.rend(); ++it) indices.push_back(exec(*it));

    const std::string rootDelimiter = variableDelimiter(rootName);
    auto delimiterAt = [&](size_t level) -> const std::string& {
        static const std::string comma = ",";
        return level == 0 ? rootDelimiter : comma;
    };
    auto elementGet = [&](const Value& container, const Value& key, size_t level) -> Value {
        switch (container.getType()) {
            case Value::Type::Array: {
                const auto index = key.asInt64();
                return index >= 0 ? container.arrayGet(static_cast<size_t>(index)) : Value();
            }
            case Value::Type::Dictionary: {
                const Value* found = container.dictFind(key);
                return found ? *found : Value();
            }
            case Value::Type::String:
                return pseudoArrayElement(container.asString(), delimiterAt(level), key.asInt64());
            case Value::Type::Integer:
            case Value::Type::Real:
                return key.asInt64() == 0 ? container : Value();
            default:
                return Value();
        }
    };
    // false は書き込めなかった（埋める要素が多すぎるなど）。
    auto elementSet = [&](Value& container, const Value& key, Value value, size_t level, bool spread) -> bool {
        if (container.getType() == Value::Type::Dictionary) {
            container.asDictMutable()[Value::hashKey(key)] = std::move(value);
            return true;
        }
        const auto index = key.asInt64();
        if (container.getType() == Value::Type::String) {
            auto modified = replacePseudoArrayElement(container.asString(), delimiterAt(level), index, value);
            if (!modified) return false;
            container = std::move(*modified);
            return true;
        }
        if (index > std::numeric_limits<int>::max()) return false;
        if (container.getType() != Value::Type::Array) {
            if (index > 0x1000000) return false;
            container = Value(Value::Array{Value()});
        }
        auto& elements = container.asArrayMutable();
        const size_t position = index < 0 ? elements.size() : static_cast<size_t>(index);
        if (position > elements.size() && position - elements.size() > 0x1000000) return false;
        if (spread) {
            assignArrayElement(elements, position, std::move(value));
        } else {
            if (position >= elements.size()) elements.resize(position + 1);
            elements[position] = std::move(value);
        }
        return true;
    };

    std::vector<Value> containers{ getVariable(rootName) };
    for (size_t level = 0; level + 1 < indices.size(); ++level) {
        containers.push_back(elementGet(containers[level], indices[level], level));
    }
    const size_t innermost = indices.size() - 1;
    Value result;
    if (kind == CK_Assign) {
        result = std::move(rhs);
    } else if (kind == CK_ConcatAssign) {
        // a[i][j] ,= v は (a[i][j], v) を作ってその位置へ展開する。
        Value::Array combined;
        const Value existing = elementGet(containers[innermost], indices[innermost], innermost);
        if (existing.isArray()) combined = existing.asArray();
        else combined.push_back(existing);
        if (rhs.isArray()) {
            const auto& source = rhs.asArray();
            combined.insert(combined.end(), source.begin(), source.end());
        } else {
            combined.push_back(std::move(rhs));
        }
        result = Value(std::move(combined));
    } else {
        result = elementGet(containers[innermost], indices[innermost], innermost);
        applyCompound(this, kind, result, rhs, &VM::binaryOp);
    }
    const bool spreadInnermost = kind == CK_Assign || kind == CK_ConcatAssign;
    if (!elementSet(containers[innermost], indices[innermost], result, innermost, spreadInnermost)) return Value();
    for (size_t level = innermost; level-- > 0;) {
        if (!elementSet(containers[level], indices[level], std::move(containers[level + 1]), level, false)) {
            return Value();
        }
    }
    setVariable(rootName, containers[0]);
    return wantResult ? result : Value();
}

Value VM::execAssignFamily(const AST::CallNode* call, int kind, bool wantResult) {
    const auto& arguments = call->arguments;

    if (kind == CK_ArrayConcatAssign) {
        // Array concatenation assignment: var ,= value
        if (arguments.size() >= 2 && arguments[0] && arguments[0]->type == AST::NodeType::Variable) {
            const auto* var = static_cast<const AST::VariableNode*>(arguments[0].get());
            Value newValue = exec(arguments[1].get());
            Value& slot = makeSlot(var->name, var->cache);
            // If current value is not an array, make it one
            if (slot.getType() != Value::Type::Array) {
                slot = Value(std::vector<Value>());
            }
            slot.arrayConcat(newValue);
            return wantResult ? slot : Value();
        }
        return Value();
    }

    if (kind >= CK_PostInc && kind <= CK_PreDec) {
        // Increment / decrement: mutate the operand variable and return the appropriate value.
        if (arguments.size() != 1) return execCall(call, wantResult);
        // Operand must be a plain variable to mutate; otherwise safe no-op.
        if (!arguments[0] || arguments[0]->type != AST::NodeType::Variable) {
            return exec(arguments[0].get());
        }
        const auto* var = static_cast<const AST::VariableNode*>(arguments[0].get());
        const std::int64_t delta = (kind == CK_PostInc || kind == CK_PreInc) ? 1 : -1;
        const bool isPost = (kind == CK_PostInc || kind == CK_PostDec);
        Value* slot = findSlot(var->name, var->cache);
        if (slot && slot->isInt()) {
            const std::int64_t before = slot->rawInt();
            slot->setInt(wrapAdd(before, delta));
            if (!wantResult) return Value();
            return Value(isPost ? before : slot->rawInt());
        }
        Value preVal = slot ? *slot : Value();
        Value newVal = binaryOp(B_Add, preVal, Value(delta));
        makeSlot(var->name, var->cache) = newVal;
        if (!wantResult) return Value();
        return isPost ? preVal : newVal;
    }

    if (kind == CK_RangeAssign || kind == CK_RangeConcatAssign) {
        // Range/slice lvalue assignment: arr[start, end] = rhs / arr[start, end] ,= rhs.
        // The inclusive interval [start, end] is spliced (array RHS) or replaced (scalar RHS
        // keeps the first element and drops the rest); an empty array RHS removes the interval.
        // A non-array target is left untouched (safe no-op, mirroring Value::arraySet).
        if (arguments.size() != 4) return execCall(call, wantResult);
        if (!arguments[0] || arguments[0]->type != AST::NodeType::Variable) return Value();
        const auto* var = static_cast<const AST::VariableNode*>(arguments[0].get());
        int start = exec(arguments[1].get()).asInt();
        int end = exec(arguments[2].get()).asInt();
        Value rhs = exec(arguments[3].get());
        Value* slot = findSlot(var->name, var->cache);
        if (!slot || slot->getType() != Value::Type::Array) {
            return Value();
        }
        if (kind == CK_RangeAssign) {
            rangeAssignArray(*slot, start, end, rhs);
        } else {
            rangeConcatAssignArray(*slot, start, end, rhs);
        }
        return wantResult ? *slot : Value();
    }

    // Assignment operators: __assign__, __plus_assign__, etc.
    if (arguments.size() != 2) return execCall(call, wantResult);
    const AST::Node* lhs = arguments[0].get();
    Value rhs = exec(arguments[1].get());
    if (!lhs) return Value();

    if (lhs->type == AST::NodeType::Variable) {
        const auto* var = static_cast<const AST::VariableNode*>(lhs);
        if (var->name.empty()) return Value();
        Value& slot = makeSlot(var->name, var->cache);
        if (kind == CK_Assign) {
            if (wantResult) {
                slot = rhs;
                return rhs;
            }
            slot = std::move(rhs);
            return Value();
        }
        applyCompound(this, kind, slot, rhs, &VM::binaryOp);
        return wantResult ? slot : Value();
    }

    if (lhs->type == AST::NodeType::Call &&
        callKindOf(static_cast<const AST::CallNode*>(lhs)) == CK_Index) {
        return assignNestedElement(lhs, kind, std::move(rhs), wantResult);
    }

    if (lhs->type != AST::NodeType::ArrayAccess) return Value();
    const auto* indexed = static_cast<const AST::ArrayAccessNode*>(lhs);
    if (indexed->arrayName.empty()) return Value();
    const Value indexValue = exec(indexed->index.get());

    Value& root = makeSlot(indexed->arrayName, indexed->cache);

    if (root.getType() == Value::Type::Dictionary) {
        // ハッシュ要素への代入。
        auto& dict = root.asDictMutable();
        Value& element = dict[Value::hashKey(indexValue)];
        if (kind == CK_Assign) {
            element = rhs;
            return wantResult ? rhs : Value();
        }
        applyCompound(this, kind, element, rhs, &VM::binaryOp);
        return wantResult ? element : Value();
    }

    const std::int64_t arrayIdx = indexValue.asInt64();

    if (root.getType() == Value::Type::String) {
        // 文字列の疑似配列（区切り文字で分割した要素）への代入。
        const std::string delimiter = variableDelimiter(indexed->arrayName);
        Value result = rhs;
        if (kind != CK_Assign) {
            result = pseudoArrayElement(root.rawString(), delimiter, arrayIdx);
            applyCompound(this, kind, result, rhs, &VM::binaryOp);
        }
        if (auto modified = replacePseudoArrayElement(root.rawString(), delimiter, arrayIdx, result)) {
            root = *modified;
        }
        return wantResult ? result : Value();
    }

    if (arrayIdx <= std::numeric_limits<int>::max()) {
        if (root.getType() != Value::Type::Array) {
            // 配列でない変数（未定義・整数・実数）は、本家と同じく [VOID] の配列に直してから代入する。
            // 元の値は失われる。
            if (arrayIdx > 0x1000000) return Value();
            root = Value(Value::Array{Value()});
        }
        auto& elements = root.asArrayMutable();
        // 負の添字は埋めずに末尾へ追加する（本家 CValue::SetArrayValue）。
        const size_t position = arrayIdx < 0 ? elements.size() : static_cast<size_t>(arrayIdx);
        if (position > elements.size() && position - elements.size() > 0x1000000) return Value();
        if (kind == CK_Assign && rhs.isArray()) {
            // a[i] = (x, y) はその位置へ展開する。a[i] = IARRAY は要素の削除。
            Value result = wantResult ? rhs : Value();
            assignArrayElement(elements, position, std::move(rhs));
            return result;
        }
        if (kind == CK_ConcatAssign) {
            // a[i] ,= v は (a[i], v) を作ってその位置へ展開する（要素の直後へ挿入）。
            Value::Array combined;
            if (position < elements.size()) {
                const Value& current = elements[position];
                if (current.isArray()) combined = current.asArray();
                else combined.push_back(current);
            } else {
                combined.push_back(Value());
            }
            if (rhs.isArray()) {
                const auto& source = rhs.asArray();
                combined.insert(combined.end(), source.begin(), source.end());
            } else {
                combined.push_back(std::move(rhs));
            }
            Value combinedValue(std::move(combined));
            Value result = wantResult ? combinedValue : Value();
            assignArrayElement(elements, position, std::move(combinedValue));
            return result;
        }
        if (position >= elements.size()) elements.resize(position + 1);
        Value& element = elements[position];
        if (kind == CK_Assign) {
            if (wantResult) {
                element = rhs;
                return rhs;
            }
            element = std::move(rhs);
            return Value();
        }
        applyCompound(this, kind, element, rhs, &VM::binaryOp);
        return wantResult ? element : Value();
    }

    return Value();
}

Value VM::execCall(const AST::CallNode* call, bool wantResult) {
    const int kind = callKindOf(call);
    const auto& arguments = call->arguments;

    switch (kind) {
        case CK_ArrayLiteral: {
            // Create an array from the arguments
            // カンマ演算子は配列を作る。項が配列なら、その要素を並べて連結する（本家と同じ）。
            std::vector<Value> elements;
            elements.reserve(arguments.size());
            for (const auto& argNode : arguments) {
                Value item = exec(argNode.get());
                if (item.isArray()) {
                    const auto& source = item.asArray();
                    elements.insert(elements.end(), source.begin(), source.end());
                } else {
                    elements.push_back(std::move(item));
                }
            }
            return Value(std::move(elements));
        }

        case CK_BlockLiteral: {
            // `{ a -- b }` 形式。項をそのまま要素にする（配列は入れ子のまま）。
            std::vector<Value> elements;
            elements.reserve(arguments.size());
            for (const auto& argNode : arguments) {
                elements.push_back(exec(argNode.get()));
            }
            return Value(std::move(elements));
        }

        case CK_ArrayConcatAssign:
        case CK_PostInc:
        case CK_PostDec:
        case CK_PreInc:
        case CK_PreDec:
            if (kind == CK_ArrayConcatAssign || arguments.size() == 1) {
                return execAssignFamily(call, kind, wantResult);
            }
            break;

        case CK_RangeAssign:
        case CK_RangeConcatAssign:
            if (arguments.size() == 4) return execAssignFamily(call, kind, wantResult);
            break;

        case CK_Assign:
        case CK_PlusAssign:
        case CK_MinusAssign:
        case CK_StarAssign:
        case CK_SlashAssign:
        case CK_PercentAssign:
        case CK_ConcatAssign:
            if (arguments.size() == 2) return execAssignFamily(call, kind, wantResult);
            break;

        case CK_Range: {
            // Range/slice and string pseudo-array access: __range__(base, start, end[, delimiter])
            // YAYA syntax supports both:
            //   str[start, end]              -> inclusive code-point/array range
            //   str[index, "delimiter"]      -> delimiter-split pseudo-array element
            //   str[start, end, "delimiter"] -> delimiter-split range joined by delimiter
            // Bounds are clamped for safety; a negative start is treated as 0 and an end past
            // the size is treated as the last index.
            if (arguments.size() == 3 || arguments.size() == 4) {
                Value base = exec(arguments[0].get());
                int start = exec(arguments[1].get()).asInt();
                Value endValue = exec(arguments[2].get());

                // In YAYA, a string in the second bracket position is a delimiter,
                // not a numeric range endpoint. This is used by the SHIORI framework
                // itself (`_line[0, " SHIORI"]`) to split request lines.
                if (base.getType() == Value::Type::String &&
                    endValue.getType() == Value::Type::String) {
                    std::string delimiter = endValue.asString();
                    if (arguments.size() == 4) {
                        // The explicit third argument is the delimiter for a range.
                        delimiter = exec(arguments[3].get()).asString();
                    }
                    if (delimiter.empty()) delimiter = arrayDelimiter_;

                    const auto parts = splitPseudoArray(base.asString(), delimiter);
                    if (arguments.size() == 3) {
                        return (start >= 0 && start < static_cast<int>(parts.size()))
                            ? Value(parts[static_cast<size_t>(start)])
                            : Value(std::string());
                    }
                }

                int end = endValue.asInt();

                if (base.getType() == Value::Type::String) {
                    if (arguments.size() == 4) {
                        const Value delimiterValue = exec(arguments[3].get());
                        std::string delimiter = delimiterValue.asString();
                        if (delimiter.empty()) delimiter = arrayDelimiter_;
                        const auto parts = splitPseudoArray(base.asString(), delimiter);
                        if (start < 0) start = 0;
                        if (end < 0) return Value(std::string());
                        if (end < start) std::swap(start, end);
                        if (end >= static_cast<int>(parts.size())) {
                            end = static_cast<int>(parts.size()) - 1;
                        }
                        if (end < start) return Value(std::string());
                        std::string joined;
                        for (int i = start; i <= end; ++i) {
                            if (i != start) joined += delimiter;
                            joined += parts[static_cast<size_t>(i)];
                        }
                        return Value(std::move(joined));
                    }
                    // UTF-8-safe: slice by code points so CJK ranges are not cut mid-byte.
                    std::vector<uint32_t> cps = decodeUtf8(base.asString());
                    if (start < 0) start = 0;
                    if (end < 0) return Value(std::string(""));
                    if (end < start) std::swap(start, end);
                    if (end >= static_cast<int>(cps.size())) end = static_cast<int>(cps.size()) - 1;
                    if (end < start) return Value(std::string(""));
                    return Value(utf8Slice(cps, static_cast<size_t>(start),
                                           static_cast<size_t>(end - start + 1)));
                }
                if (base.getType() == Value::Type::Array) {
                    const auto& arr = base.asArray();
                    if (start < 0) start = 0;
                    if (end < 0) return Value(std::vector<Value>());
                    if (end < start) std::swap(start, end);
                    if (end >= static_cast<int>(arr.size())) end = static_cast<int>(arr.size()) - 1;
                    std::vector<Value> sub;
                    for (int i = start; i <= end; i++) sub.push_back(arr[static_cast<size_t>(i)]);
                    return Value(std::move(sub));
                }
            }
            return Value();
        }

        case CK_Index: {
            // Generic indexing on any expression: __index__(base, index)
            if (arguments.size() == 2) {
                Value base = exec(arguments[0].get());
                Value idxV = exec(arguments[1].get());
                int idx = idxV.asInt();

                if (base.getType() == Value::Type::Array) {
                    return base.arrayGet(static_cast<size_t>(idx));
                }
                if (base.getType() == Value::Type::Dictionary) {
                    const Value* element = base.dictFind(idxV);
                    return element ? *element : Value();
                }
                if (base.getType() == Value::Type::String) {
                    return pseudoArrayElement(base.asString(), ",", idxV.asInt64());
                }

                // Special handling if base was a variable named 'reference'
                if (arguments[0] && arguments[0]->type == AST::NodeType::Variable) {
                    const auto* varNode = static_cast<const AST::VariableNode*>(arguments[0].get());
                    if (varNode->name == "reference") {
                        if (idx >= 0 && idx < static_cast<int>(references_.size())) {
                            return references_[static_cast<size_t>(idx)];
                        }
                        return Value();
                    }
                }
            }
            return Value();
        }

        case CK_ESwap: {
            // E.Swap(&a, &b): YAYA の参照渡し（&）で2つの変数/配列要素を in-place 交換する。
            // 両引数が前置 '&' の参照であれば元の格納場所へ書き戻す。E.Swap は void。
            if (arguments.size() == 2) {
                auto refA = tryResolveReference(arguments[0].get());
                auto refB = tryResolveReference(arguments[1].get());
                if (refA && refB) {
                    Value va = readReference(*refA);
                    Value vb = readReference(*refB);
                    writeReference(*refA, vb);
                    writeReference(*refB, va);
                }
                return Value();
            }
            break;
        }

        default:
            break;
    }

    // 通常の関数呼び出し。前置 '&' の引数は値を渡した後、呼び出し先の
    // `_argv[index]` を呼び出し元の格納場所へ書き戻す参照フレームを作る。
    std::vector<Value> args;
    args.reserve(arguments.size());
    std::vector<ReferenceArgument> referenceArguments;
    for (size_t index = 0; index < arguments.size(); ++index) {
        const AST::Node* argNode = arguments[index].get();
        if (argNode && argNode->type == AST::NodeType::UnaryOp) {
            if (auto reference = tryResolveReference(argNode)) {
                args.push_back(readReference(*reference));
                referenceArguments.push_back(ReferenceArgument{index, *reference, std::nullopt});
                continue;
            }
        }
        if (argNode) {
            if (const Value* direct = peek(argNode)) {
                args.push_back(*direct);
                continue;
            }
        }
        args.push_back(exec(argNode));
    }

    if (kind == CK_SetDelim && args.size() >= 2) {
        const bool firstIsVariable = arguments.front() && arguments.front()->type == AST::NodeType::Variable;
        if (args[1].getType() != Value::Type::String) lastError_ = 9;
        else if (args[1].asString().empty()) lastError_ = 10;
        else if (!firstIsVariable) lastError_ = 11;
        else setVariableDelimiter(static_cast<const AST::VariableNode*>(arguments.front().get())->name,
                                  args[1].asString());
        return Value();
    }
    if (kind == CK_GetDelim && !args.empty()) {
        if (arguments.front() && arguments.front()->type == AST::NodeType::Variable) {
            return Value(variableDelimiter(static_cast<const AST::VariableNode*>(arguments.front().get())->name));
        }
        lastError_ = 18;
        return Value("");
    }
    if ((kind == CK_ArraySize || kind == CK_Any) && args.size() == 1 &&
        args[0].getType() == Value::Type::String) {
        if (arguments.front() && arguments.front()->type == AST::NodeType::Variable) {
            const auto* variable = static_cast<const AST::VariableNode*>(arguments.front().get());
            const auto parts = splitPseudoArray(args[0].asString(), variableDelimiter(variable->name));
            if (kind == CK_ArraySize) return Value(static_cast<int64_t>(parts.size()));
            lastSelectedIndex_ = -1;
            if (parts.empty()) return Value();
            std::uniform_int_distribution<size_t> choose(0, parts.size() - 1);
            const size_t index = choose(yaya_rng::engine());
            lastSelectedIndex_ = static_cast<int>(index);
            return Value(parts[index]);
        }
    }

    resolveCall(call->functionName, call->cache);
    if (call->cache.builtin) {
        return (*static_cast<const BuiltinFn*>(call->cache.builtin))(args);
    }
    if (call->cache.decls) {
        if (!referenceArguments.empty()) {
            pendingReferenceArguments_.push_back(std::move(referenceArguments));
        }
        return callUser(call->functionName,
                        *static_cast<std::vector<FunctionDecl>*>(call->cache.decls), std::move(args));
    }
    // 未定義の名前。SAORI の valueex 参照と警告は execute() に任せる。
    return execute(call->functionName, args);
}

Value VM::executeBlock(const std::vector<std::shared_ptr<AST::Node>>& statements) {
    std::vector<Value> areaCandidates;
    Value assembled;
    bool hasAssembled = false;

    auto selectArea = [&]() {
        if (areaCandidates.empty()) return;

        size_t chosen = 0;
        if (areaCandidates.size() > 1) {
            std::uniform_int_distribution<size_t> distribution(0, areaCandidates.size() - 1);
            chosen = distribution(yaya_rng::engine());
        }
        Value& selected = areaCandidates[chosen];
        if (!hasAssembled) {
            assembled = std::move(selected);
            hasAssembled = true;
        } else {
            assembled = Value(assembled.asString() + selected.asString());
        }
        areaCandidates.clear();
    };

    for (const auto& stmtPtr : statements) {
        const AST::Node* stmt = stmtPtr.get();
        if (!stmt) continue;

        tick();
        if (ctl_ == CtlStop) return Value();

        if (stmt->type == AST::NodeType::Combine) {
            selectArea();
            continue;
        }

        // A bare return returns the output accumulated in the current function
        // area, matching YAYA's `0; return` / `1; return` idiom.
        if (stmt->type == AST::NodeType::Return) {
            const auto* returnNode = static_cast<const AST::ReturnNode*>(stmt);
            if (returnNode->value) {
                Value explicitValue = exec(returnNode->value.get());
                if (ctl_ == CtlStop) return Value();
                if (!explicitValue.isVoid()) areaCandidates.push_back(std::move(explicitValue));
            }
            selectArea();
            ctlValue_ = hasAssembled ? std::move(assembled) : Value();
            ctl_ = CtlReturn;
            return Value();
        }

        Value v;
        bool suppressed = false;
        if (stmt->type == AST::NodeType::Call) {
            // 文として書かれた代入は結果を使わないので、値の複製を作らない。
            const auto* call = static_cast<const AST::CallNode*>(stmt);
            suppressed = isOutputSuppressed(stmt);
            v = execCall(call, !suppressed);
        } else {
            v = exec(stmt);
            suppressed = (stmt->type == AST::NodeType::Assignment ||
                          stmt->type == AST::NodeType::Void);
        }

        if (ctl_ != CtlNone) {
            if (ctl_ == CtlBreak) {
                // A break unwinds the branch without discarding already emitted candidates.
                if (!ctlValue_.isVoid()) areaCandidates.push_back(std::move(ctlValue_));
                selectArea();
                ctlValue_ = hasAssembled ? std::move(assembled) : Value();
            }
            return Value();
        }

        // 代入文と void 式は出力候補にならない（本家YAYA準拠）。
        if (!suppressed && !v.isVoid()) {
            areaCandidates.push_back(std::move(v));
        }
    }

    selectArea();
    return hasAssembled ? assembled : Value();
}

std::optional<VM::RefTarget> VM::tryResolveReference(const AST::Node* node) {
    if (!node || node->type != AST::NodeType::UnaryOp) return std::nullopt;
    const auto* unary = static_cast<const AST::UnaryOpNode*>(node);
    if (unary->opcode < 0) unary->opcode = classifyUnOp(unary->op);
    if (unary->opcode != U_Ref) return std::nullopt;

    // ArrayAccessNode is retained for the first index of a plain variable for
    // compatibility. Further indexes are represented by nested __index__ calls
    // from Parser::parsePrimary(), so collect the whole l-value chain before
    // evaluating any of its indexes.
    std::string rootName;
    std::vector<int> indices;
    std::function<bool(const AST::Node*)> collect = [&](const AST::Node* current) -> bool {
        if (!current) return false;
        if (current->type == AST::NodeType::Variable) {
            rootName = static_cast<const AST::VariableNode*>(current)->name;
            return true;
        }
        if (current->type == AST::NodeType::ArrayAccess) {
            const auto* acc = static_cast<const AST::ArrayAccessNode*>(current);
            rootName = acc->arrayName;
            indices.push_back(exec(acc->index.get()).asInt());
            return true;
        }
        if (current->type == AST::NodeType::Call) {
            const auto* call = static_cast<const AST::CallNode*>(current);
            if (callKindOf(call) == CK_Index && call->arguments.size() == 2) {
                if (!collect(call->arguments[0].get())) return false;
                indices.push_back(exec(call->arguments[1].get()).asInt());
                return true;
            }
        }
        return false;
    };

    if (!collect(unary->operand.get()) || rootName.empty()) return std::nullopt;

    const bool isLocal = rootName[0] == '_' && !localScopes_.empty();
    return RefTarget{
        rootName,
        indices,
        isLocal,
        isLocal ? localScopes_.size() - 1 : 0
    };
}

Value VM::readReference(const RefTarget& target) {
    Value v;
    if (target.isLocal) {
        if (target.localScopeIndex >= localScopes_.size()) return Value();
        const Value* found = localScopes_[target.localScopeIndex].values.find(
            yaya_names::intern(target.varName));
        if (!found) return Value();
        v = *found;
    } else {
        auto it = variables_.find(target.varName);
        if (it == variables_.end()) return Value();
        v = it->second;
    }

    for (int index : target.arrayIndices) {
        if (index < 0 || v.getType() != Value::Type::Array) return Value();
        v = v.arrayGet(static_cast<size_t>(index));
    }
    return v;
}

void VM::writeReference(const RefTarget& target, const Value& value) {
    Value* root = nullptr;
    if (target.isLocal) {
        if (target.localScopeIndex >= localScopes_.size()) return;
        auto& values = localScopes_[target.localScopeIndex].values;
        const int id = yaya_names::intern(target.varName);
        root = target.arrayIndices.empty() ? &values.slot(id) : values.find(id);
    } else if (target.arrayIndices.empty()) {
        root = &variables_[target.varName];
    } else {
        auto it = variables_.find(target.varName);
        if (it != variables_.end()) root = &it->second;
    }
    if (!root) return;

    if (target.arrayIndices.empty()) {
        *root = value;
        return;
    }

    // 添字の経路がすべて配列で、負の添字が無いことを先に確かめる（途中で失敗した
    // ときに一部だけ書き換えないため）。
    {
        const Value* cursor = root;
        for (size_t level = 0; level < target.arrayIndices.size(); ++level) {
            const int index = target.arrayIndices[level];
            if (index < 0 || !cursor || cursor->getType() != Value::Type::Array) return;
            if (level + 1 == target.arrayIndices.size()) break;
            cursor = cursor->arrayPtr(static_cast<size_t>(index));
        }
    }

    const Value copy = value; // value が書き込み先の配列の要素を指している場合に備える
    Value* container = root;
    for (size_t level = 0; level < target.arrayIndices.size(); ++level) {
        auto& elements = container->asArrayMutable();
        const size_t arrayIndex = static_cast<size_t>(target.arrayIndices[level]);
        if (arrayIndex >= elements.size()) elements.resize(arrayIndex + 1);
        if (level + 1 == target.arrayIndices.size()) {
            elements[arrayIndex] = copy;
            return;
        }
        container = &elements[arrayIndex];
    }
}

Value VM::callBuiltin(const std::string& name, const std::vector<Value>& args) {
    auto it = builtins_.find(name);
    if (it != builtins_.end()) {
        return it->second(args);
    }
    return Value();
}

// ---- スレッド（GIL）----

void VM::swapExecState(ExecState& state) {
    std::swap(localScopes_, state.localScopes);
    std::swap(recursion_depth_, state.recursionDepth);
    std::swap(functionDepth_, state.functionDepth);
    std::swap(execution_start_time_, state.executionStart);
    std::swap(embeddedHistory_, state.embeddedHistory);
    std::swap(pendingReferenceArguments_, state.pendingReferenceArguments);
    std::swap(ctl_, state.ctl);
    std::swap(ctlValue_, state.ctlValue);
    std::swap(tickBudget_, state.tickBudget);
    std::swap(lastSelectedIndex_, state.lastSelectedIndex);
    std::swap(lastOutputNum_, state.lastOutputNum);
    std::swap(reMatchStrings_, state.reMatchStrings);
    std::swap(reMatchPositions_, state.reMatchPositions);
    std::swap(reMatchLengths_, state.reMatchLengths);
    std::swap(lastError_, state.lastError);
    std::swap(lastErrorDesc_, state.lastErrorDesc);
}

void VM::acquireHost() {
    std::unique_lock<std::mutex> lock(gilMutex_);
    if (hostDepth_ > 0 && hostThread_ == std::this_thread::get_id()) {
        ++hostDepth_;
        return;
    }
    ++hostWaiting_;
    yieldRequested_.store(true, std::memory_order_relaxed);
    gilCv_.wait(lock, [this] { return !gilHeld_; });
    --hostWaiting_;
    if (hostWaiting_ == 0) yieldRequested_.store(false, std::memory_order_relaxed);
    gilHeld_ = true;
    hostThread_ = std::this_thread::get_id();
    hostDepth_ = 1;
}

void VM::releaseHost() {
    std::unique_lock<std::mutex> lock(gilMutex_);
    if (hostDepth_ > 1) {
        --hostDepth_;
        return;
    }
    hostDepth_ = 0;
    hostThread_ = std::thread::id();
    gilHeld_ = false;
    lock.unlock();
    gilCv_.notify_all();
}

void VM::workerAcquire(Worker* worker) {
    {
        std::unique_lock<std::mutex> lock(gilMutex_);
        const std::uint64_t ticket = nextTicket_++;
        ++workersWaiting_;
        gilCv_.wait(lock, [&] { return !gilHeld_ && hostWaiting_ == 0 && servingTicket_ == ticket; });
        ++servingTicket_;
        --workersWaiting_;
        gilHeld_ = true;
    }
    // ここからは実行権を持つ。自分の実行状態を VM に載せる。
    swapExecState(worker->state);
    activeWorker_ = worker;
}

void VM::workerRelease(Worker* worker) {
    // 実行状態を退避し、ホストの状態を VM に戻してから実行権を手放す。
    activeWorker_ = nullptr;
    swapExecState(worker->state);
    {
        std::lock_guard<std::mutex> lock(gilMutex_);
        gilHeld_ = false;
    }
    gilCv_.notify_all();
}

void VM::workerYield() {
    Worker* worker = activeWorker_;
    if (!worker) return;
    workerRelease(worker);
    workerAcquire(worker);
}

void VM::waitReleased(std::int64_t ms, const std::function<bool()>& pred) {
    using clock = std::chrono::steady_clock;
    const bool bounded = ms >= 0;
    const auto deadline = clock::now() + std::chrono::milliseconds(bounded ? ms : 0);
    Worker* worker = activeWorker_;
    const bool isHost = worker == nullptr;

    // 実行権を手放す。
    int savedDepth = 0;
    if (isHost) {
        std::lock_guard<std::mutex> lock(gilMutex_);
        savedDepth = hostDepth_;
        hostDepth_ = 0;
        hostThread_ = std::thread::id();
        gilHeld_ = false;
    } else {
        workerRelease(worker);
    }
    gilCv_.notify_all();

    {
        std::unique_lock<std::mutex> lock(gilMutex_);
        auto done = [&] {
            if (pred && pred()) return true;
            if (!isHost && worker->stopRequested.load(std::memory_order_relaxed)) return true;
            return false;
        };
        if (bounded) gilCv_.wait_until(lock, deadline, done);
        else gilCv_.wait(lock, done);
    }

    // 実行権を取り直す。
    if (isHost) {
        std::unique_lock<std::mutex> lock(gilMutex_);
        ++hostWaiting_;
        yieldRequested_.store(true, std::memory_order_relaxed);
        gilCv_.wait(lock, [this] { return !gilHeld_; });
        --hostWaiting_;
        if (hostWaiting_ == 0) yieldRequested_.store(false, std::memory_order_relaxed);
        gilHeld_ = true;
        hostThread_ = std::this_thread::get_id();
        hostDepth_ = savedDepth;
    } else {
        workerAcquire(worker);
    }
}

void VM::workerMain(Worker* worker) {
    workerAcquire(worker);
    Value result;
    int status = 1;
    try {
        result = execute(worker->functionName, worker->args);
    } catch (const std::exception& error) {
        std::cerr << "[VM] worker thread " << worker->id << " failed: " << error.what() << std::endl;
        status = 3;
    } catch (...) {
        status = 3;
    }
    if (status == 1 && (ctl_ == CtlStop || worker->stopRequested.load(std::memory_order_relaxed))) {
        status = 2;
    }
    ctl_ = CtlNone;
    ctlValue_ = Value();
    while (!localScopes_.empty()) popLocalScope();
    recursion_depth_ = 0;
    pendingReferenceArguments_.clear();

    // 終了記録は実行権を持ったまま書く（THREADSTATE などと競合しない）。
    worker->result = (status == 1) ? std::move(result) : Value();
    worker->args.clear();
    worker->status = status;
    worker->finished = true;
    finishedOrder_.push_back(worker->id);
    workerRelease(worker);
}

void* VM::workerEntry(void* context) {
    // 記録が THREADCLOSE で捨てられても、スレッドが終わるまで実体を保つ。
    auto* holder = static_cast<std::pair<VM*, std::shared_ptr<Worker>>*>(context);
    VM* vm = holder->first;
    std::shared_ptr<Worker> worker = std::move(holder->second);
    delete holder;
    vm->workerMain(worker.get());
    return nullptr;
}

int VM::startWorker(const std::string& functionName, std::vector<Value>&& args) {
    if (unloading_) return -3;
    pruneFinishedWorkers();
    int live = 0;
    for (const auto& entry : workers_) {
        if (!entry.second->finished) ++live;
    }
    if (live >= 32) return -2;
    if (!hasFunction(functionName)) return -1;

    auto worker = std::make_shared<Worker>();
    worker->id = nextWorkerId_++;
    worker->functionName = functionName;
    worker->args = std::move(args);

    pthread_attr_t attributes;
    if (pthread_attr_init(&attributes) != 0) return -4;
    pthread_attr_setstacksize(&attributes, 64u * 1024u * 1024u);
    auto* holder = new std::pair<VM*, std::shared_ptr<Worker>>(this, worker);
    const int rc = pthread_create(&worker->thread, &attributes, &VM::workerEntry, holder);
    pthread_attr_destroy(&attributes);
    if (rc != 0) {
        delete holder;
        return -4;
    }
    worker->started = true;
    workers_[worker->id] = worker;
    return worker->id;
}

void VM::joinWorkerThread(Worker& worker) {
    if (!worker.started) return;
    pthread_join(worker.thread, nullptr);
    worker.started = false;
}

void VM::pruneFinishedWorkers() {
    // 捨てるよう頼まれた終了済みスレッドと、256 件を超えた古い終了記録を消す。
    for (auto it = workers_.begin(); it != workers_.end();) {
        Worker* worker = it->second.get();
        if (worker->finished && worker->closeWhenFinished) {
            joinWorkerThread(*worker);
            finishedOrder_.erase(std::remove(finishedOrder_.begin(), finishedOrder_.end(), worker->id),
                                 finishedOrder_.end());
            it = workers_.erase(it);
        } else {
            ++it;
        }
    }
    while (finishedOrder_.size() > 256) {
        const int id = finishedOrder_.front();
        finishedOrder_.erase(finishedOrder_.begin());
        const auto found = workers_.find(id);
        if (found != workers_.end() && found->second->finished) {
            joinWorkerThread(*found->second);
            workers_.erase(found);
        }
    }
}

void VM::stopAllWorkers(int timeoutMs) {
    // 待っている間に表が書き換わっても安全なよう、対象を写し取ってから待つ。
    std::vector<std::shared_ptr<Worker>> running;
    for (auto& entry : workers_) {
        if (!entry.second->finished) running.push_back(entry.second);
    }
    if (!running.empty()) {
        {
            std::lock_guard<std::mutex> lock(gilMutex_);
            for (auto& worker : running) worker->stopRequested.store(true, std::memory_order_relaxed);
        }
        gilCv_.notify_all();
        waitReleased(timeoutMs, [&running] {
            for (const auto& worker : running) {
                if (!worker->finished) return false;
            }
            return true;
        });
    }
    for (auto& entry : workers_) {
        Worker* worker = entry.second.get();
        if (!worker->started) continue;
        if (worker->finished) {
            joinWorkerThread(*worker);
        } else {
            // 止まらないスレッドは見捨てて進む（システム関数の実行中など）。
            std::cerr << "[VM] worker thread " << worker->id << " did not stop in time" << std::endl;
            pthread_detach(worker->thread);
            worker->started = false;
        }
    }
}

VM::~VM() {
    if (workers_.empty()) return;
    acquireHost();
    unloading_ = true;
    stopAllWorkers(5000);
    bool abandoned = false;
    for (const auto& entry : workers_) {
        if (!entry.second->finished) abandoned = true;
    }
    if (abandoned) {
        // 見捨てたスレッドは実行権を取り戻せないまま眠らせる（VM のメンバへ触れさせない）。
        // 実行権は返さず、記録も解放しない。
        for (auto& entry : workers_) new std::shared_ptr<Worker>(entry.second);
        return;
    }
    releaseHost();
}

std::string VM::saoriModuleKey(std::string name) const {
    std::replace(name.begin(), name.end(), '\\', '/');
    std::filesystem::path path(name);
    if (!path.is_absolute() && !ghostRootPath_.empty()) path = std::filesystem::path(ghostRootPath_) / path;
    name = path.lexically_normal().generic_string();
    std::transform(name.begin(), name.end(), name.begin(),
                   [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
    if (name.size() > 4 && name.compare(name.size() - 4, 4, ".dll") == 0) name.resize(name.size() - 4);
    return name;
}

std::string VM::saoriRequestCharset(const std::string& module, const std::string& fallback) const {
    const auto setting = saoriModuleCharsets_.find(saoriModuleKey(module));
    if (setting != saoriModuleCharsets_.end()) return setting->second;
    return saoriCharset_.empty() ? fallback : saoriCharset_;
}

namespace {

bool variableFilePresent(const std::string& path) {
    std::error_code error;
    const auto status = std::filesystem::symlink_status(path, error);
    return error ? error != std::errc::no_such_file_or_directory : std::filesystem::exists(status);
}

std::optional<std::string> readVariableBytes(const std::string& path) {
    const int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return std::nullopt;
    struct stat status{};
    if (fstat(fd, &status) != 0 || !S_ISREG(status.st_mode)) {
        close(fd);
        return std::nullopt;
    }
    std::unique_ptr<FILE, decltype(&fclose)> stream(fdopen(fd, "rb"), fclose);
    if (!stream) {
        close(fd);
        return std::nullopt;
    }
    std::string bytes;
    char buffer[16384];
    while (const auto length = fread(buffer, 1, sizeof(buffer), stream.get())) {
        bytes.append(buffer, length);
    }
    if (ferror(stream.get())) return std::nullopt;
    return bytes;
}

std::optional<Value> decodeOurinVariable(const nlohmann::json& record) {
    if (!record.is_object() || !record.contains("t") || !record["t"].is_string()) return std::nullopt;
    const auto& type = record["t"].get_ref<const std::string&>();
    if (type == "v") return Value();
    if (!record.contains("v")) return std::nullopt;
    const auto& value = record["v"];
    if (type == "s" && value.is_string()) return Value(value.get<std::string>());
    if (type == "i" && value.is_number_integer()) {
        if (value.is_number_unsigned() &&
            value.get<std::uint64_t>() > std::numeric_limits<std::int64_t>::max()) return std::nullopt;
        return Value(value.get<std::int64_t>());
    }
    if (type == "r" && value.is_number()) return Value(value.get<double>());
    if (type == "a" && value.is_array()) {
        std::vector<Value> entries;
        entries.reserve(value.size());
        for (const auto& item : value) {
            auto decoded = decodeOurinVariable(item);
            if (!decoded) return std::nullopt;
            entries.push_back(std::move(*decoded));
        }
        return Value(entries);
    }
    if (type == "d" && value.is_object()) {
        std::map<std::string, Value> entries;
        for (const auto& [key, item] : value.items()) {
            auto decoded = decodeOurinVariable(item);
            if (!decoded) return std::nullopt;
            entries.emplace(key, std::move(*decoded));
        }
        return Value(entries);
    }
    return std::nullopt;
}

std::optional<yaya::OfficialSavedVariables> decodeOurinVariables(const std::string& bytes) {
    auto saved = nlohmann::json::parse(bytes, nullptr, false);
    if (!saved.is_object()) return std::nullopt;
    yaya::OfficialSavedVariables records;
    for (const auto& [key, record] : saved.items()) {
        auto value = decodeOurinVariable(record);
        if (!value || (record.contains("delimiter") && !record["delimiter"].is_string()) ||
            (record.contains("callbacks") && !record["callbacks"].is_string())) return std::nullopt;
        records.emplace(key, yaya::OfficialSavedVariable{std::move(*value),
            record.value("delimiter", ","), record.value("callbacks", "")});
    }
    return records;
}

nlohmann::json encodeOurinVariable(const Value& value) {
    switch (value.getType()) {
        case Value::Type::String: return {{"t", "s"}, {"v", value.asString()}};
        case Value::Type::Integer: return {{"t", "i"}, {"v", value.asInt64()}};
        case Value::Type::Real:
            if (!std::isfinite(value.asReal())) throw std::domain_error("Nonfinite value in JSON save");
            return {{"t", "r"}, {"v", value.asReal()}};
        case Value::Type::Array: {
            auto entries = nlohmann::json::array();
            for (const auto& item : value.asArray()) entries.push_back(encodeOurinVariable(item));
            return {{"t", "a"}, {"v", std::move(entries)}};
        }
        case Value::Type::Dictionary: {
            auto entries = nlohmann::json::object();
            for (const auto& [key, item] : value.asDict()) entries[key] = encodeOurinVariable(item);
            return {{"t", "d"}, {"v", std::move(entries)}};
        }
        default: return {{"t", "v"}};
    }
}

std::string encodeOurinVariables(const yaya::OfficialSavedVariables& records) {
    auto saved = nlohmann::json::object();
    for (const auto& [key, entry] : records) {
        auto record = encodeOurinVariable(entry.value);
        if (entry.delimiter != ",") record["delimiter"] = entry.delimiter;
        if (!entry.callbacks.empty()) record["callbacks"] = entry.callbacks;
        saved[key] = std::move(record);
    }
    return saved.dump();
}

enum class SavedVariableFormat { ourinJSON, officialPlain, officialEncoded };

struct SavedVariableFile {
    SavedVariableFormat format;
    std::string path;
    std::string bytes;
    yaya::OfficialSavedVariables records;
};

std::optional<SavedVariableFile> readVariableFile(const std::string& path, bool preferEncoded,
                                                  const std::string& oldCharset) {
    auto plain = readVariableBytes(path);
    if (plain) {
        if (auto json = decodeOurinVariables(*plain)) {
            return SavedVariableFile{SavedVariableFormat::ourinJSON, path, std::move(*plain), std::move(*json)};
        }
    }
    const auto encodedPath = path + ".ays";
    const bool encoded = (preferEncoded || (!plain && !variableFilePresent(path))) &&
                         variableFilePresent(encodedPath);
    auto bytes = encoded ? readVariableBytes(encodedPath) : std::move(plain);
    if (!bytes) return std::nullopt;
    auto records = yaya::decodeOfficialVariables(*bytes, encoded, oldCharset);
    if (!records) return std::nullopt;
    return SavedVariableFile{encoded ? SavedVariableFormat::officialEncoded : SavedVariableFormat::officialPlain,
                             encoded ? encodedPath : path, std::move(*bytes), std::move(*records)};
}

bool replaceVariableFile(const std::string& path, const std::string& data, bool createOnly) {
    std::string temporary = path + ".tmp.XXXXXX";
    const int fd = mkstemp(temporary.data());
    if (fd < 0) return false;
    auto* stream = fdopen(fd, "wb");
    if (!stream) {
        close(fd);
        unlink(temporary.c_str());
        return false;
    }
    const bool written = fwrite(data.data(), 1, data.size(), stream) == data.size();
    const bool flushed = !createOnly || (written && fflush(stream) == 0 && fsync(fd) == 0);
    const bool closed = fclose(stream) == 0;
    if (written && flushed && closed) {
        if (createOnly) {
            const bool created = link(temporary.c_str(), path.c_str()) == 0;
            unlink(temporary.c_str());
            return created;
        }
        if (rename(temporary.c_str(), path.c_str()) == 0) return true;
    }
    unlink(temporary.c_str());
    return false;
}

bool preserveOfficialSave(const SavedVariableFile& file, const std::string& oldCharset) {
    const auto backup = file.path + ".ourin-original";
    if (!variableFilePresent(backup) && replaceVariableFile(backup, file.bytes, true)) return true;
    // Another session may already have archived the initial version.
    const auto original = readVariableBytes(backup);
    return original && yaya::decodeOfficialVariables(*original,
        file.format == SavedVariableFormat::officialEncoded, oldCharset).has_value();
}

} // namespace

std::string VM::defaultVariablePath() const {
    if (!configuredSavePath_.empty()) return configuredSavePath_;
    // persistence_config が無いときは、ホストが渡した旧来の save_file を使う。
    if (!saveFilePath_.empty()) return saveFilePath_;
    if (ghostRootPath_.empty()) return {};
    return (std::filesystem::path(ghostRootPath_) / "yaya_variable.cfg").lexically_normal().string();
}

std::string VM::variableFilePath(const std::string& name) const {
    if (name.empty()) return defaultVariablePath();
    if (name.find("..") != std::string::npos || name.find('\0') != std::string::npos) return {};
    std::string relative = name;
    std::replace(relative.begin(), relative.end(), '\\', '/');
    if (relative.front() == '/') return {};
    const auto path = (std::filesystem::path(ghostRootPath_) / relative).lexically_normal();
    if (!ghostRootPath_.empty()) {
        std::error_code error;
        const auto root = std::filesystem::weakly_canonical(ghostRootPath_, error);
        if (error) return {};
        const auto parent = std::filesystem::weakly_canonical(path.parent_path(), error);
        if (error || std::mismatch(root.begin(), root.end(), parent.begin(), parent.end()).first != root.end()) {
            return {};
        }
    }
    return path.string();
}

std::string VM::saveSetting(const std::string& name, const char* fallback) const {
    const auto setting = settings_.find(name);
    return setting == settings_.end() ? fallback : setting->second.asString();
}

void VM::configureDefaultPersistence(bool autoSave, bool encodedSave, std::string saveCharset,
                                     std::string oldSaveCharset, std::string preferredDefaultSavePath) {
    // Older Ourin releases always put the default save beside the dictionaries.
    // Keep that file as the migration source when the module selects a different path.
    const auto previous = (std::filesystem::path(ghostRootPath_) / "yaya_variable.cfg").lexically_normal();
    configuredSavePath_ = std::move(preferredDefaultSavePath);
    legacyDefaultSavePath_.clear();
    if (!configuredSavePath_.empty() && !ghostRootPath_.empty() && previous != configuredSavePath_) {
        legacyDefaultSavePath_ = previous.string();
    }
    hasSaveConfiguration_ = true;
    settings_["save.auto"] = Value(autoSave ? "on" : "off");
    settings_["save.encode"] = Value(encodedSave ? "on" : "off");
    settings_["charset.save"] = Value(saveCharset);
    settings_["charset.save.old"] = Value(oldSaveCharset);
    restoreVariableFile("");
}

void VM::saveDefaultVariablesAutomatically() {
    if (hasSaveConfiguration_ ? saveSetting("save.auto", "on") != "off" : unconfiguredPersistence_) {
        saveVariableFile("");
    }
}

bool VM::saveVariableFile(const std::string& name) {
    const auto full = variableFilePath(name);
    if (full.empty() || (defaultSaveBlocked_ && full == defaultVariablePath())) return false;
    try {
        const bool preferEncoded = saveSetting("save.encode", "off") == "on";
        const auto oldCharset = saveSetting("charset.save.old", "Shift_JIS");
        const auto current = readVariableFile(full, preferEncoded, oldCharset);
        if (!current && (variableFilePresent(full) || variableFilePresent(full + ".ays"))) return false;

        const bool official = !current || current->format != SavedVariableFormat::ourinJSON;
        const bool currentIsOfficial = current && current->format != SavedVariableFormat::ourinJSON;
        bool encoded = official && (preferEncoded ||
                       (current && current->format == SavedVariableFormat::officialEncoded));
        auto target = encoded ? full + ".ays" : full;
        bool replacing = current && current->path == target;
        const std::set<std::string> excluded(tempVarNames_.begin(), tempVarNames_.end());
        yaya::OfficialSavedVariables saved;
        for (const auto& [key, value] : variables_) {
            if (excluded.count(key)) continue;
            const auto attributes = savedVariableAttributes_.find(key);
            saved.emplace(key, yaya::OfficialSavedVariable{value,
                attributes == savedVariableAttributes_.end() ? "," : attributes->second.delimiter,
                attributes == savedVariableAttributes_.end() ? "" : attributes->second.callbacks});
        }
        auto bytes = official ? yaya::encodeOfficialVariables(saved, encoded, saveSetting("charset.save", "UTF-8"))
                              : std::optional(encodeOurinVariables(saved));
        if (!bytes && official) {
            // 公式形式で表せない値（保存文字コードの CP932 と往復できない「〜」や絵文字、
            // 公式形式の名前規則に合わない変数名）があっても、変数全体を失わないよう
            // 無損失の Ourin 形式で保存する。読込時は同じパスの Ourin 形式が優先される。
            // 元の公式セーブは置き換える前に .ourin-original へ退避する。
            bytes = encodeOurinVariables(saved);
            encoded = false;
            target = full;
            replacing = current && current->path == target;
            if (currentIsOfficial && !preserveOfficialSave(*current, oldCharset)) return false;
        }
        if (!bytes) return false;
        if (replacing) {
            if (*bytes == current->bytes) return true;
            if (currentIsOfficial && !preserveOfficialSave(*current, oldCharset)) return false;
            const auto latest = readVariableBytes(target);
            if (!latest || *latest != current->bytes) return false;
        }
        return replaceVariableFile(target, *bytes, !replacing);
    } catch (const std::exception&) {
        return false;
    }
}

bool VM::restoreVariableFile(const std::string& name) {
    const auto full = variableFilePath(name);
    if (full.empty()) return false;
    const bool migrating = name == "aya5_variable.cfg" || name == "aya_variable.cfg";
    try {
        const auto preferEncoded = saveSetting("save.encode", "off") == "on";
        auto source = full;
        if (name.empty() && !legacyDefaultSavePath_.empty() &&
            !variableFilePresent(full) && !variableFilePresent(full + ".ays")) {
            source = legacyDefaultSavePath_;
        }
        auto saved = readVariableFile(source, preferEncoded, saveSetting("charset.save.old", "Shift_JIS"));
        if (source != full) {
            for (const auto& path : {source, source + ".ays"}) {
                if (variableFilePresent(path)) {
                    migrationSources_.insert(path);
                    if (!saved) defaultSaveBlocked_ = true;
                }
            }
        }
        if (migrating) {
            if (variableFilePresent(full)) migrationSources_.insert(full);
            if (variableFilePresent(full + ".ays")) migrationSources_.insert(full + ".ays");
            if (!saved && (migrationSources_.count(full) || migrationSources_.count(full + ".ays"))) {
                const auto defaultPath = defaultVariablePath();
                if (!variableFilePresent(defaultPath) && !variableFilePresent(defaultPath + ".ays")) {
                    defaultSaveBlocked_ = true;
                }
            }
        }
        if (!saved) return false;
        if (saved->format == SavedVariableFormat::officialEncoded) settings_["save.encode"] = Value("on");
        for (auto& [key, entry] : saved->records) {
            variables_[key] = std::move(entry.value);
            if (entry.delimiter != "," || !entry.callbacks.empty()) {
                savedVariableAttributes_[key] = {std::move(entry.delimiter), std::move(entry.callbacks)};
            } else {
                savedVariableAttributes_.erase(key);
            }
        }
        return true;
    } catch (const std::exception&) {
        return false;
    }
}

void VM::registerBuiltins() {
    // RAND(max) or RAND(array) - Returns a random number from 0 to max-1, or random element from array
    builtins_["RAND"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);

        // If argument is an array, return a random element
        if (args[0].getType() == Value::Type::Array) {
            size_t size = args[0].arraySize();
            if (size == 0) return Value();
            std::uniform_int_distribution<> dis(0, static_cast<int>(size) - 1);
            return args[0].arrayGet(dis(yaya_rng::engine()));
        }

        // Otherwise, treat as integer max value
        const std::int64_t max = args[0].asInt64();
        if (max <= 0) return Value(0);
        if (max > std::numeric_limits<int>::max()) {
            std::uniform_int_distribution<std::int64_t> wide(0, max - 1);
            return Value(wide(yaya_rng::engine()));
        }
        std::uniform_int_distribution<> dis(0, static_cast<int>(max) - 1);
        return Value(dis(yaya_rng::engine()));
    };
    
    // STRLEN(str) - 文字列の長さ（UTF-8 コードポイント数）を返す
    builtins_["STRLEN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        return Value(static_cast<int>(utf8Length(args[0].asString())));
    };
    
    // SPRINTF retains the legacy Ourin percent-format extension.
    builtins_["SPRINTF"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(formatPrintf(args[0].asString(), args, 1));
    };

    builtins_["STRFORM"] = [](const std::vector<Value>& args) -> Value {
        const bool packed = args.size() == 1 && args[0].isArray();
        const auto& parts = packed ? args[0].asArray() : args;
        if (parts.empty()) return Value();
        if (parts[0].getType() != Value::Type::String) return parts[0];
        const auto format = parts[0].asString();
        // AYASAORI passes a single argument array and uses YAYA's '$'
        // conversions. The legacy printf extension only applies to scalars.
        if (packed || format.find('$') != std::string::npos) return Value(formatStrform(format, parts));
        return Value(formatPrintf(format, parts, 1));
    };
    
    // GETTIME[index] - Get current time component
    // GETTIME([sec[, timezone]]) - 日時を汎用配列で返す（YAYA 準拠）。
    // [0]年 [1]月 [2]日 [3]曜日(0=日) [4]時 [5]分 [6]秒 [7]年内経過日数(1/1=0) [8]夏時間フラグ
    // sec 省略時は現在時刻。timezone 指定は未対応で、常に OS のローカルタイムで求める。
    builtins_["GETTIME"] = [](const std::vector<Value>& args) -> Value {
        std::time_t t = args.empty() ? std::time(nullptr) : static_cast<std::time_t>(args[0].asInt());
        std::tm local{};
        if (localtime_r(&t, &local) == nullptr) return Value(-1);
        return Value(std::vector<Value>{
            Value(local.tm_year + 1900),
            Value(local.tm_mon + 1),
            Value(local.tm_mday),
            Value(local.tm_wday),
            Value(local.tm_hour),
            Value(local.tm_min),
            Value(local.tm_sec),
            Value(local.tm_yday),
            Value(local.tm_isdst > 0 ? 1 : 0)
        });
    };
    
    // ISVAR(varname) - Check if variable exists
    builtins_["ISVAR"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string varName = args[0].asString();
        return Value(variables_.find(varName) != variables_.end() ? 1 : 0);
    };
    
    // ISFUNC distinguishes user functions (1) from built-in functions (2).
    // AYA SAORI wrappers use this to dispatch FSIZE to the user function fsize.
    builtins_["ISFUNC"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        const auto name = args[0].asString();
        if (builtins_.find(name) != builtins_.end()) return Value(2);
        return Value(hasFunction(name) ? 1 : 0);
    };
    
    // EVAL(funcname) - Execute a function by name
    builtins_["EVAL"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value();

        // EVAL can work in multiple modes:
        // 1. EVAL("functionName") - call a function with no args
        // 2. EVAL("functionName", arg1, arg2, ...) - call a function with args
        // 3. EVAL("expression") - parse and evaluate an expression/statement

        std::string firstArg = args[0].asString();

        // If there are additional arguments, definitely a function call
        if (args.size() > 1) {
            std::vector<Value> funcArgs;
            for (size_t i = 1; i < args.size(); i++) {
                funcArgs.push_back(args[i]);
            }
            return execute(firstArg, funcArgs);
        }

        // Single argument: Try as function call first, then as expression
        // Check if it's a known function name
        if (hasFunction(firstArg) ||
            builtins_.find(firstArg) != builtins_.end()) {
            return execute(firstArg, {});
        }

        // Check if the string looks like a simple identifier (potential function name)
        // YAYA function names can contain dots (e.g., SHIORI3FW.ResetAITalkInterval)
        bool looksLikeIdentifier = !firstArg.empty();
        for (char c : firstArg) {
            if (!std::isalnum(static_cast<unsigned char>(c)) && c != '_' && c != '.') {
                looksLikeIdentifier = false;
                break;
            }
        }

        if (looksLikeIdentifier) {
            Value variableValue = getVariable(firstArg);
            if (!variableValue.isVoid()) {
                return variableValue;
            }
        }

        if (looksLikeIdentifier) {
            // Try to execute as function name, even if not found
            // This handles cases where functions are called before being fully registered
            try {
                return execute(firstArg, {});
            } catch (...) {
                // Function doesn't exist, fall through to expression parsing
            }
        }

        // Not a function name, parse and evaluate as an expression/statement body.
        // Parser::parse() expects top-level dictionary functions, so wrap the
        // snippet in a temporary function and execute its body in the current VM
        // context. This keeps YAYA idioms like EVAL('"text %(var)"') working.
        try {
            const auto fn = parseSnippet(firstArg);
            Value result;
            if (fn) {
                result = executeBlock(fn->body);
                if (ctl_ == CtlReturn) {
                    // EVAL した断片の中の return は、断片の値として返す。
                    result = std::move(ctlValue_);
                    ctlValue_ = Value();
                    ctl_ = CtlNone;
                }
            }
            return result;
        } catch (const std::exception& e) {
            // If parsing fails, might be an undefined function - return void
            std::cerr << "[EVAL] Failed to evaluate: \"" << firstArg << "\" - " << e.what() << std::endl;
            return Value();
        }
    };

    // E.EvalEmbedValue(str) - Emily/AYA helper: expand %(expr) fragments in SakuraScript.
    builtins_["E.EvalEmbedValue"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(std::string(""));
        const std::string input = args[0].asString();
        std::string output;
        size_t pos = 0;

        auto findExpressionEnd = [](const std::string& s, size_t start) -> size_t {
            int depth = 1;
            char quote = '\0';
            for (size_t i = start; i < s.size(); i++) {
                char c = s[i];
                if (quote != '\0') {
                    if (c == quote) quote = '\0';
                    continue;
                }
                if (c == '\'' || c == '"') {
                    quote = c;
                } else if (c == '(') {
                    depth++;
                } else if (c == ')') {
                    depth--;
                    if (depth == 0) return i;
                }
            }
            return std::string::npos;
        };

        while (pos < input.size()) {
            size_t marker = input.find("%(", pos);
            if (marker == std::string::npos) {
                output += input.substr(pos);
                break;
            }

            output += input.substr(pos, marker - pos);
            size_t exprStart = marker + 2;
            size_t exprEnd = findExpressionEnd(input, exprStart);
            if (exprEnd == std::string::npos) {
                output += input.substr(marker);
                break;
            }

            std::string expr = input.substr(exprStart, exprEnd - exprStart);
            output += callBuiltin("EVAL", {Value(expr)}).asString();
            pos = exprEnd + 1;
        }

        return Value(output);
    };
    
    // ARRAYSIZE(arr) - Get array size
    builtins_["ARRAYSIZE"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        if (args[0].getType() == Value::Type::Array) {
            return Value(static_cast<int>(args[0].arraySize()));
        }
        if (args[0].getType() == Value::Type::String) {
            return Value(static_cast<int64_t>(splitPseudoArray(args[0].asString(), ",").size()));
        }
        // 整数・実数は 1 要素、VOID は 0（YAYA）。
        if (args[0].getType() == Value::Type::Integer || args[0].getType() == Value::Type::Real) {
            return Value(1);
        }
        return Value(0);
    };
    
    // IARRAY - Create empty array
    builtins_["IARRAY"] = [](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value(std::vector<Value>());
    };
    
    // ===== Type Conversion Functions =====
    
    // TOINT(value) - Convert to integer
    builtins_["TOINT"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        return Value(args[0].asInt64());   // YAYA の整数は 64bit
    };
    
    // TOSTR(value) - Convert to string
    builtins_["TOSTR"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(args[0].asString());
    };
    
    // TOREAL(value) - Convert to real (floating-point)
    builtins_["TOREAL"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(args[0].asReal());
    };
    
    // GETTYPE(value) - YAYA 標準の型コードを返す（0=void,1=int,2=real,3=string,4=array,5=dict）
    builtins_["GETTYPE"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        switch (args[0].getType()) {
            case Value::Type::Void: return Value(0);
            case Value::Type::Integer: return Value(1);
            case Value::Type::Real: return Value(2);
            case Value::Type::String: return Value(3);
            case Value::Type::Array: return Value(4);
            case Value::Type::Dictionary: return Value(5);
            default: return Value(0);
        }
    };
    
    // CVINT, CVSTR, CVREAL - Aliases for TOINT, TOSTR, TOREAL
    builtins_["CVINT"] = builtins_["TOINT"];
    builtins_["CVSTR"] = builtins_["TOSTR"];
    builtins_["CVREAL"] = builtins_["TOREAL"];
    
    // ===== String Operations =====
    
    // TOUPPER(str) - Convert to uppercase
    builtins_["TOUPPER"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string str = args[0].asString();
        for (char& c : str) {
            c = std::toupper(c);
        }
        return Value(str);
    };
    
    // TOLOWER(str) - Convert to lowercase
    builtins_["TOLOWER"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string str = args[0].asString();
        for (char& c : str) {
            c = std::tolower(c);
        }
        return Value(str);
    };
    
    // STRSTR(haystack, needle, [start]) - Find substring position (-1 if not found)
    // Optional third parameter specifies starting position for search
    builtins_["STRSTR"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(-1);
        std::string haystack = args[0].asString();
        std::string needle = args[1].asString();

        // Optional start position (default: 0). 開始位置と戻り値は文字単位（YAYA 準拠）。
        int start = (args.size() >= 3) ? args[2].asInt() : 0;

        // Validate start position - allow start == length (search from end)
        if (start < 0 || start > static_cast<int>(utf8Length(haystack))) {
            return Value(-1);
        }

        // Search from start position
        size_t pos = haystack.find(needle, utf8ByteIndexFromChar(haystack, static_cast<size_t>(start)));
        int result = (pos == std::string::npos ? -1 : static_cast<int>(utf8CharIndexFromByte(haystack, pos)));

        // Debug logging for troubleshooting infinite loops
        static int call_count = 0;
        if (yayaTraceEnabled() && (++call_count <= 20 || call_count % 10 == 0)) {
            std::string hay_preview = haystack.length() > 50 ?
                haystack.substr(0, 47) + "..." : haystack;
            std::cerr << "[STRSTR #" << call_count << "] "
                      << "haystack=\"" << hay_preview << "\" (len=" << haystack.length() << ")"
                      << ", needle=\"" << needle << "\""
                      << ", start=" << start
                      << " => " << result << std::endl;
        }

        return Value(result);
    };
    
    // SUBSTR(str, pos, len) - 部分文字列を抽出（pos/len は UTF-8 文字単位、0 始まり）
    builtins_["SUBSTR"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value("");
        std::string str = args[0].asString();
        std::vector<uint32_t> cps = decodeUtf8(str);
        int clen = static_cast<int>(cps.size());
        int pos = args[1].asInt();
        if (pos < 0 || pos >= clen) return Value("");

        int len = (args.size() >= 3) ? args[2].asInt() : (clen - pos);
        if (len < 0) return Value("");

        return Value(utf8Slice(cps, static_cast<size_t>(pos), static_cast<size_t>(len)));
    };
    
    // REPLACE(str, old, new) - Replace all occurrences
    builtins_["REPLACE"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 3) return Value("");
        std::string str = args[0].asString();
        std::string oldStr = args[1].asString();
        std::string newStr = args[2].asString();
        
        if (oldStr.empty()) return Value(str);
        
        size_t pos = 0;
        while ((pos = str.find(oldStr, pos)) != std::string::npos) {
            str.replace(pos, oldStr.length(), newStr);
            pos += newStr.length();
        }
        return Value(str);
    };
    
    // ERASE(str, pos, len) - 部分文字列を削除（pos/len は UTF-8 文字単位、0 始まり）
    builtins_["ERASE"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value("");
        std::string str = args[0].asString();
        std::vector<uint32_t> cps = decodeUtf8(str);
        int clen = static_cast<int>(cps.size());
        int pos = args[1].asInt();
        if (pos < 0 || pos >= clen) return Value(str);

        int len = (args.size() >= 3) ? args[2].asInt() : (clen - pos);
        if (len < 0) len = 0;

        // [0, pos) と [pos+len, end) を連結する
        std::string out = utf8Slice(cps, 0, static_cast<size_t>(pos));
        out += utf8Slice(cps, static_cast<size_t>(pos) + static_cast<size_t>(len),
                         cps.size());
        return Value(out);
    };
    
    // INSERT(str, pos, insertion) - 指定位置に文字列を挿入（pos は UTF-8 文字単位、0 始まり）
    builtins_["INSERT"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 3) return Value("");
        std::string str = args[0].asString();
        std::vector<uint32_t> cps = decodeUtf8(str);
        int clen = static_cast<int>(cps.size());
        int pos = args[1].asInt();
        std::string insertion = args[2].asString();

        if (pos < 0) pos = 0;
        if (pos > clen) pos = clen;

        std::string out = utf8Slice(cps, 0, static_cast<size_t>(pos));
        out += insertion;
        out += utf8Slice(cps, static_cast<size_t>(pos), cps.size());
        return Value(out);
    };
    
    // CUTSPACE(str) - Trim whitespace
    builtins_["CUTSPACE"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string str = args[0].asString();
        
        // Trim leading whitespace
        size_t start = str.find_first_not_of(" \t\n\r");
        if (start == std::string::npos) return Value("");
        
        // Trim trailing whitespace
        size_t end = str.find_last_not_of(" \t\n\r");
        return Value(str.substr(start, end - start + 1));
    };
    
    // CHR(code, ...) - Convert ASCII codes to characters (supports multiple arguments)
    builtins_["CHR"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string result;
        for (const auto& arg : args) {
            int code = arg.asInt();
            if (code >= 0 && code <= 255) {
                result += static_cast<char>(code);
            }
        }
        return Value(result);
    };
    
    // CHRCODE(str) - Get ASCII code of first character
    builtins_["CHRCODE"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string str = args[0].asString();
        if (str.empty()) return Value(0);
        return Value(static_cast<int>(static_cast<unsigned char>(str[0])));
    };
    
    // ===== Math Operations =====
    
    // FLOOR(value) - Round down (returns Real holding an integral value)
    builtins_["FLOOR"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::floor(args[0].asReal()));
    };

    // CEIL(value) - Round up
    builtins_["CEIL"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::ceil(args[0].asReal()));
    };

    // ROUND(value) - Round to nearest
    builtins_["ROUND"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::round(args[0].asReal()));
    };

    // SQRT(value) - Square root
    builtins_["SQRT"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::sqrt(args[0].asReal()));
    };

    // POW(base, exp) - Power
    builtins_["POW"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0.0);
        return Value(std::pow(args[0].asReal(), args[1].asReal()));
    };

    // LOG(value) - Natural logarithm
    builtins_["LOG"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        double val = args[0].asReal();
        if (val <= 0) return Value(0.0);
        return Value(std::log(val));
    };

    // LOG10(value) - Base-10 logarithm
    builtins_["LOG10"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        double val = args[0].asReal();
        if (val <= 0) return Value(0.0);
        return Value(std::log10(val));
    };

    // EXP(value) - e raised to value
    builtins_["EXP"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::exp(args[0].asReal()));
    };

    // SIN(value) - Sine
    builtins_["SIN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::sin(args[0].asReal()));
    };

    // COS(value) - Cosine
    builtins_["COS"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::cos(args[0].asReal()));
    };

    // TAN(value) - Tangent
    builtins_["TAN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::tan(args[0].asReal()));
    };

    // ASIN(value) - Arc sine
    builtins_["ASIN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::asin(args[0].asReal()));
    };

    // ACOS(value) - Arc cosine
    builtins_["ACOS"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::acos(args[0].asReal()));
    };

    // ATAN(value) - Arc tangent
    builtins_["ATAN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::atan(args[0].asReal()));
    };

    // SINH(value) - Hyperbolic sine
    builtins_["SINH"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::sinh(args[0].asReal()));
    };

    // COSH(value) - Hyperbolic cosine
    builtins_["COSH"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::cosh(args[0].asReal()));
    };

    // TANH(value) - Hyperbolic tangent
    builtins_["TANH"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0.0);
        return Value(std::tanh(args[0].asReal()));
    };
    
    // SRAND(seed) - Seed random number generator
    // RAND/ANY と Value::asString() の array→文字列（雑談配列のランダム選択）が共有する
    // yaya_rng::engine() を再シードする。これにより SRAND 呼び出し以降のランダム選択列が
    // 決定的に再現可能になる。
    builtins_["SRAND"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        yaya_rng::engine().seed(static_cast<std::mt19937::result_type>(args[0].asInt()));
        return Value(1);
    };
    
    // ===== Array Operations =====
    
    // AYASAORI forwards both parameters together as SPLIT(REQ.ARGS).
    // Coercing that array to a scalar would randomly select a single element.
    builtins_["SPLIT"] = [this](const std::vector<Value>& args) -> Value {
        const bool packed = args.size() == 1 && args[0].isArray();
        const auto& parts = packed ? args[0].asArray() : args;
        if (parts.empty() || (packed && parts.size() != 2)) return Value(Value::Array{});
        const auto str = parts[0].asString();
        // Retain Ourin's legacy SETDELIM and limit extensions for scalar calls.
        const auto delim = parts.size() >= 2 ? parts[1].asString() : arrayDelimiter_;
        if (packed && delim.empty()) return Value(Value::Array{Value(str)});

        // Optional third parameter: max number of splits (0 = unlimited)
        int maxSplits = (parts.size() >= 3) ? parts[2].asInt() : 0;

        static int split_call_count = 0;
        split_call_count++;

        std::vector<Value> result;
        if (delim.empty()) {
            // Split into individual characters
            for (char c : str) {
                result.push_back(Value(std::string(1, c)));
                if (maxSplits > 0 && result.size() >= static_cast<size_t>(maxSplits)) {
                    break;
                }
            }
        } else {
            size_t pos = 0;
            size_t found;
            int splitCount = 0;

            while ((found = str.find(delim, pos)) != std::string::npos) {
                result.push_back(Value(str.substr(pos, found - pos)));
                pos = found + delim.length();
                splitCount++;

                // If max splits reached, add remainder and stop
                if (maxSplits > 0 && splitCount >= maxSplits - 1) {
                    result.push_back(Value(str.substr(pos)));
                    if (yayaTraceEnabled() && (split_call_count <= 5 || split_call_count % 10 == 0)) {
                        std::cerr << "[SPLIT #" << split_call_count << "] "
                                  << "str=\"" << str << "\", delim=\"" << delim << "\", maxSplits=" << maxSplits
                                  << " => [" << result.size() << " elements, early return]" << std::endl;
                    }
                    return Value(result);
                }
            }
            // Add the last part
            result.push_back(Value(str.substr(pos)));
        }

        if (yayaTraceEnabled() && (split_call_count <= 5 || split_call_count % 10 == 0)) {
            std::cerr << "[SPLIT #" << split_call_count << "] "
                      << "str=\"" << str << "\", delim=\"" << delim << "\", maxSplits=" << maxSplits
                      << " => [" << result.size() << " elements]" << std::endl;
        }

        return Value(result);
    };
    
    // ASEARCH(key, values...) - first match or -1
    builtins_["ASEARCH"] = [](const std::vector<Value>& args) -> Value {
        return searchArrayValues(args, false);
    };
    
    // ASORT(option, values...) - YAYA のソート。
    // 本家の呼び出し（ASORT('string,ascending', array)）と、旧 Ourin 実装の
    // 配列単独呼び出し（ASORT(array)）の両方を受け付ける。配列を第2引数へ
    // 渡す場合は、その配列の要素をソート対象へ展開する。
    builtins_["ASORT"] = [](const std::vector<Value>& args) -> Value {
        std::vector<Value> values;
        std::string option = "string,ascending";

        if (args.empty()) return Value(values);

        if (args[0].getType() == Value::Type::Array) {
            values = args[0].asArray();
            if (args.size() >= 2 && args[1].getType() == Value::Type::String) {
                option = args[1].asString();
            }
        } else {
            // 公式形: 第1引数はオプション。空文字列／未知の文字列は
            // 本家と同じく string,ascending として扱う。
            if (args[0].getType() == Value::Type::String && !args[0].asString().empty()) {
                option = args[0].asString();
            }
            if (args.size() >= 2 && args[1].getType() == Value::Type::Array) {
                values = args[1].asArray();
                // 配列展開後の追加スカラーも失わない。
                for (size_t i = 2; i < args.size(); ++i) values.push_back(args[i]);
            } else {
                for (size_t i = 1; i < args.size(); ++i) values.push_back(args[i]);
            }
        }

        if (values.empty()) return Value(std::vector<Value>());

        std::string normalizedOption = option;
        std::transform(normalizedOption.begin(), normalizedOption.end(), normalizedOption.begin(),
                       [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
        const bool descending = normalizedOption.find("des") != std::string::npos;
        const bool indexMode = normalizedOption.find("index") != std::string::npos;
        const bool integerMode = normalizedOption.find("int") != std::string::npos;
        const bool realMode = normalizedOption.find("double") != std::string::npos;
        const bool lengthMode = normalizedOption.find("len") != std::string::npos;
        const bool caseSensitive = normalizedOption.find("case") != std::string::npos;

        auto foldASCII = [](std::string value) {
            std::transform(value.begin(), value.end(), value.begin(),
                           [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
            return value;
        };

        std::vector<size_t> order(values.size());
        for (size_t i = 0; i < order.size(); ++i) order[i] = i;
        std::stable_sort(order.begin(), order.end(), [&](size_t left, size_t right) {
            const Value& lhs = values[left];
            const Value& rhs = values[right];
            bool less = false;
            bool greater = false;

            if (integerMode) {
                less = lhs.asInt64() < rhs.asInt64();
                greater = lhs.asInt64() > rhs.asInt64();
            } else if (realMode) {
                less = lhs.asReal() < rhs.asReal();
                greater = lhs.asReal() > rhs.asReal();
            } else if (lengthMode) {
                const auto lhsLength = utf8Length(lhs.asString());
                const auto rhsLength = utf8Length(rhs.asString());
                less = lhsLength < rhsLength;
                greater = lhsLength > rhsLength;
            } else {
                const std::string lhsText = caseSensitive ? lhs.asString() : foldASCII(lhs.asString());
                const std::string rhsText = caseSensitive ? rhs.asString() : foldASCII(rhs.asString());
                less = lhsText < rhsText;
                greater = lhsText > rhsText;
            }

            return descending ? greater : less;
        });

        std::vector<Value> result;
        result.reserve(order.size());
        for (size_t index : order) {
            result.emplace_back(indexMode ? Value(static_cast<std::int64_t>(index)) : values[index]);
        }
        return Value(result);
    };
    
    // ARRAYDEDUP(array) - Remove duplicates from array
    builtins_["ARRAYDEDUP"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(std::vector<Value>());
        if (args[0].getType() != Value::Type::Array) return args[0];
        
        const auto& arr = args[0].asArray();
        std::vector<Value> result;
        
        for (const auto& val : arr) {
            bool found = false;
            for (const auto& existing : result) {
                if (existing == val) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                result.push_back(val);
            }
        }
        
        return Value(result);
    };
    
    // ANY(array) - Return random element from array
    builtins_["ANY"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value();
        if (args[0].getType() != Value::Type::Array) return args[0];

        const auto& arr = args[0].asArray();
        if (arr.empty()) return Value();

        std::uniform_int_distribution<size_t> dis(0, arr.size() - 1);

        return arr[dis(yaya_rng::engine())];
    };
    
    // ===== Type Checking =====
    
    // ISINTSTR(str) - Check if string is integer
    builtins_["ISINTSTR"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string str = args[0].asString();
        if (str.empty()) return Value(0);
        
        size_t start = 0;
        if (str[0] == '+' || str[0] == '-') start = 1;
        
        if (start >= str.length()) return Value(0);
        
        for (size_t i = start; i < str.length(); i++) {
            if (!std::isdigit(str[i])) return Value(0);
        }
        
        return Value(1);
    };
    
    // ISREALSTR(str) - Check if string is real number
    builtins_["ISREALSTR"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string str = args[0].asString();
        if (str.empty()) return Value(0);
        
        size_t start = 0;
        if (str[0] == '+' || str[0] == '-') start = 1;
        
        bool hasDigit = false;
        bool hasDot = false;
        
        for (size_t i = start; i < str.length(); i++) {
            if (std::isdigit(str[i])) {
                hasDigit = true;
            } else if (str[i] == '.' && !hasDot) {
                hasDot = true;
            } else {
                return Value(0);
            }
        }
        
        return Value(hasDigit ? 1 : 0);
    };
    
    // ===== Bitwise Operations =====
    
    // BITWISE_AND(a, b) - Bitwise AND
    builtins_["BITWISE_AND"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        return Value(args[0].asInt64() & args[1].asInt64());
    };
    
    // BITWISE_OR(a, b) - Bitwise OR
    builtins_["BITWISE_OR"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        return Value(args[0].asInt64() | args[1].asInt64());
    };
    
    // BITWISE_XOR(a, b) - Bitwise XOR
    builtins_["BITWISE_XOR"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        return Value(args[0].asInt64() ^ args[1].asInt64());
    };
    
    // BITWISE_NOT(a) - Bitwise NOT
    builtins_["BITWISE_NOT"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        return Value(~args[0].asInt64());
    };
    
    // BITWISE_SHIFT(value, shift) - Bitwise shift (positive = left, negative = right)
    builtins_["BITWISE_SHIFT"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        // 64bit。シフト量が幅以上なら、左シフトは 0、右シフトは符号で埋めた値（本家と同じ）。
        const std::int64_t value = args[0].asInt64();
        const std::int64_t shift = args[1].asInt64();
        if (shift > 0) {
            if (shift >= 64) return Value(static_cast<std::int64_t>(0));
            return Value(static_cast<std::int64_t>(static_cast<std::uint64_t>(value) << shift));
        }
        const int rightShift = (shift <= -64) ? 63 : static_cast<int>(-shift);
        return Value(value >> rightShift);
    };
    
    // ===== Hex/Binary Conversions =====
    
    // TOHEXSTR(value, digits) - Convert to hex string
    builtins_["TOHEXSTR"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        int value = args[0].asInt();
        int digits = (args.size() >= 2) ? args[1].asInt() : 8;
        
        char buf[32];
        snprintf(buf, sizeof(buf), "%0*X", digits, value);
        return Value(std::string(buf));
    };
    
    // HEXSTRTOI(hexstr) - Convert hex string to integer
    builtins_["HEXSTRTOI"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string str = args[0].asString();
        
        try {
            return Value(static_cast<std::int64_t>(std::stoull(str, nullptr, 16)));
        } catch (...) {
            return Value(0);
        }
    };
    
    // TOBINSTR(value, digits) - Convert to binary string
    builtins_["TOBINSTR"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        int value = args[0].asInt();
        int digits = (args.size() >= 2) ? args[1].asInt() : 32;
        
        std::string result;
        for (int i = digits - 1; i >= 0; i--) {
            result += ((value >> i) & 1) ? '1' : '0';
        }
        return Value(result);
    };
    
    // BINSTRTOI(binstr) - Convert binary string to integer
    builtins_["BINSTRTOI"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string str = args[0].asString();
        
        try {
            return Value(static_cast<std::int64_t>(std::stoull(str, nullptr, 2)));
        } catch (...) {
            return Value(0);
        }
    };
    
    // ===== Variable/Function Management =====
    
    // ERASEVAR(varname) - Delete a variable
    builtins_["ERASEVAR"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string varName = args[0].asString();
        auto it = variables_.find(varName);
        if (it != variables_.end()) {
            variables_.erase(it);
            ++globalsGen_; // 構文木が覚えている格納場所ポインタを無効にする
            savedVariableAttributes_.erase(varName);
            return Value(1);
        }
        return Value(0);
    };
    
    // GETFUNCLIST(prefix) - Get list of user-defined functions matching prefix
    builtins_["GETFUNCLIST"] = [this](const std::vector<Value>& args) -> Value {
        std::string prefix;
        if (!args.empty()) {
            prefix = args[0].asString();
        }
        std::vector<Value> result;
        for (const auto& pair : functions_) {
            // Only list names that have at least one enabled declaration.
            bool enabled = false;
            for (const auto& d : pair.second) if (d.enabled) { enabled = true; break; }
            if (!enabled) continue;
            if (prefix.empty() || pair.first.compare(0, prefix.size(), prefix) == 0) {
                result.push_back(Value(pair.first));
            }
        }
        return Value(result);
    };
    
    // GETVARLIST() - Get list of variables
    builtins_["GETVARLIST"] = [this](const std::vector<Value>& args) -> Value {
        // YAYA 互換: 文字列引数は先頭一致の絞り込み。`_` で始まればローカル変数、それ以外は大域変数を返す。
        std::string prefix;
        if (!args.empty() && args[0].getType() == Value::Type::String) prefix = args[0].asString();
        std::vector<Value> result;
        if (prefix.empty() || prefix[0] != '_') {
            for (const auto& pair : variables_) {
                if (pair.first.compare(0, prefix.size(), prefix) == 0) result.push_back(Value(pair.first));
            }
        }
        if (prefix.empty() || prefix[0] == '_') {
            for (const auto& scope : localScopes_) {
                // 従来（名前順の map）と同じ並びにするため、名前で整列してから返す。
                std::vector<std::string> names;
                for (const auto& item : scope.values.items()) {
                    const std::string& name = yaya_names::lookup(item.id);
                    if (name.compare(0, prefix.size(), prefix) == 0) names.push_back(name);
                }
                std::sort(names.begin(), names.end());
                for (auto& name : names) result.push_back(Value(std::move(name)));
            }
        }
        return Value(result);
    };
    
    // GETSYSTEMFUNCLIST() - Get list of system/built-in functions
    builtins_["GETSYSTEMFUNCLIST"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        std::vector<Value> result;
        for (const auto& pair : builtins_) {
            result.push_back(Value(pair.first));
        }
        return Value(result);
    };
    
    // ===== System Operations =====
    
    // GETTICKCOUNT() - Get milliseconds since the Unix epoch.
    // YAYA の POSIX 実装は epoch milliseconds を返すため、int へ縮小しない。
    builtins_["GETTICKCOUNT"] = [](const std::vector<Value>& args) -> Value {
        // 互換用の引数。非ゼロ指定時は本家と同じく 0 を返す。
        if (!args.empty() && args[0].asInt() != 0) return Value(0);
        auto now = std::chrono::system_clock::now();
        auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch());
        return Value(static_cast<std::int64_t>(ms.count()));
    };
    
    // GETSECCOUNT() - Get seconds since epoch
    builtins_["GETSECCOUNT"] = [](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value(static_cast<std::int64_t>(std::time(nullptr)));
    };
    
    // GETENV(varname) - Get environment variable
    builtins_["GETENV"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string varName = args[0].asString();
        const char* val = std::getenv(varName.c_str());
        return Value(val ? std::string(val) : "");
    };
    
    // ===== File Operations =====
    // File operations restricted to ghost directory for security
    // File handles stored in a map for management
    
    // File handle management (shared between file operation functions)
    // YAYA はファイルを「フルパス」で識別する（FOPEN/FREAD/FWRITE/FCLOSE の第1引数はファイル名）。
    // Helper to validate path is within ghost directory
    auto isPathSafe = [](const std::string& path) -> bool {
        // For now, allow relative paths only (no absolute paths, no .. )
        if (path.empty()) return false;
        if (path[0] == '/') return false;  // No absolute paths
        if (path.find("..") != std::string::npos) return false; // No parent directory access
        return true;
    };

    // YAYA の相対ファイル名は辞書を実行しているゴーストのルートへ解決する。
    // セキュリティ判定は元の文字列に対して先に行い、絶対パスは既存の FENUM 互換のため保持する。
    auto resolveGhostPath = [this](const std::string& path) -> std::string {
        namespace fs = std::filesystem;
        std::string normalized = path;
        std::replace(normalized.begin(), normalized.end(), '\\', '/');
        if (!path.empty() && path.front() == '\\') {
            const auto first = normalized.find_first_not_of('/');
            normalized = first == std::string::npos ? "" : normalized.substr(first);
        }
        const fs::path candidate(normalized);
        if (candidate.is_absolute() || ghostRootPath_.empty()) return candidate.string();
        return (fs::path(ghostRootPath_) / candidate).lexically_normal().string();
    };

    // YAYA の ToFullPath 相当: `\` 区切りを受け付け、相対パスはルート基準のフルパスにする。
    auto yayaFullPath = [this](std::string path) -> std::string {
        namespace fs = std::filesystem;
        std::replace(path.begin(), path.end(), '\\', '/');
        const fs::path candidate(path);
        const auto full = (candidate.is_absolute() || ghostRootPath_.empty() ?
            candidate : fs::path(ghostRootPath_) / candidate).lexically_normal();
        if (hostedRoot_.empty()) return full.string();
        if (path.find('\0') != std::string::npos) return {};
        std::error_code ec;
        const auto actual = fs::weakly_canonical(full, ec);
        if (ec || actual.empty()) return {};
        const auto it = hostedFiles_.find(actual.string());
        if (it != hostedFiles_.end()) return it->second;
        // A SAORI must not use an absolute path, '..' or a symlink to
        // inspect files outside its host's dictionary tree.
        auto relative = actual.lexically_relative(hostedRoot_);
        if (relative.empty() || *relative.begin() == "..") return {};
        return actual.string();
    };
    // 書き込みはモジュールのルート配下だけに限る（読み込みは他ゴーストのフォルダも参照できる）。
    auto isInsideRoot = [this](const std::string& fullPath) -> bool {
        if (ghostRootPath_.empty()) return true;
        namespace fs = std::filesystem;
        if (!hostedRoot_.empty()) {
            if (fullPath.empty()) return false;
            for (const auto& file : hostedFiles_) {
                if (fullPath != file.second) continue;
                std::error_code ec;
                return fs::is_regular_file(fs::symlink_status(fullPath, ec)) && !ec &&
                       fs::canonical(fullPath, ec) == fs::path(fullPath) && !ec;
            }
        }
        std::string root = fs::path(ghostRootPath_).lexically_normal().string();
        if (!root.empty() && root.back() != '/') root += '/';
        return fullPath.compare(0, root.size(), root) == 0;
    };
    // FOPEN のモード名（read/write/append[_binary][_random]）を fopen 形式へ変換する（YAYA CFile::ProcessOpenMode）。
    auto yayaOpenMode = [](std::string mode, bool& binary, bool& writes) -> std::optional<std::ios_base::openmode> {
        static const std::map<std::string, std::string> aliases = {
            {"read", "r"}, {"write", "w"}, {"append", "a"},
            {"read_binary", "rb"}, {"write_binary", "wb"}, {"append_binary", "ab"},
            {"read_random", "r+"}, {"write_random", "w+"}, {"append_random", "a+"},
            {"read_binary_random", "rb+"}, {"write_binary_random", "wb+"}, {"append_binary_random", "ab+"}
        };
        if (auto it = aliases.find(mode); it != aliases.end()) mode = it->second;
        static const std::set<std::string> valid = {
            "r", "w", "a", "rb", "wb", "ab", "r+", "w+", "a+", "rb+", "wb+", "ab+", "r+b", "w+b", "a+b"
        };
        if (!valid.count(mode)) return std::nullopt;
        binary = mode.find('b') != std::string::npos;
        const bool plus = mode.find('+') != std::string::npos;
        std::ios_base::openmode m = std::ios_base::binary;
        switch (mode[0]) {
            case 'r': m |= std::ios_base::in; if (plus) m |= std::ios_base::out; writes = plus; break;
            case 'w': m |= std::ios_base::out | std::ios_base::trunc; if (plus) m |= std::ios_base::in; writes = true; break;
            default:  m |= std::ios_base::out | std::ios_base::app; if (plus) m |= std::ios_base::in; writes = true; break;
        }
        return m;
    };
    
    // FOPEN(filename, mode) - Open file
    builtins_["FOPEN"] = [this, yayaFullPath, isInsideRoot, yayaOpenMode](const std::vector<Value>& args) -> Value {
        // 1=成功 / 2=既にオープン済み / 0=失敗（YAYA CFile::Add）
        if (args.size() < 2 || args[0].asString().empty()) return Value(0);
        const std::string path = yayaFullPath(args[0].asString());
        if (openFiles_.count(path)) return Value(2);
        bool binary = false, writes = false;
        auto mode = yayaOpenMode(args[1].asString(), binary, writes);
        if (!mode) return Value(0);
        if (writes && !isInsideRoot(path)) return Value(0);
        try {
            auto file = std::make_unique<std::fstream>(path, *mode);
            if (!file->is_open()) return Value(0);
            openFiles_[path] = YayaOpenFile{std::move(file), binary, true};
            return Value(1);
        } catch (...) {
            return Value(0);
        }
    };
    
    // FCLOSE(handle) - Close file
    builtins_["FCLOSE"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value();
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it != openFiles_.end()) {
            it->second.stream->close();
            openFiles_.erase(it);
        }
        return Value();
    };
    
    // FREAD(handle) - Read from file
    builtins_["FREAD"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        // 1 行読む（改行は除く）。EOF・未オープンは -1。
        if (args.empty()) return Value(-1);
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it == openFiles_.end() || !it->second.stream->is_open()) return Value(-1);
        std::string line;
        if (!std::getline(*it->second.stream, line)) return Value(-1);
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (it->second.firstLine) {
            it->second.firstLine = false;
            if (line.compare(0, 3, "\xEF\xBB\xBF") == 0) line.erase(0, 3);
        }
        if (fileCharset_ == 0) {
            std::string converted;
            if (convertEncodingVM(line, "CP932", "UTF-8", converted)) return Value(converted);
        }
        return Value(line);
    };
    
    // FWRITE(handle, data) - Write to file
    builtins_["FWRITE"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        // 改行付きで書く（YAYA は text + "\n"）
        if (args.size() < 2) return Value();
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it == openFiles_.end() || !it->second.stream->is_open()) return Value();
        std::string data = args[1].asString() + "\n";
        if (fileCharset_ == 0) {
            std::string encoded;
            if (!convertEncodingVM(data, "UTF-8", "CP932", encoded)) return Value();
            data = encoded;
        }
        it->second.stream->write(data.data(), static_cast<std::streamsize>(data.size()));
        it->second.stream->flush();
        return Value();
    };
    
    // FWRITE2(filename, data) - Write to file directly
    builtins_["FWRITE2"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        // 改行を付けずにオープン済みのファイルへ書く
        if (args.size() < 2) return Value();
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it == openFiles_.end() || !it->second.stream->is_open()) return Value();
        std::string data = args[1].asString();
        if (fileCharset_ == 0) {
            std::string encoded;
            if (!convertEncodingVM(data, "UTF-8", "CP932", encoded)) return Value();
            data = encoded;
        }
        it->second.stream->write(data.data(), static_cast<std::streamsize>(data.size()));
        it->second.stream->flush();
        return Value();
    };
    
    // FSIZE(filename) - Get file size
    builtins_["FSIZE"] = [this, resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(-1);
        std::string filename = args[0].asString();
        
        // Security check
        const auto defaultPath = defaultVariablePath();
        const bool isDefault = !defaultPath.empty() && (filename == defaultPath || filename == defaultPath + ".ays");
        if (!isDefault && (filename.empty() || filename[0] == '/' || filename.find("..") != std::string::npos)) {
            return Value(-1);
        }
        filename = resolveGhostPath(filename);
        
        try {
            std::ifstream file(filename, std::ios_base::ate | std::ios_base::binary);
            if (!file.is_open()) return Value(-1);
            return Value(static_cast<int>(file.tellg()));
        } catch (...) {
            return Value(-1);
        }
    };
    
    // FENUM(path, pattern) - Enumerate files (simple substring match)
    builtins_["FENUM"] = [yayaFullPath](const std::vector<Value>& args) -> Value {
        // YAYA 互換: ファイルとフォルダを delimiter（既定 ","）で連結した文字列。フォルダ名の先頭には `\` を付ける。
        // 絶対パスも可（ゴーストやプラグインは他ゴーストのフォルダも列挙する）。
        if (args.empty()) return Value("");
        std::string delimiter = ",";
        if (args.size() >= 2) {
            if (args[1].asString().empty()) return Value("");
            delimiter = args[1].asString();
        }
        const std::string dir = yayaFullPath(args[0].asString());
        std::vector<std::string> names;
        try {
            namespace fs = std::filesystem;
            for (const auto& entry : fs::directory_iterator(dir)) {
                std::string name = entry.path().filename().string();
                if (name == ".DS_Store") continue;
                names.push_back(entry.is_directory() ? "\\" + name : name);
            }
        } catch (...) {}
        std::sort(names.begin(), names.end());
        std::string result;
        for (size_t i = 0; i < names.size(); ++i) {
            if (i) result += delimiter;
            result += names[i];
        }
        return Value(result);
    };
    
    // JSON whole-file operations use their own charset (UTF-8 by default),
    // independently of FCHARSET and the open filename registry.
    auto jsonCharset = [this](const Value& value, bool allowEmpty) -> std::string {
        if (allowEmpty && (value.isVoid() || (value.getType() == Value::Type::String && value.asString().empty())))
            return "UTF-8";
        if (value.getType() == Value::Type::Integer || value.getType() == Value::Type::Real) {
            switch (value.asInt64()) {
                case 0: return "CP932";
                case 1: case 126: case 127: return "UTF-8";
                case 2: return "EUC-JP";
                case 3: return "CP950";
                case 4: return "CP936";
                case 5: return "CP949";
                case 6: return "ISO-2022-JP";
            }
        } else if (value.getType() == Value::Type::String) {
            auto name = value.asString();
            std::transform(name.begin(), name.end(), name.begin(), [](unsigned char c) { return std::tolower(c); });
            name.erase(std::remove_if(name.begin(), name.end(), [](char c) { return c == '-' || c == '_' || c == ' '; }), name.end());
            if (name == "binary" || name == "default" || name == "utf8n" || name == "cp65001") return "UTF-8";
            if (name == "eucjp") return "EUC-JP";
            if (name == "jis" || name == "iso2022jp") return "ISO-2022-JP";
            const auto normalized = normalizeEncodingNameVM(name);
            if (normalized != "AUTO") return normalized;
        } else { lastError_ = 9; return ""; }
        lastError_ = 12;
        return "";
    };
    auto jsonPath = [this, isPathSafe, resolveGhostPath](const std::string& path) -> std::string {
        if (!isPathSafe(path) || path.find('\0') != std::string::npos || ghostRootPath_.empty()) return "";
        namespace fs = std::filesystem;
        std::error_code ec;
        const auto root = fs::weakly_canonical(ghostRootPath_, ec);
        if (ec) return "";
        const auto full = fs::weakly_canonical(resolveGhostPath(path), ec);
        if (ec) return "";
        const auto relative = full.lexically_relative(root);
        if (relative.empty() || relative == "." || *relative.begin() == "..") return "";
        return full.string();
    };
    builtins_["PARSEJSON"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) { lastError_ = 8; return Value(); }
        if (args[0].getType() != Value::Type::String) { lastError_ = 9; return Value(); }
        try { return YayaJson::parse(args[0].asString()); }
        catch (...) { lastError_ = 26; return Value(); }
    };
    builtins_["DUMPJSON"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) { lastError_ = 8; return Value(std::string()); }
        try { return Value(YayaJson::encode(args[0]).dump(args.size() > 1 && args[1].asInt64() != 0 ? 4 : -1)); }
        catch (...) { lastError_ = 27; return Value(std::string()); }
    };
    builtins_["FREADJSON"] = [this, jsonPath, jsonCharset](const std::vector<Value>& args) -> Value {
        if (args.empty()) { lastError_ = 8; return Value(); }
        if (args[0].getType() != Value::Type::String) { lastError_ = 9; return Value(); }
        const auto charset = args.size() > 1 ? jsonCharset(args[1], false) : "UTF-8";
        if (charset.empty()) return Value();
        const auto path = jsonPath(args[0].asString());
        std::ifstream file(path, std::ios::binary);
        if (path.empty() || !file.is_open()) { lastError_ = 25; return Value(); }
        std::string bytes((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
        if (file.bad()) { lastError_ = 25; return Value(); }
        if (charset != "UTF-8") {
            std::string converted;
            if (!convertEncodingVM(bytes, charset.c_str(), "UTF-8", converted)) { lastError_ = 26; return Value(); }
            bytes = std::move(converted);
        }
        try { return YayaJson::parse(bytes); }
        catch (...) { lastError_ = 26; return Value(); }
    };
    builtins_["FWRITEJSON"] = [this, jsonPath, jsonCharset](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) { lastError_ = 8; return Value(0); }
        if (args[0].getType() != Value::Type::String) { lastError_ = 9; return Value(0); }
        const auto charset = args.size() > 2 ? jsonCharset(args[2], true) : "UTF-8";
        if (charset.empty()) return Value(0);
        const auto path = jsonPath(args[0].asString());
        if (path.empty()) { lastError_ = 25; return Value(0); }
        std::string bytes;
        try {
            const bool pretty = args.size() < 4 || args[3].asInt64() != 0;
            // Escaping all non-ASCII codepoints for legacy encodings preserves
            // even characters the requested charset cannot represent.
            bytes = YayaJson::encode(args[1]).dump(pretty ? 4 : -1, ' ', charset != "UTF-8");
            if (pretty) bytes += '\n';
            if (charset != "UTF-8") {
                std::string encoded;
                if (!convertEncodingVM(bytes, "UTF-8", charset.c_str(), encoded)) throw std::runtime_error("JSON charset conversion");
                bytes = std::move(encoded);
            }
        } catch (...) { lastError_ = 27; return Value(0); }
        std::ofstream file(path, std::ios::binary | std::ios::trunc);
        if (!file.is_open()) { lastError_ = 25; return Value(0); }
        file.write(bytes.data(), bytes.size());
        file.close();
        if (!file) { lastError_ = 13; return Value(0); }
        return Value(1);
    };

    // FCOPY(src, dst) - Copy file
    builtins_["FCOPY"] = [this, isPathSafe, resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        const std::string src = args[0].asString();
        const std::string dst = args[1].asString();
        if (!isPathSafe(src) || !isPathSafe(dst)) return Value(0);
        namespace fs = std::filesystem;
        std::error_code error;
        const auto root = fs::canonical(ghostRootPath_.empty() ? "." : ghostRootPath_, error);
        if (error) return Value(0);
        const auto source = fs::canonical(resolveGhostPath(src), error);
        if (error || !fs::is_regular_file(source, error)) return Value(0);
        auto target = fs::path(resolveGhostPath(dst));
        if (fs::is_directory(target, error)) target /= fs::path(resolveGhostPath(src)).filename();
        target = fs::weakly_canonical(target, error);
        const auto inside = [&root](const fs::path& path) {
            const auto relative = path.lexically_relative(root);
            return !relative.empty() && !relative.is_absolute() && *relative.begin() != "..";
        };
        if (error || !inside(source) || !inside(target)) return Value(0);
        return Value(fs::copy_file(source, target, fs::copy_options::overwrite_existing, error) ? 1 : 0);
    };

    // FMOVE(src, dst) - Move file
    builtins_["FMOVE"] = [resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        std::string src = args[0].asString();
        std::string dst = args[1].asString();
        
        // Security check
        if (src.empty() || dst.empty() || src[0] == '/' || dst[0] == '/' ||
            src.find("..") != std::string::npos || dst.find("..") != std::string::npos) {
            return Value(0);
        }
        src = resolveGhostPath(src);
        dst = resolveGhostPath(dst);
        
        try {
            namespace fs = std::filesystem;
            std::error_code ec;
            // 移動先が既存のディレクトリなら、その中へ同じ名前で移す。
            if (fs::is_directory(dst, ec)) dst = (fs::path(dst) / fs::path(src).filename()).string();
            // YAYA 本体（MoveFile）と同じく、移動先が既にあれば失敗する（シンボリックリンクも上書きしない）。
            if (fs::exists(fs::symlink_status(dst, ec))) return Value(0);
            if (std::rename(src.c_str(), dst.c_str()) == 0) {
                return Value(1);
            }
            return Value(0);
        } catch (...) {
            return Value(0);
        }
    };
    
    // FDEL(filename) - Delete file
    builtins_["FDEL"] = [this, resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string filename = args[0].asString();
        
        // Security check
        if (filename.empty() || filename[0] == '/' || filename.find("..") != std::string::npos) {
            return Value(0);
        }
        filename = resolveGhostPath(filename);
        // The Emily framework can delete a migration source before calling SAVEVAR.
        // Retain the source for the other engine even after Ourin saves successfully.
        if (migrationSources_.count(filename)) return Value(0);
        
        try {
            if (std::remove(filename.c_str()) == 0) {
                return Value(1);
            }
            return Value(0);
        } catch (...) {
            return Value(0);
        }
    };
    
    // FRENAME(old, new) - Rename file
    builtins_["FRENAME"] = [resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        std::string oldName = args[0].asString();
        std::string newName = args[1].asString();
        
        // Security check
        if (oldName.empty() || newName.empty() || oldName[0] == '/' || newName[0] == '/' ||
            oldName.find("..") != std::string::npos || newName.find("..") != std::string::npos) {
            return Value(0);
        }
        oldName = resolveGhostPath(oldName);
        newName = resolveGhostPath(newName);
        
        try {
            if (std::rename(oldName.c_str(), newName.c_str()) == 0) {
                return Value(1);
            }
            return Value(0);
        } catch (...) {
            return Value(0);
        }
    };
    
    // MKDIR(path) - Create directory
    builtins_["MKDIR"] = [resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string path = args[0].asString();
        // Security: only relative paths without parent traversal
        if (path.empty() || path[0] == '/' || path.find("..") != std::string::npos) return Value(0);
        path = resolveGhostPath(path);
        try {
            namespace fs = std::filesystem;
            fs::create_directories(path);
            return Value(1);
        } catch (...) {
            return Value(0);
        }
    };
    
    // RMDIR(path) - Remove directory (only if empty)
    builtins_["RMDIR"] = [resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string path = args[0].asString();
        if (path.empty() || path[0] == '/' || path.find("..") != std::string::npos) return Value(0);
        path = resolveGhostPath(path);
        try {
            namespace fs = std::filesystem;
            bool removed = fs::remove(path);
            return Value(removed ? 1 : 0);
        } catch (...) {
            return Value(0);
        }
    };
    
    // FSEEK(handle, pos) - Seek in file
    builtins_["FSEEK"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        // FSEEK(filename, offset, origin) origin は start/current/end。1=成功 / 0=失敗
        if (args.size() < 2) return Value(0);
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it == openFiles_.end() || !it->second.stream->is_open()) return Value(0);
        std::string origin = args.size() >= 3 ? args[2].asString() : "start";
        std::transform(origin.begin(), origin.end(), origin.begin(), [](unsigned char c) { return std::tolower(c); });
        std::ios_base::seekdir dir = std::ios_base::beg;
        if (origin == "current" || origin == "seek_cur") dir = std::ios_base::cur;
        else if (origin == "end" || origin == "seek_end") dir = std::ios_base::end;
        auto& stream = *it->second.stream;
        stream.clear();
        stream.seekg(args[1].asInt(), dir);
        stream.seekp(stream.tellg());
        return Value(stream.fail() ? 0 : 1);
    };
    
    // FTELL(handle) - Get file position
    builtins_["FTELL"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(-1);
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it == openFiles_.end() || !it->second.stream->is_open()) return Value(-1);
        return Value(static_cast<int>(it->second.stream->tellg()));
    };
    
    // FCHARSET(charset) - Set the default text-file charset.
    // Upstream values: 0=Shift_JIS, 1=UTF-8, 127=OS default.
    builtins_["FCHARSET"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) {
            lastError_ = 8;
            return Value();
        }

        int charset = -1;
        if (args[0].getType() == Value::Type::Integer || args[0].getType() == Value::Type::Real) {
            charset = args[0].asInt();
        } else {
            const std::string name = normalizeEncodingNameVM(args[0].asString());
            if (name == "CP932") charset = 0;
            else if (name == "UTF-8") charset = 1;
            else if (name == "AUTO") charset = 127;
        }

        if (charset != 0 && charset != 1 && charset != 127) {
            lastError_ = 12;
            return Value();
        }
        fileCharset_ = charset;
        return Value();
    };
    
    // FATTRIB(filename) - Return the 11-element YAYA file-attribute array.
    // POSIX has no direct equivalent for most Windows flags; those positions
    // remain zero while directory/regular/hidden/read-only and timestamps are
    // populated from stat(2).
    builtins_["FATTRIB"] = [isPathSafe, resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.empty() || !isPathSafe(args[0].asString())) {
            return Value(-1);
        }

        const std::string path = resolveGhostPath(args[0].asString());
        struct stat info{};
        if (::stat(path.c_str(), &info) != 0) {
            return Value(-1);
        }

        const std::string name = std::filesystem::path(path).filename().string();
        const bool hidden = !name.empty() && name.front() == '.' && name != "." && name != "..";
        const bool readOnly = ::access(path.c_str(), W_OK) != 0;
        std::vector<Value> attributes;
        attributes.emplace_back(0); // archive
        attributes.emplace_back(0); // compressed
        attributes.emplace_back(S_ISDIR(info.st_mode) ? 1 : 0);
        attributes.emplace_back(hidden ? 1 : 0);
        attributes.emplace_back(S_ISREG(info.st_mode) ? 1 : 0);
        attributes.emplace_back(0); // offline
        attributes.emplace_back(readOnly ? 1 : 0);
        attributes.emplace_back(0); // system
        attributes.emplace_back(0); // temporary
        attributes.emplace_back(static_cast<std::int64_t>(info.st_ctime));
        attributes.emplace_back(static_cast<std::int64_t>(info.st_mtime));
        return Value(attributes);
    };
    
    // FREADBIN(handle) - Read binary from file
    builtins_["FREADBIN"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        // FREADBIN(filename[, size]) オープン済みならそこから、未オープンなら一時的に開いて読む。EOF は -1
        if (args.empty()) return Value(-1);
        const std::string path = yayaFullPath(args[0].asString());
        const size_t limit = args.size() >= 2 && args[1].asInt() > 0 ? static_cast<size_t>(args[1].asInt()) : SIZE_MAX;
        auto readFrom = [limit](std::istream& in) -> Value {
            std::string data;
            char ch;
            while (data.size() < limit && in.get(ch)) data += ch;
            if (data.empty()) return Value(-1);
            return Value(data);
        };
        if (auto it = openFiles_.find(path); it != openFiles_.end()) return readFrom(*it->second.stream);
        std::ifstream temp(path, std::ios_base::binary);
        if (!temp.is_open()) return Value(-1);
        return readFrom(temp);
    };
    
    // FWRITEBIN(handle, data) - Write binary to file
    builtins_["FWRITEBIN"] = [this, yayaFullPath, isInsideRoot](const std::vector<Value>& args) -> Value {
        // オープン済みならそこへ、未オープンなら追記で書く
        if (args.size() < 2) return Value();
        const std::string path = yayaFullPath(args[0].asString());
        const std::string data = args[1].asString();
        if (auto it = openFiles_.find(path); it != openFiles_.end()) {
            it->second.stream->write(data.data(), static_cast<std::streamsize>(data.size()));
            it->second.stream->flush();
            return Value();
        }
        if (!isInsideRoot(path)) return Value();
        std::ofstream temp(path, std::ios_base::binary | std::ios_base::app);
        if (temp.is_open()) temp.write(data.data(), static_cast<std::streamsize>(data.size()));
        return Value();
    };
    
    // FREADENCODE(filename, count, type) / FWRITEDECODE(filename, data, type) は文字コード変換ではなく、
    // バイト列と base64（既定）/ form / url 形式の変換（YAYA500 sysfunc.cpp）。FCHARSET の影響を受けない。
    // count が 0 または省略なら残り全部。開いていないファイルは空。
    builtins_["FREADENCODE"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(std::string());
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it == openFiles_.end() || !it->second.stream->is_open()) return Value(std::string());
        const auto count = args.size() > 1 ? args[1].asInt64() : 0;
        if (count < 0) return Value(std::string());
        std::string raw;
        char ch;
        while ((count == 0 || raw.size() < static_cast<size_t>(count)) && it->second.stream->get(ch)) raw += ch;
        std::string type = args.size() > 2 ? args[2].asString() : "base64";
        std::transform(type.begin(), type.end(), type.begin(), ::tolower);
        if (type == "base64") return Value(Base64::encode(raw));
        std::string result;
        const char* hex = "0123456789ABCDEF";
        for (unsigned char c : raw) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~') result += c;
            else if (c == ' ' && type == "form") result += '+';
            else { result += '%'; result += hex[c >> 4]; result += hex[c & 15]; }
        }
        return Value(result);
    };

    builtins_["FWRITEDECODE"] = [this, yayaFullPath](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value();
        auto it = openFiles_.find(yayaFullPath(args[0].asString()));
        if (it == openFiles_.end() || !it->second.stream->is_open()) return Value();
        std::string type = args.size() > 2 ? args[2].asString() : "base64";
        std::transform(type.begin(), type.end(), type.begin(), ::tolower);
        const auto data = args[1].asString();
        std::string raw;
        if (type == "base64") raw = Base64::decode(data);
        else {
            auto hex = [](char c) -> int {
                if (c >= '0' && c <= '9') return c - '0';
                if (c >= 'a' && c <= 'f') return c - 'a' + 10;
                if (c >= 'A' && c <= 'F') return c - 'A' + 10;
                return -1;
            };
            for (size_t i = 0; i < data.size(); ++i) {
                if (data[i] == '%' && i + 2 < data.size() && hex(data[i+1]) >= 0 && hex(data[i+2]) >= 0) {
                    raw += static_cast<char>((hex(data[i+1]) << 4) | hex(data[i+2])); i += 2;
                } else raw += data[i] == '+' && type == "form" ? ' ' : data[i];
            }
        }
        it->second.stream->write(raw.data(), static_cast<std::streamsize>(raw.size()));
        it->second.stream->flush();
        return Value();
    };
    
    // FDIGEST(filename, algorithm) - File hash/digest (md5/sha1/crc32)
    builtins_["FDIGEST"] = [resolveGhostPath](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value("");
        std::string filename = args[0].asString();
        std::string algo = args[1].asString();
        for (auto& ch : algo) ch = static_cast<char>(std::tolower(ch));
        if (filename.empty() || filename[0] == '/' || filename.find("..") != std::string::npos) return Value("");
        filename = resolveGhostPath(filename);
        std::ifstream f(filename, std::ios::binary);
        if (!f.is_open()) return Value("");
        std::ostringstream buffer;
        buffer << f.rdbuf();
        std::string data = buffer.str();
        if (algo == "md5") return Value(md5_hex(data));
        if (algo == "sha1") return Value(sha1_hex(data));
        if (algo == "crc32") return Value(crc32_hex(data));
        return Value("");
    };
    
    // ===== Regular Expression Functions (std::regex-based) =====
    // NOTE: 本家 YAYA と同じく、検索系 RE_* は直近のマッチ結果を保持し、
    //       RE_GETSTR / RE_GETPOS / RE_GETLEN で取得できる。
    //       引数順も本家準拠: RE_xxx(対象文字列, パターン)。
    //       （旧実装は (パターン, 文字列) 順だったが本家は (str, pattern)）

    // std::regex（char）はバイト単位で照合するため、`[(（]` のような全角文字を含む
    // 文字クラスが UTF-8 の途中バイトに一致して文字列を壊す。RE_* はコードポイント列
    // （wchar_t は macOS で 32bit）に変換して std::wregex で照合し、位置・長さは文字単位で返す。
    auto toWide = [](const std::string& s) {
        std::vector<uint32_t> cps = decodeUtf8(s);
        return std::wstring(cps.begin(), cps.end());
    };
    auto fromWide = [](const std::wstring& w) {
        std::string out;
        for (wchar_t c : w) appendUtf8(out, static_cast<uint32_t>(c));
        return out;
    };

    // RE_OPTION を反映した std::wregex を生成する。
    // 辞書では `[\x1,]` のような 1 桁の 16 進エスケープが使われるが、ECMAScript は
    // `\xHH` の 2 桁しか受け付けないため、1 桁なら 0 を補ってから渡す。
    auto makeRegex = [this, toWide](const std::string& pattern) {
        auto isHex = [](char c) { return std::isxdigit(static_cast<unsigned char>(c)) != 0; };
        std::string normalized;
        normalized.reserve(pattern.size() + 4);
        for (size_t i = 0; i < pattern.size(); ++i) {
            if (pattern[i] == '\\' && i + 1 < pattern.size()) {
                if (pattern[i + 1] == 'x' && i + 2 < pattern.size() && isHex(pattern[i + 2]) &&
                    (i + 3 >= pattern.size() || !isHex(pattern[i + 3]))) {
                    normalized += "\\x0";
                    normalized += pattern[i + 2];
                    i += 2;
                    continue;
                }
                normalized += pattern[i];
                normalized += pattern[i + 1];
                ++i;
                continue;
            }
            normalized += pattern[i];
        }
        auto flags = std::regex::ECMAScript;
        if (reOptions_ & 1) flags |= std::regex::icase;
        if (reOptions_ & 2) flags |= std::regex::multiline;
        return std::wregex(toWide(normalized), flags);
    };

    auto clearReState = [this]() {
        reMatchStrings_.clear();
        reMatchPositions_.clear();
        reMatchLengths_.clear();
    };

    // マッチ結果（グループ含む）を保存する。位置・長さは文字単位（YAYA 準拠）。
    auto storeMatch = [this, fromWide](const std::wsmatch& m) {
        for (size_t i = 0; i < m.size(); ++i) {
            reMatchStrings_.emplace_back(fromWide(m[i].str()));
            if (m[i].matched) {
                reMatchPositions_.emplace_back(static_cast<int>(m.position(i)));
                reMatchLengths_.emplace_back(static_cast<int>(m.length(i)));
            } else {
                reMatchPositions_.emplace_back(-1);
                reMatchLengths_.emplace_back(-1);
            }
        }
    };

    // RE_SEARCH(str, pattern) - Search for pattern; return 1/0 (マッチ結果は RE_GET* で取得)
    builtins_["RE_SEARCH"] = [this, makeRegex, clearReState, storeMatch, toWide](const std::vector<Value>& args) -> Value {
        clearReState();
        if (args.size() < 2) return Value(0);
        try {
            std::wregex re = makeRegex(args[1].asString());
            std::wsmatch m;
            const std::wstring s = toWide(args[0].asString());
            if (std::regex_search(s, m, re)) {
                storeMatch(m);
                return Value(1);
            }
            return Value(0);
        } catch (const std::exception& e) {
            std::cerr << "[VM] RE_SEARCH regex error: " << e.what() << std::endl;
            return Value(0);
        }
    };

    // RE_MATCH(str, pattern) - Full match; return 1/0
    builtins_["RE_MATCH"] = [this, makeRegex, clearReState, storeMatch, toWide](const std::vector<Value>& args) -> Value {
        clearReState();
        if (args.size() < 2) return Value(0);
        try {
            std::wregex re = makeRegex(args[1].asString());
            std::wsmatch m;
            const std::wstring s = toWide(args[0].asString());
            if (std::regex_match(s, m, re)) {
                storeMatch(m);
                return Value(1);
            }
            return Value(0);
        } catch (const std::exception& e) {
            std::cerr << "[VM] RE_MATCH regex error: " << e.what() << std::endl;
            return Value(0);
        }
    };

    // RE_GREP(str, pattern) - Return match count; matches stored for RE_GET*
    builtins_["RE_GREP"] = [this, makeRegex, clearReState, toWide, fromWide](const std::vector<Value>& args) -> Value {
        clearReState();
        if (args.size() < 2) return Value(0);
        int count = 0;
        try {
            std::wregex re = makeRegex(args[1].asString());
            const std::wstring s = toWide(args[0].asString());
            for (std::wsregex_iterator it(s.begin(), s.end(), re), end; it != end; ++it) {
                reMatchStrings_.emplace_back(fromWide(it->str()));
                reMatchPositions_.emplace_back(static_cast<int>(it->position()));
                reMatchLengths_.emplace_back(static_cast<int>(it->length()));
                ++count;
            }
        } catch (const std::exception& e) {
            std::cerr << "[VM] RE_GREP regex error: " << e.what() << std::endl;
        }
        return Value(count);
    };

    // RE_GETSTR() - 直近マッチの文字列群（汎用配列）
    builtins_["RE_GETSTR"] = [this](const std::vector<Value>&) -> Value {
        return Value(reMatchStrings_);
    };

    // RE_GETPOS() - 直近マッチの開始位置群
    builtins_["RE_GETPOS"] = [this](const std::vector<Value>&) -> Value {
        return Value(reMatchPositions_);
    };

    // RE_GETLEN() - 直近マッチの長さ群
    builtins_["RE_GETLEN"] = [this](const std::vector<Value>&) -> Value {
        return Value(reMatchLengths_);
    };

    // RE_OPTION(flags) - 以降の RE_* のオプションを設定（bit0: 大小無視, bit1: 複数行）
    builtins_["RE_OPTION"] = [this](const std::vector<Value>& args) -> Value {
        int prev = reOptions_;
        if (!args.empty()) {
            reOptions_ = args[0].asInt();
        }
        return Value(prev);
    };

    // RE_REPLACE(str, pattern, replacement) - Replace all occurrences
    builtins_["RE_REPLACE"] = [this, makeRegex, toWide, fromWide](const std::vector<Value>& args) -> Value {
        if (args.size() < 3) return Value("");
        try {
            return Value(fromWide(std::regex_replace(toWide(args[0].asString()),
                                                     makeRegex(args[1].asString()),
                                                     toWide(args[2].asString()))));
        } catch (const std::exception& e) {
            std::cerr << "[VM] RE_REPLACE regex error: " << e.what() << std::endl;
            return args[0];
        }
    };

    // RE_REPLACEEX(str, pattern, replacement) - $0/$1 等の後方参照を使った置換
    // std::regex_replace は ECMAScript 形式 ($1) をそのまま解釈するため同実装で良い
    builtins_["RE_REPLACEEX"] = builtins_["RE_REPLACE"];
    
    // RE_SPLIT(str, pattern[, max]) - 正規表現で分割する（YAYA 準拠）。
    // 分割に使った区切り（マッチ全体）を RE_GETSTR / RE_GETPOS / RE_GETLEN で取得できる。
    // 辞書側は「分割片と区切りを交互に連結し直す」用途で使うため、区切りを捨ててはいけない。
    // max が 1 以上なら max 個で打ち切り、残りを最後の要素にまとめる。
    builtins_["RE_SPLIT"] = [this, makeRegex, clearReState, toWide, fromWide](const std::vector<Value>& args) -> Value {
        clearReState();
        std::vector<Value> out;
        if (args.size() < 2) return Value(out);
        try {
            std::wregex re = makeRegex(args[1].asString());
            const std::wstring s = toWide(args[0].asString());
            const int maxParts = (args.size() >= 3) ? args[2].asInt() : 0;
            size_t pieceStart = 0;
            for (std::wsregex_iterator it(s.begin(), s.end(), re), end; it != end; ++it) {
                if (maxParts > 0 && static_cast<int>(out.size()) + 1 >= maxParts) break;
                const std::wsmatch& m = *it;
                const size_t pos = static_cast<size_t>(m.position(0));
                out.emplace_back(fromWide(s.substr(pieceStart, pos - pieceStart)));
                reMatchStrings_.emplace_back(fromWide(m.str(0)));
                reMatchPositions_.emplace_back(static_cast<int>(pos));
                reMatchLengths_.emplace_back(static_cast<int>(m.length(0)));
                pieceStart = pos + static_cast<size_t>(m.length(0));
            }
            out.emplace_back(fromWide(s.substr(pieceStart)));
        } catch (const std::exception& e) {
            std::cerr << "[VM] RE_SPLIT regex error: " << e.what() << std::endl;
        }
        return Value(out);
    };
    
    // RE_ASEARCH(array, pattern) - Return index of first array element matching regex.
    builtins_["RE_ASEARCH"] = [this, makeRegex, toWide](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(-1);
        if (args[0].getType() != Value::Type::Array) return Value(-1);
        std::wregex re;
        try { re = makeRegex(args[1].asString()); }
        catch (...) { return Value(-1); }
        const auto& arr = args[0].asArray();
        for (size_t i = 0; i < arr.size(); ++i) {
            try {
                if (std::regex_search(toWide(arr[i].asString()), re)) return Value(static_cast<int>(i));
            } catch (...) {}
        }
        return Value(-1);
    };

    // RE_ASEARCHEX(array, pattern) - Return array of all matching element indices.
    builtins_["RE_ASEARCHEX"] = [this, makeRegex, toWide](const std::vector<Value>& args) -> Value {
        std::vector<Value> out;
        if (args.size() < 2) return Value(out);
        if (args[0].getType() != Value::Type::Array) return Value(out);
        std::wregex re;
        try { re = makeRegex(args[1].asString()); }
        catch (...) { return Value(out); }
        const auto& arr = args[0].asArray();
        for (size_t i = 0; i < arr.size(); ++i) {
            try {
                if (std::regex_search(toWide(arr[i].asString()), re)) out.push_back(Value(static_cast<int>(i)));
            } catch (...) {}
        }
        return Value(out);
    };
    
    // ===== Encoding/Decoding Functions =====
    // URL encode/decode helpers
    auto url_encode = [](const std::string& s, bool plus) {
        std::string out;
        out.reserve(s.size() * 3);
        static const char* hex = "0123456789ABCDEF";
        for (unsigned char c : s) {
            bool unreserved = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c=='.' || c=='_' || c=='-';
            if (unreserved) {
                out.push_back(static_cast<char>(c));
            } else if (c == ' ' && plus) {
                out.push_back('+');
            } else {
                out.push_back('%');
                out.push_back(hex[(c >> 4) & 0xF]);
                out.push_back(hex[c & 0xF]);
            }
        }
        return out;
    };
    auto url_decode = [](const std::string& s, bool plus) {
        std::string out;
        out.reserve(s.size());
        for (size_t i = 0; i < s.size(); ++i) {
            unsigned char c = s[i];
            if (c == '%' && i + 2 < s.size()) {
                auto hexval = [](unsigned char h) -> int {
                    if (h >= '0' && h <= '9') return h - '0';
                    if (h >= 'a' && h <= 'f') return 10 + (h - 'a');
                    if (h >= 'A' && h <= 'F') return 10 + (h - 'A');
                    return -1;
                };
                int hi = hexval(s[i+1]);
                int lo = hexval(s[i+2]);
                if (hi >= 0 && lo >= 0) {
                    out.push_back(static_cast<char>((hi << 4) | lo));
                    i += 2;
                } else {
                    out.push_back('%');
                }
            } else if (plus && c == '+') {
                out.push_back(' ');
            } else {
                out.push_back(static_cast<char>(c));
            }
        }
        return out;
    };

    // STRENCODE(str, encoding) - Encode string (supports "url" / "url+" / "base64")
    builtins_["STRENCODE"] = [url_encode](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string enc = (args.size() >= 2) ? args[1].asString() : std::string("url");
        for (auto& ch : enc) ch = static_cast<char>(std::tolower(ch));
        if (enc == "base64") {
            return Value(Base64::encode(args[0].asString()));
        } else {
            bool plus = (enc.find("url+") != std::string::npos) || (enc == "url");
            return Value(url_encode(args[0].asString(), plus));
        }
    };
    
    // STRDECODE(str, encoding) - Decode string (supports "url" / "url+" / "base64")
    builtins_["STRDECODE"] = [url_decode](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string enc = (args.size() >= 2) ? args[1].asString() : std::string("url");
        for (auto& ch : enc) ch = static_cast<char>(std::tolower(ch));
        if (enc == "base64") {
            return Value(Base64::decode(args[0].asString()));
        } else {
            bool plus = (enc.find("url+") != std::string::npos) || (enc == "url");
            return Value(url_decode(args[0].asString(), plus));
        }
    };
    
    // GETSTRURLENCODE, GETSTRURLDECODE - URL encode/decode with '+' for spaces
    builtins_["GETSTRURLENCODE"] = [url_encode](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(url_encode(args[0].asString(), true));
    };
    builtins_["GETSTRURLDECODE"] = [url_decode](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(url_decode(args[0].asString(), true));
    };
    
    // STRDIGEST(str, algorithm) - String hash/digest (md5/sha1/crc32)
    builtins_["STRDIGEST"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value("");
        std::string algo = args[1].asString();
        for (auto& ch : algo) ch = static_cast<char>(std::tolower(ch));
        std::string s = args[0].asString();
        if (algo == "md5") return Value(md5_hex(s));
        if (algo == "sha1") return Value(sha1_hex(s));
        if (algo == "crc32") return Value(crc32_hex(s));
        return Value("");
    };
    
    // CHARSETLIB/CHARSETLIBEX are registered later (Phase 8) with real state.

    builtins_["CHARSETTEXTTOID"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || args[0].getType() != Value::Type::String) {
            lastError_ = args.empty() ? 8 : 9;
            return Value();
        }
        if (const auto* charset = findYayaCharset(args[0])) return Value(charset->id);
        lastError_ = 12;
        return Value(-1);
    };

    builtins_["CHARSETIDTOTEXT"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || (args[0].getType() != Value::Type::Integer && args[0].getType() != Value::Type::Real)) {
            lastError_ = args.empty() ? 8 : 9;
            return Value();
        }
        if (const auto* charset = findYayaCharset(args[0])) return Value(charset->label);
        // Preserve Windows code page inputs accepted by earlier Ourin builds.
        switch (args[0].asInt64()) {
            case 65001: return Value("UTF-8");
            case 932: return Value("Shift_JIS");
            case 20932: return Value("EUC-JP");
            case 50220: return Value("ISO-2022-JP");
            case 20127: return Value("US-ASCII");
            default: return Value("default");
        }
    };

    // ZEN2HAN(str) - Convert full-width ASCII/space to half-width
    builtins_["ZEN2HAN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(convertZenToHan(args[0].asString()));
    };

    // HAN2ZEN(str) - Convert half-width ASCII/space to full-width
    builtins_["HAN2ZEN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(convertHanToZen(args[0].asString()));
    };
    
    // ===== Additional Variable/Function Management =====
    
    // The optional argument is a different save file; omission or an empty name uses YAYA's default.
    builtins_["SAVEVAR"] = [this](const std::vector<Value>& args) -> Value {
        return Value(saveVariableFile(args.empty() ? "" : args[0].asString()) ? 1 : 0);
    };
    builtins_["RESTOREVAR"] = [this](const std::vector<Value>& args) -> Value {
        return Value(restoreVariableFile(args.empty() ? "" : args[0].asString()) ? 1 : 0);
    };

    // DUMPVAR() - Dump all variables (for debugging)
    builtins_["DUMPVAR"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        std::string result;
        for (const auto& pair : variables_) {
            result += pair.first + " = " + pair.second.asString() + "\n";
        }
        return Value(result);
    };

    // REGISTERTEMPVAR(name) - Register a variable name as temporary so that
    // SAVEVAR excludes it (mirrors yaya-dic SHIORI3FW.RegisterTempVar at the
    // builtin level so it works even when the framework is absent).
    builtins_["REGISTERTEMPVAR"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string name = args[0].asString();
        if (name.empty()) return Value(0);
        if (std::find(tempVarNames_.begin(), tempVarNames_.end(), name) == tempVarNames_.end()) {
            tempVarNames_.push_back(name);
        }
        return Value(1);
    };
    // UNREGISTERTEMPVAR(name) - Remove a name from the temp-var set.
    builtins_["UNREGISTERTEMPVAR"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string name = args[0].asString();
        auto it = std::find(tempVarNames_.begin(), tempVarNames_.end(), name);
        if (it == tempVarNames_.end()) return Value(0);
        tempVarNames_.erase(it);
        return Value(1);
    };

    // LOGGING(message...) - 引数をログへ出力する（本家仕様: logger へ書き込み＋改行）。
    // Ourin では yaya_core の stderr が Swift 側/テストの Pipe に回収されるため stderr へ出す。
    builtins_["LOGGING"] = [](const std::vector<Value>& args) -> Value {
        std::string line;
        for (size_t i = 0; i < args.size(); i++) {
            if (i > 0) line += ", ";
            line += args[i].asString();
        }
        std::cerr << "[YAYA][LOGGING] " << line << std::endl;
        return Value(1);
    };
    
    // ZEN2HAN(text) - Convert full-width ASCII/space to half-width
    builtins_["ZEN2HAN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(convertZenToHan(args[0].asString()));
    };

    // HAN2ZEN(text) - Convert half-width ASCII/space to full-width
    builtins_["HAN2ZEN"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        return Value(convertHanToZen(args[0].asString()));
    };
    
    // LETTONAME(varname, value) - Assign to variable by name
    builtins_["LETTONAME"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        std::string varName = args[0].asString();
        setVariable(varName, args[1]);
        return Value(1);
    };
    
    // LSO() - 直近の parallel（本家 {a,b,c} ランダム選択構文相当）で選ばれた候補の
    // インデックスを返す。未選択（一度も評価されていない）場合は -1。
    builtins_["LSO"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value(lastSelectedIndex_);
    };
    
    // ISEVALUABLE(str) - Check if string is evaluable (Phase 10).
    // Returns 1 only if the string parses as a complete expression with no
    // trailing tokens. A bare function name or variable is also evaluable.
    builtins_["ISEVALUABLE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        std::string s = args[0].asString();
        if (s.empty()) return Value(0);
        // A bare function name or variable is evaluable.
        if (hasFunction(s) || builtins_.find(s) != builtins_.end()) return Value(1);
        // Parse as a single expression; require full consumption.
        try {
            Lexer lexer(s);
            Parser parser(lexer.tokenize());
            std::string err;
            return Value(parser.parseExpressionOnly(err) ? 1 : 0);
        } catch (...) {
            return Value(0);
        }
    };
    
    // DICLOAD(filename) - Load dictionary file at runtime (Phase 6).
    // Resolves under ghost/master through the DictionaryManager callback.
    builtins_["DICLOAD"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) { lastError_ = 1; return Value(0); }
        if (!callback_) { lastError_ = 1; return Value(0); }
        std::string path = args[0].asString();
        std::string encoding = (args.size() >= 2) ? args[1].asString() : "";
        if (hasLiveWorkers()) { lastError_ = 1; return Value(0); }
        bool ok = callback_->dicLoad(path, encoding);
        if (!ok) lastError_ = 1;
        return Value(ok ? 1 : 0);
    };

    // DICUNLOAD(filename) - Unload dictionary file at runtime (Phase 6).
    builtins_["DICUNLOAD"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) { lastError_ = 1; return Value(0); }
        if (!callback_) { lastError_ = 1; return Value(0); }
        // 動作中のスレッドが実行している関数の定義を消すと壊れるので、その間は受け付けない。
        if (hasLiveWorkers()) { lastError_ = 1; return Value(0); }
        bool ok = callback_->dicUnload(args[0].asString());
        if (!ok) lastError_ = 1;
        return Value(ok ? 1 : 0);
    };
    
    // UNDEFFUNC(funcname) - Disable all declarations of a function (Phase 5/6).
    builtins_["UNDEFFUNC"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        return Value(undefFunction(args[0].asString()) ? 1 : 0);
    };
    
    // ===== Additional System/Utility Functions =====
    
    // EXECUTE(command[, arguments]) / EXECUTE_WAIT(command[, arguments])
    // 実行は必ずホストへ委ね、ホスト側の確認・許可リストを通す。yaya_core 自身はシェルを起動しない（#255）。
    builtins_["EXECUTE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        if (!callback_) { lastError_ = 501; return Value(0); }
        const auto response = callback_->executeCommandWithArguments(args[0].asString(), false,
            args.size() > 1 ? args[1].asString() : "");
        if (!response.value("ok", false)) { lastError_ = response.value("status", 501); return Value(0); }
        return Value(1);
    };

    builtins_["EXECUTE_WAIT"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        if (!callback_) { lastError_ = 501; return Value(-1); }
        const auto response = callback_->executeCommandWithArguments(args[0].asString(), true,
            args.size() > 1 ? args[1].asString() : "");
        if (!response.value("ok", false)) { lastError_ = response.value("status", 501); return Value(-1); }
        return Value(response.value("exit_code", 0));
    };
    
    // SLEEP(milliseconds) - Sleep
    // 本家と同じく成功 0・失敗 -1。ワーカースレッドでは実行権を手放して待ち、
    // 中断（THREADSTOP / unload）を求められたら早く戻る。
    builtins_["SLEEP"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !(args[0].isInt() || args[0].isReal())) {
            lastError_ = args.empty() ? 8 : 9;
            return Value(-1);
        }
        const std::int64_t ms = args[0].asInt64();
        if (ms <= 0) {
            lastError_ = 9;
            return Value(-1);
        }
        if (activeWorker_ != nullptr) {
            waitReleased(ms, nullptr);
            if (activeWorker_ != nullptr &&
                activeWorker_->stopRequested.load(std::memory_order_relaxed)) {
                ctl_ = CtlStop;
            }
            return Value(0);
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(ms));
        return Value(0);
    };
    
    // GETMEMINFO() - memoryload,totalphys,availphys,totalvirtual,availvirtual
    builtins_["GETMEMINFO"] = [](const std::vector<Value>& args) -> Value {
        (void)args;
        std::vector<Value> result;
        for (const auto value : currentMemoryInfo()) {
            result.emplace_back(Value(value));
        }
        return Value(result);
    };
    
    // READFMO(name) - FMO（Forged Memory Object）のスナップショットを読み込む。
    // 戻り値は SSP 互換の `id.key\x01value\r\n` 形式の文字列（buildSnapshot と同一）。
    // name は FMO 名（慣例 "Sakura"）。Ourin は単一 FMO のみ保持するため name は参照のみ。
    // ホスト（Swift）へ同期 IPC で問い合わせ、現在の FMO 内容を取得する。
    builtins_["READFMO"] = [this](const std::vector<Value>& args) -> Value {
        if (!callback_) return Value("");
        std::string name = args.empty() ? std::string("Sakura") : args[0].asString();
        try {
            nlohmann::json resp = callback_->fmoOperation("read", nlohmann::json{{"name", name}});
            if (resp.value("ok", false)) {
                return Value(resp.value("snapshot", std::string()));
            }
        } catch (...) {}
        return Value("");
    };
    
    // SETTAMAHWND(hwnd) - Windows のログ受信先指定を macOS の論理設定として保持する。
    // Ourin では HWND を直接参照できないため、GETSETTING("tama.hwnd") から読み戻せる
    // 数値状態として扱う。Windows 実装のウィンドウ送信そのものはホスト側の責務。
    builtins_["SETTAMAHWND"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) {
            lastError_ = 8;
            return Value(0);
        }
        settings_["tama.hwnd"] = Value(args[0].asInt64());
        return Value(0);
    };
    
    // TRANSLATE(str, from, to) - 文字集合の対応変換（本家 yaya-shiori sysfunc.cpp 準拠）。
    // from/to は '-' 範囲展開（例 "a-z"、範囲上限256文字）と '\' エスケープに対応。
    // to が from より短い場合は to の末尾文字で充填、to が空の場合は該当文字を削除する。
    builtins_["TRANSLATE"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 3) return Value(-1);

        // '-' 範囲と '\' エスケープを展開してコードポイント列にする
        auto processSyntax = [](const std::string& spec) -> std::vector<uint32_t> {
            std::vector<uint32_t> cps = decodeUtf8(spec);
            std::vector<uint32_t> out;
            size_t n = cps.size();
            for (size_t i = 0; i < n; i++) {
                if (cps[i] == '-') {
                    if (i >= n - 1 || out.empty()) {
                        // '-' が閉じていない/開いていない: リテラル扱い（本家は警告のみ）
                        out.push_back('-');
                        continue;
                    }
                    i++;
                    uint32_t start = out.back();
                    out.pop_back();
                    uint32_t end = cps[i];
                    if (start > end) {
                        // ゼロ要素として続行（本家同様）
                    } else if (start == end) {
                        out.push_back(start);
                    } else {
                        if (end - start >= 256) end = start + 255; // 範囲上限（本家同様）
                        for (uint32_t c = start; c <= end; c++) out.push_back(c);
                    }
                } else if (cps[i] == '\\') {
                    if (i >= n - 1) {
                        out.push_back('-');
                        continue;
                    }
                    i++;
                    switch (cps[i]) {
                        case 'a': out.push_back('\a'); break;
                        case 'b': out.push_back('\b'); break;
                        case 'e': out.push_back(0x1b); break;
                        case 'f': out.push_back('\f'); break;
                        case 'n': out.push_back('\n'); break;
                        case 'r': out.push_back('\r'); break;
                        case 't': out.push_back('\t'); break;
                        case 'v': out.push_back('\v'); break;
                        case '0': out.push_back(0); break;
                        default:  out.push_back(cps[i]); break; // '\\' '\-' 等はその文字
                    }
                } else {
                    out.push_back(cps[i]);
                }
            }
            return out;
        };

        std::vector<uint32_t> str = decodeUtf8(args[0].asString());
        std::vector<uint32_t> repFrom = processSyntax(args[1].asString());
        std::vector<uint32_t> repTo = processSyntax(args[2].asString());

        if (repFrom.size() > repTo.size() && !repTo.empty()) {
            uint32_t pad = repTo.back();
            while (repFrom.size() > repTo.size()) repTo.push_back(pad);
        }
        bool isDelete = repTo.empty();

        std::string result;
        result.reserve(args[0].asString().size());
        for (uint32_t cp : str) {
            bool matched = false;
            for (size_t r = 0; r < repFrom.size(); r++) {
                if (cp == repFrom[r]) {
                    matched = true;
                    if (!isDelete) appendUtf8(result, repTo[r]);
                    break;
                }
            }
            if (!matched) appendUtf8(result, cp);
        }
        return Value(result);
    };
    
    // LICENSE() - Get license information
    builtins_["LICENSE"] = [](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value("YAYA_core - YAYA interpreter for Ourin\nBased on YAYA specification");
    };
    
    // SPLITPATH returns the Windows drive, parent (including separator), stem and extension.
    builtins_["SPLITPATH"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(std::vector<Value>());
        std::string name = args[0].asString();
        std::string drive;
        if (name.size() >= 2 && name[1] == ':' && std::isalpha(static_cast<unsigned char>(name[0]))) {
            drive = name.substr(0, 2);
            name.erase(0, 2);
        }
        std::string parent;
        if (const auto separator = name.find_last_of("/\\"); separator != std::string::npos) {
            parent = name.substr(0, separator + 1);
            name.erase(0, separator + 1);
        }
        std::string extension;
        if (const auto period = name.rfind('.'); period != std::string::npos) {
            extension = name.substr(period);
            name.erase(period);
        }
        return Value(std::vector<Value>{Value(drive), Value(parent), Value(name), Value(extension)});
    };
    
    // GETSTRBYTES(str[, charset])
    builtins_["GETSTRBYTES"] = [this](const std::vector<Value>& args) -> Value {
        const auto& values = args.size() == 1 && args[0].isArray() ? args[0].asArray() : args;
        if (values.empty()) { lastError_ = 8; return Value(0); }
        const auto* charset = values.size() > 1 ? findYayaCharset(values[1]) : &yayaCharsets[0];
        if (!charset) { lastError_ = 12; return Value(0); }
        return Value(yayaByteCount(values[0].asString(), *charset));
    };
    
    // ASEARCHEX(key, values...) - all matching indices
    builtins_["ASEARCHEX"] = [](const std::vector<Value>& args) -> Value {
        return searchArrayValues(args, true);
    };

    // ASEARCHPOS(array, value, start) - 配列内を start 位置から検索し最初に見つかった
    // 要素のインデックスを返す。見つからなければ -1。start 省略時は 0（ASEARCH と同等）。
    builtins_["ASEARCHPOS"] = [](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(-1);
        if (args[0].getType() != Value::Type::Array) return Value(-1);

        const auto& arr = args[0].asArray();
        const Value& searchVal = args[1];
        int start = (args.size() >= 3) ? args[2].asInt() : 0;

        if (start < 0) start = 0;

        for (size_t i = static_cast<size_t>(start); i < arr.size(); i++) {
            if (arr[i] == searchVal) {
                return Value(static_cast<int>(i));
            }
        }
        return Value(-1);
    };
    
    // Legacy no-argument GETDELIM (variable arguments are handled in executeNode).
    builtins_["GETDELIM"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value(arrayDelimiter_);
    };

    // Legacy SETDELIM(delimiter), used by the no-delimiter SPLIT extension.
    builtins_["SETDELIM"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        arrayDelimiter_ = args[0].asString();
        return Value(1);
    };
    
    // GETSETTING(key) - Get setting value (Phase 7).
    builtins_["GETSETTING"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        // YAYA の coreinfo.*（path はモジュールのフォルダ、末尾区切り付き）
        const std::string key = args[0].asString();
        if (key == "coreinfo.path") {
            std::string root = ghostRootPath_;
            if (!root.empty() && root.back() != '/') root += '/';
            return Value(root);
        }
        if (key == "coreinfo.name") return Value("YAYA");
        if (key == "coreinfo.author") return Value("YAYA development team / Ourin yaya_core");
        if (key == "coreinfo.version") return Value("YAYA for Ourin");
        if (key == "coreinfo.savefile") return Value(defaultVariablePath());
        if (key == "coreinfo.mode") return Value("normal");
        auto it = settings_.find(key);
        return (it != settings_.end()) ? it->second : Value("");
    };

    // SETSETTING(key, value) - Set setting value (Phase 7).
    builtins_["SETSETTING"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        settings_[args[0].asString()] = args[1];
        return Value(1);
    };

    // GETLASTERROR() - Get last error code (Phase 7).
    builtins_["GETLASTERROR"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value(lastError_);
    };

    // SETLASTERROR(code) - Set last error code (Phase 7).
    builtins_["SETLASTERROR"] = [this](const std::vector<Value>& args) -> Value {
        lastError_ = args.empty() ? 0 : args[0].asInt();
        if (args.size() >= 2) lastErrorDesc_ = args[1].asString();
        return Value(1);
    };

    // GETERRORLOG() - Get accumulated error log (Phase 7/10).
    builtins_["GETERRORLOG"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        std::string s;
        for (size_t i = 0; i < errorLog_.size(); ++i) {
            if (i) s += "\n";
            s += errorLog_[i];
        }
        return Value(s);
    };

    // CLEARERRORLOG() - Clear error log
    builtins_["CLEARERRORLOG"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        errorLog_.clear();
        lastError_ = 0;
        lastErrorDesc_.clear();
        return Value(1);
    };

    // GETCALLSTACK() - Get call stack (Phase 10). Returns array of active frames
    // (best-effort: reports current recursion depth).
    builtins_["GETCALLSTACK"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value(std::vector<Value>{Value(recursion_depth_)});
    };
    
    // GETFUNCINFO(funcname) - Get function information (Phase 5).
    // Returns: array [type, overload_count, source_id] or empty if not found.
    builtins_["GETFUNCINFO"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(std::vector<Value>{});
        auto it = functions_.find(args[0].asString());
        if (it == functions_.end() || it->second.empty()) return Value(std::vector<Value>{});
        std::vector<Value> info;
        info.push_back(Value(it->second.front().node ? it->second.front().node->functionType : ""));
        int enabled = 0;
        for (const auto& d : it->second) if (d.enabled) enabled++;
        info.push_back(Value(enabled));
        info.push_back(Value(it->second.front().sourceId));
        return Value(info);
    };
    
    // LOADLIB(filename) - Load SAORI library
    builtins_["LOADLIB"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        if (!callback_) return Value(0);

        nlohmann::json params;
        params["module"] = args[0].asString();
        auto result = callback_->pluginOperation("saori_load", params);
        bool ok = result.value("ok", false);
        return Value(ok ? 1 : 0);
    };
    
    // UNLOADLIB(filename) - Unload SAORI library
    builtins_["UNLOADLIB"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        if (!callback_) return Value(0);

        nlohmann::json params;
        params["module"] = args[0].asString();
        auto result = callback_->pluginOperation("saori_unload", params);
        bool ok = result.value("ok", false);
        return Value(ok ? 1 : 0);
    };
    
    // REQUESTLIB(filename, request_text[, charset]) - Request from SAORI library.
    // Phase 8: parses the SAORI HTTP-like response, sets Result as the return value,
    // and stores extra Value0/Value1... in valueex (accessible via valueex builtin).
    const auto requestLibrary = [this](const std::vector<Value>& args, bool generated) -> Value {
        saoriValueex_.clear();
        if (args.size() < 2) return Value("");
        if (!callback_) return Value("");

        nlohmann::json params;
        const auto module = args[0].asString();
        params["module"] = module;
        params["request"] = args[1].asString();
        params["charset"] = saoriRequestCharset(module, args.size() >= 3 ? args[2].asString() : "UTF-8");
        // Only host-generated FUNCTIONEX requests use the module's advertised
        // charset. Preserve raw REQUESTLIB and explicit CHARSETLIB[EX] choices.
        if (generated && saoriCharset_.empty() && !saoriModuleCharsets_.count(saoriModuleKey(module))) {
            params["negotiateCharset"] = true;
        }

        auto result = callback_->pluginOperation("saori_request", params);
        bool ok = result.value("ok", false);
        if (!ok) {
            lastError_ = result.value("status", 1);
            return Value("");
        }

        std::string responseText;
        if (result.contains("response") && result["response"].is_string()) {
            responseText = result["response"].get<std::string>();
        } else if (result.contains("result") && result["result"].is_string()) {
            responseText = result["result"].get<std::string>();
        }

        // Ourin's parsed SAORI shim must keep a 204 response as no value.
        // Unlike an intentional empty Result on 200, it is not an empty-string
        // output candidate. This also matches the plugin framework's FUNCTIONEX
        // wrapper, which emits no result when a command produces no content.
        std::istringstream statusLine(responseText.substr(0, responseText.find("\r\n")));
        std::string protocol, statusCode;
        statusLine >> protocol >> statusCode;
        if (protocol == "SAORI/1.0" && statusCode == "204") return Value();

        // The host may return a pre-parsed Result directly; prefer it when present.
        if (result.contains("result") && result["result"].is_string()) {
            std::string res = result["result"].get<std::string>();
            // Still collect extras if the host provided them.
            if (result.contains("values") && result["values"].is_array()) {
                for (const auto& v : result["values"]) {
                    saoriValueex_.push_back(Value(v.is_string() ? v.get<std::string>()
                                                                : v.dump()));
                }
            }
            return Value(res);
        }

        // Parse the raw SAORI response: "SAORI/1.0 200 OK\r\nResult: ...\r\nValue0: ...\r\n\r\n"
        std::string resultValue;
        std::map<std::string, std::string> headers;
        {
            auto normalizeHeaderName = [](std::string key) {
                std::transform(key.begin(), key.end(), key.begin(),
                               [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
                return key;
            };
            // Normalize CRLF parsing
            size_t lineStart = 0;
            bool firstLine = true;
            while (lineStart <= responseText.size()) {
                size_t lineEnd = responseText.find("\r\n", lineStart);
                std::string line;
                if (lineEnd == std::string::npos) {
                    line = responseText.substr(lineStart);
                    lineStart = responseText.size() + 1;
                } else {
                    line = responseText.substr(lineStart, lineEnd - lineStart);
                    lineStart = lineEnd + 2;
                }
                if (line.empty()) break;
                if (firstLine) { firstLine = false; continue; }
                auto colon = line.find(':');
                if (colon == std::string::npos) continue;
                std::string key = line.substr(0, colon);
                std::string val = line.substr(colon + 1);
                if (!val.empty() && (val.front() == ' ' || val.front() == '\t')) val.erase(0, 1);
                headers[normalizeHeaderName(key)] = val;
            }
        }

        auto itResult = headers.find("result");
        if (itResult != headers.end()) {
            resultValue = itResult->second;
        }
        // Collect every ValueN header in numeric order. Do not stop at a gap:
        // a SAORI module may omit an optional value while still returning a
        // later value (for example Value0 and Value2 only).
        std::map<int, std::string> indexedValues;
        for (const auto& [key, value] : headers) {
            if (key.rfind("value", 0) != 0) continue;
            const std::string suffix = key.substr(5);
            if (suffix.empty() || !std::all_of(suffix.begin(), suffix.end(),
                                               [](unsigned char c) { return std::isdigit(c); })) {
                continue;
            }
            try {
                const long long index = std::stoll(suffix);
                if (index >= 0 && index <= std::numeric_limits<int>::max()) {
                    indexedValues[static_cast<int>(index)] = value;
                }
            } catch (...) {
                // Ignore malformed or out-of-range Value headers.
            }
        }
        for (const auto& [index, value] : indexedValues) {
            (void)index;
            saoriValueex_.push_back(Value(value));
        }
        return Value(resultValue);
    };
    builtins_["REQUESTLIB"] = [requestLibrary](const std::vector<Value>& args) {
        return requestLibrary(args, false);
    };

    // CHARSETLIB(charset) - Set the default charset used for subsequent SAORI requests.
    builtins_["CHARSETLIB"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(saoriCharset_.empty() ? "UTF-8" : saoriCharset_);
        const auto charset = saoriCharsetLabel(args.front());
        if (!charset.empty()) saoriCharset_ = charset;
        return Value();
    };

    // CHARSETLIBEX(module[, charset]) - Read or set one library's wire charset.
    builtins_["CHARSETLIBEX"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || args.front().getType() != Value::Type::String) return Value();
        const auto module = args.front().asString();
        if (module.empty()) return Value();
        if (args.size() == 1) return Value(saoriRequestCharset(module));
        const auto charset = saoriCharsetLabel(args[1]);
        if (!charset.empty()) saoriModuleCharsets_[saoriModuleKey(module)] = charset;
        return Value();
    };

    // valueex() - Array of extra SAORI return values from the last REQUESTLIB.
    builtins_["valueex"] = [this](const std::vector<Value>& args) -> Value {
        (void)args;
        return Value(saoriValueex_);
    };

    // valueexN accessors (valueex0, valueex1, ...)
    auto makeValueexN = [this](std::size_t n) -> std::function<Value(const std::vector<Value>&)> {
        return [this, n](const std::vector<Value>&) -> Value {
            if (n < saoriValueex_.size()) return saoriValueex_[n];
            return Value("");
        };
    };
    for (std::size_t i = 0; i < fixedSaoriValueCount; ++i) {
        builtins_["valueex" + std::to_string(i)] = makeValueexN(i);
    }

    // FUNCTIONLOAD(path) / FUNCTIONEX(path, args...) / SAORI(path, args...) - yaya-dic SAORI wrappers.
    // These mirror the standard yaya_base helpers so ghosts that call them directly still work.
    builtins_["FUNCTIONLOAD"] = builtins_["LOADLIB"];
    builtins_["FUNCTIONEX"] = [this, requestLibrary](const std::vector<Value>& args) -> Value {
        // Dictionary wrappers can forward their entire _argv as a single value.
        const auto& forwarded = args.size() == 1 && args.front().getType() == Value::Type::Array
            ? args.front().asArray() : args;
        if (forwarded.empty()) return Value("");
        // Build a SAORI/1.0 request from the argument list.
        const auto module = forwarded.front().asString();
        std::string req = "EXECUTE SAORI/1.0\r\nCharset: " + saoriRequestCharset(module) + "\r\n";
        for (size_t i = 1; i < forwarded.size(); ++i) {
            req += "Argument" + std::to_string(i - 1) + ": " + forwarded[i].asString() + "\r\n";
        }
        req += "\r\n";
        std::vector<Value> libArgs = { Value(module), Value(req) };
        return callBuiltin("TOAUTOEX", {requestLibrary(libArgs, true)});
    };
    builtins_["SAORI"] = builtins_["FUNCTIONEX"];
    
    // GETTYPEEX(value) - Get extended type information
    builtins_["GETTYPEEX"] = [](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("void");
        switch (args[0].getType()) {
            case Value::Type::Void: return Value("void");
            case Value::Type::Integer: return Value("int");
            case Value::Type::Real: return Value("real");
            case Value::Type::String: return Value("str");
            case Value::Type::Array: return Value("array");
            case Value::Type::Dictionary: return Value("dict");
            default: return Value("unknown");
        }
    };
    
    // TOAUTO/CVAUTO の文字列自動変換。
    // YAYA は整数文字列（符号付き十進）を Integer、ドットを1つだけ含む
    // 数値文字列を Real、それ以外を String として返す。
    auto isIntegerText = [](const std::string& text) -> bool {
        if (text.empty()) return false;
        const size_t start = (text.front() == '-' || text.front() == '+') ? 1 : 0;
        if (start == text.size() || text.size() - start > 19) return false;
        for (size_t i = start; i < text.size(); ++i) {
            if (text[i] < '0' || text[i] > '9') return false;
        }
        try {
            size_t consumed = 0;
            (void)std::stoll(text, &consumed, 10);
            return consumed == text.size();
        } catch (...) {
            return false;
        }
    };

    auto isRealText = [isIntegerText](const std::string& text) -> bool {
        if (text.empty() || isIntegerText(text)) return false;
        const size_t start = (text.front() == '-' || text.front() == '+') ? 1 : 0;
        if (start == text.size()) return false;
        size_t dotCount = 0;
        size_t digitCount = 0;
        for (size_t i = start; i < text.size(); ++i) {
            if (text[i] == '.') {
                ++dotCount;
            } else if (text[i] >= '0' && text[i] <= '9') {
                ++digitCount;
            } else {
                return false;
            }
        }
        if (dotCount != 1 || digitCount == 0) return false;
        try {
            size_t consumed = 0;
            (void)std::stod(text, &consumed);
            return consumed == text.size();
        } catch (...) {
            return false;
        }
    };

    auto autoConvert = [isIntegerText, isRealText](const Value& value, bool preserveFormatting) -> Value {
        if (value.getType() != Value::Type::String) return value;
        const std::string text = value.asString();
        try {
            if (isIntegerText(text)) {
                Value converted(static_cast<std::int64_t>(std::stoll(text, nullptr, 10)));
                if (!preserveFormatting || converted.asString() == text) return converted;
                return value;
            }
            if (isRealText(text)) {
                Value converted(std::stod(text));
                if (!preserveFormatting || converted.asString() == text) return converted;
                return value;
            }
        } catch (...) {
            // 変換不能な値は元の文字列を保持する（YAYA の TOAUTO と同じ）。
        }
        return value;
    };

    builtins_["TOAUTO"] = [autoConvert](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value();
        return autoConvert(args[0], false);
    };

    // TOAUTOEX は数値化後の文字列表現が入力と完全一致する場合だけ変換する。
    // 例: "123" は Integer、"001" は String のまま。
    builtins_["TOAUTOEX"] = [autoConvert](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value();
        return autoConvert(args[0], true);
    };

    // CVAUTO, CVAUTOEX は VM の値渡し API では代入先参照を受け取れないため、
    // 変換結果を返す関数として実装する（通常の `x = CVAUTO(v)` と互換）。
    builtins_["CVAUTO"] = builtins_["TOAUTO"];
    builtins_["CVAUTOEX"] = builtins_["TOAUTOEX"];
    

    // ===== ハッシュ型（YAYA Tc600 系）=====
    // キーの規則は Value::hashKey（整数と整数表記の文字列は同じキー、VOID と空文字列は同じキー）。

    // IHASH([key, value, ...]) - ハッシュを作る。同じキーは先に書いたほうが残る。
    builtins_["IHASH"] = [](const std::vector<Value>& args) -> Value {
        Value::Dict dict;
        for (size_t i = 0; i < args.size(); i += 2) {
            dict.emplace(Value::hashKey(args[i]), i + 1 < args.size() ? args[i + 1] : Value());
        }
        return Value(std::move(dict));
    };

    builtins_["HASH_KEYS"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !args[0].isDict()) {
            lastError_ = args.empty() ? 8 : 9;
            return Value();
        }
        Value::Array keys;
        const auto& dict = args[0].asDict();
        keys.reserve(dict.size());
        for (const std::string* key : Value::sortedHashKeys(dict)) {
            keys.push_back(Value::hashKeyValue(*key));
        }
        return Value(std::move(keys));
    };

    builtins_["HASH_VALUES"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !args[0].isDict()) {
            lastError_ = args.empty() ? 8 : 9;
            return Value();
        }
        Value::Array values;
        const auto& dict = args[0].asDict();
        values.reserve(dict.size());
        for (const std::string* key : Value::sortedHashKeys(dict)) {
            values.push_back(dict.find(*key)->second);
        }
        return Value(std::move(values));
    };

    // HASH_EXIST(key, hash)
    builtins_["HASH_EXIST"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) {
            lastError_ = 8;
            return Value();
        }
        if (args[0].isDict() || args[0].isArray() || !args[1].isDict()) {
            lastError_ = 9;
            return Value();
        }
        return Value(args[1].dictFind(args[0]) != nullptr ? 1 : 0);
    };

    builtins_["HASH_SIZE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !args[0].isDict()) {
            lastError_ = args.empty() ? 8 : 9;
            return Value();
        }
        return Value(static_cast<std::int64_t>(args[0].asDict().size()));
    };

    // HASH_SPLIT(str, 要素の区切り, キーと値の区切り) - "a=1,b=2" のような文字列をハッシュにする。
    // 同じキーは先に出たほうが残る。区切りのない要素は値が VOID、キーが空の要素は捨てる。
    builtins_["HASH_SPLIT"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 3) {
            lastError_ = 8;
            return Value(Value::Dict());
        }
        const std::string target = args[0].asString();
        const std::string elementSeparator = args[1].asString();
        const std::string pairSeparator = args[2].asString();
        if (elementSeparator.empty() || pairSeparator.empty()) {
            lastError_ = 10;
            return Value(Value::Dict());
        }
        Value::Dict dict;
        size_t position = 0;
        while (position < target.size()) {
            const size_t found = target.find(elementSeparator, position);
            if (found == position) {
                position += elementSeparator.size();
                continue;
            }
            const std::string element = target.substr(
                position, found == std::string::npos ? std::string::npos : found - position);
            const size_t split = element.find(pairSeparator);
            if (split == std::string::npos) {
                dict.emplace(Value::hashKey(Value(element)), Value());
            } else if (split != 0) {
                dict.emplace(Value::hashKey(Value(element.substr(0, split))),
                             Value(element.substr(split + pairSeparator.size())));
            }
            if (found == std::string::npos) break;
            position = found + elementSeparator.size();
        }
        return Value(std::move(dict));
    };

    // PARSEHEADER(str[, conv]) - SHIORI / SSTP / HTTP のようなヘッダ形式を解析する。
    // start・header・key・value・rawvalue・body を持つハッシュを返す。conv が 0 以外なら
    // value と header の値を TOAUTOEX と同じ規則で変換する。改行は CRLF でも LF でもよい。
    builtins_["PARSEHEADER"] = [this, autoConvert](const std::vector<Value>& args) -> Value {
        if (args.empty() || !args[0].isString()) {
            lastError_ = args.empty() ? 8 : 9;
            return Value();
        }
        const bool convert = args.size() >= 2 && args[1].asInt64() != 0;
        const std::string& text = args[0].rawString();
        const size_t length = text.size();

        std::string start;
        std::string body;
        Value::Dict header;
        Value::Array keys;
        Value::Array values;
        Value::Array rawValues;

        size_t position = 0;
        bool first = true;
        while (position < length) {
            size_t end = text.find('\n', position);
            size_t next;
            if (end == std::string::npos) {
                end = length;
                next = length;
            } else {
                next = end + 1;
            }
            if (end > position && text[end - 1] == '\r') --end;
            if (end == position) {
                // 空行でヘッダ終わり
                body.assign(text, next, length - next);
                break;
            }
            size_t colon = std::string::npos;
            for (size_t i = position; i < end; ++i) {
                if (text[i] == ':') {
                    colon = i;
                    break;
                }
                if (text[i] == ' ' || text[i] == '\t') break;
            }
            if (colon == std::string::npos || colon == position) {
                if (first) start.assign(text, position, end - position);
            } else {
                size_t valueStart = colon + 1;
                if (valueStart < end && (text[valueStart] == ' ' || text[valueStart] == '\t')) ++valueStart;
                Value key(text.substr(position, colon - position));
                Value raw(text.substr(valueStart, end - valueStart));
                Value converted = convert ? autoConvert(raw, true) : raw;
                header[Value::hashKey(key)] = converted;   // 同じキーは後勝ち
                keys.push_back(std::move(key));
                rawValues.push_back(std::move(raw));
                values.push_back(std::move(converted));
            }
            first = false;
            position = next;
        }

        Value::Dict result;
        result.emplace("start", Value(std::move(start)));
        result.emplace("header", Value(std::move(header)));
        result.emplace("key", Value(std::move(keys)));
        result.emplace("value", Value(std::move(values)));
        result.emplace("rawvalue", Value(std::move(rawValues)));
        result.emplace("body", Value(std::move(body)));
        return Value(std::move(result));
    };

    // ===== 変数 1 個の直列化（Ourin 独自の拡張。固定した本家 Tc608-8 のソースには無い）=====

    // SERIALIZEVAR(name) - 変数の値を、変数ファイルの「値」と同じ書式の文字列にする。
    // 無い変数・VOID は VOID を返す。
    builtins_["SERIALIZEVAR"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) {
            lastError_ = 8;
            return Value();
        }
        const std::string name = args[0].asString();
        if (name.empty()) {
            lastError_ = 10;
            return Value();
        }
        const Value* slot = nullptr;
        if (name[0] == '_') {
            if (!localScopes_.empty()) slot = localScopes_.back().values.find(yaya_names::intern(name));
        } else {
            const auto found = variables_.find(name);
            if (found != variables_.end()) slot = &found->second;
        }
        if (slot == nullptr || slot->isVoid()) {
            lastError_ = 12;
            return Value();
        }
        auto encoded = yaya::encodeOfficialValue(*slot);
        if (!encoded) {
            lastError_ = 12;
            return Value();
        }
        return Value(std::move(*encoded));
    };

    // DESERIALIZEVAR(name, text) - SERIALIZEVAR の文字列を値へ戻して変数に入れる。
    // 成功 1。書式として読めなければ変数に触れずに 0。
    builtins_["DESERIALIZEVAR"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) {
            lastError_ = 8;
            return Value(0);
        }
        if (!args[0].isString() || !args[1].isString()) {
            lastError_ = 9;
            return Value(0);
        }
        const std::string& name = args[0].rawString();
        if (name.empty()) {
            lastError_ = 10;
            return Value(0);
        }
        auto decoded = yaya::decodeOfficialValue(args[1].rawString());
        if (!decoded) {
            lastError_ = 26;
            return Value(0);
        }
        if (name[0] == '_') {
            if (localScopes_.empty()) {
                lastError_ = 12;
                return Value(0);
            }
            localScopes_.back().values.slot(yaya_names::intern(name)) = std::move(*decoded);
        } else {
            const bool created = variables_.find(name) == variables_.end();
            variables_[name] = std::move(*decoded);
            if (created) ++globalsGen_;
        }
        return Value(1);
    };

    // ===== スレッド（Ourin 独自の拡張。固定した本家 Tc608-8 のソースには無い。1 スレッドずつ実行する GIL 方式）=====
    // 辞書の関数を同時に実行できるのは 1 スレッドだけで、ワーカーは文の切れ目で
    // ホスト（request の処理）へ実行権を譲る。

    // THREADSTART(関数名[, 引数...]) - スレッドの ID（1 以上）。
    // -1 関数がない / -2 同時に動かせる数（32）を超えた / -3 終了処理中 / -4 作れない
    builtins_["THREADSTART"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !args[0].isString()) {
            lastError_ = args.empty() ? 8 : 9;
            return Value(-1);
        }
        std::vector<Value> workerArgs(args.begin() + 1, args.end());
        const int id = startWorker(args[0].rawString(), std::move(workerArgs));
        if (id < 0) lastError_ = 13;
        return Value(id);
    };

    // THREADSTATE(ID) - -1 ID がない / 0 実行中 / 1 正常終了 / 2 中断された / 3 エラー終了
    builtins_["THREADSTATE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !(args[0].isInt() || args[0].isReal())) {
            lastError_ = args.empty() ? 8 : 9;
            return Value(-1);
        }
        const auto found = workers_.find(args[0].asInt());
        if (found == workers_.end()) return Value(-1);
        return Value(found->second->finished ? found->second->status : 0);
    };

    // THREADSTOP(ID) - 中断を求める（終わるのは待たない）。1 求めた / 0 すでに終わっている / -1 ID がない
    builtins_["THREADSTOP"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !(args[0].isInt() || args[0].isReal())) {
            lastError_ = args.empty() ? 8 : 9;
            return Value(-1);
        }
        const auto found = workers_.find(args[0].asInt());
        if (found == workers_.end()) return Value(-1);
        if (found->second->finished) return Value(0);
        {
            std::lock_guard<std::mutex> lock(gilMutex_);
            found->second->stopRequested.store(true, std::memory_order_relaxed);
        }
        gilCv_.notify_all();
        return Value(1);
    };

    // THREADJOIN(ID[, ミリ秒]) - 終わるのを待つ。1 終わった / 0 時間切れ / -1 ID がない / -2 自分自身
    // 待っている間は実行権を手放すので、ほかのスレッドが動ける。
    builtins_["THREADJOIN"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !(args[0].isInt() || args[0].isReal())) {
            lastError_ = args.empty() ? 8 : 9;
            return Value(-1);
        }
        std::int64_t timeout = -1;
        if (args.size() >= 2) {
            if (!(args[1].isInt() || args[1].isReal())) {
                lastError_ = 9;
                return Value(-1);
            }
            timeout = std::max<std::int64_t>(0, args[1].asInt64());
        }
        const auto found = workers_.find(args[0].asInt());
        if (found == workers_.end()) return Value(-1);
        const std::shared_ptr<Worker> target = found->second;
        if (target.get() == activeWorker_) return Value(-2);
        if (target->finished) return Value(1);
        waitReleased(timeout, [target] { return target->finished.load(); });
        if (activeWorker_ != nullptr &&
            activeWorker_->stopRequested.load(std::memory_order_relaxed)) {
            ctl_ = CtlStop;
        }
        return Value(target->finished ? 1 : 0);
    };

    // THREADRESULT(ID) - 正常に終わったスレッドの関数の返り値。それ以外は VOID。
    builtins_["THREADRESULT"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !(args[0].isInt() || args[0].isReal())) {
            lastError_ = args.empty() ? 8 : 9;
            return Value();
        }
        const auto found = workers_.find(args[0].asInt());
        if (found == workers_.end() || !found->second->finished || found->second->status != 1) {
            return Value();
        }
        return found->second->result;
    };

    // THREADCLOSE(ID) - 記録を捨てる。0 捨てた / 1 中断を求めた（終わったら捨てる） / -1 ID がない
    builtins_["THREADCLOSE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty() || !(args[0].isInt() || args[0].isReal())) {
            lastError_ = args.empty() ? 8 : 9;
            return Value(-1);
        }
        const auto found = workers_.find(args[0].asInt());
        if (found == workers_.end()) return Value(-1);
        const std::shared_ptr<Worker> target = found->second;
        target->closeWhenFinished = true;
        if (!target->finished) {
            {
                std::lock_guard<std::mutex> lock(gilMutex_);
                target->stopRequested.store(true, std::memory_order_relaxed);
            }
            gilCv_.notify_all();
            return Value(1);
        }
        pruneFinishedWorkers();
        return Value(0);
    };

    // DIRECTSSTP(hwnd, request[, charset]) - Windows のウィンドウメッセージで本体へ SSTP を
    // 直接送る関数。Ourin にはウィンドウハンドルが無いので、本家が送信できないときと同じ -1 を返す。
    builtins_["DIRECTSSTP"] = [this](const std::vector<Value>& args) -> Value {
        lastError_ = args.size() < 2 ? 8 : 13;
        return Value(-1);
    };

    // ===== Advanced/Undocumented Functions =====
    
    // ISGLOBALDEFINE(name) - Check if a runtime global define exists (Phase 10).
    builtins_["ISGLOBALDEFINE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        return Value(globalDefines_.find(args[0].asString()) != globalDefines_.end() ? 1 : 0);
    };

    // SETGLOBALDEFINE(name, value) - Register a runtime global define (Phase 10).
    builtins_["SETGLOBALDEFINE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        globalDefines_[args[0].asString()] = args[1].asString();
        return Value(1);
    };

    // UNDEFGLOBALDEFINE(name) - Remove a runtime global define (Phase 10).
    builtins_["UNDEFGLOBALDEFINE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        return Value(globalDefines_.erase(args[0].asString()) > 0 ? 1 : 0);
    };

    // PROCESSGLOBALDEFINE(str) - Apply runtime global defines to a string (Phase 10).
    builtins_["PROCESSGLOBALDEFINE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string s = args[0].asString();
        if (globalDefines_.empty()) return Value(s);
        // Replace whole-word occurrences of each define name.
        for (const auto& kv : globalDefines_) {
            std::string out;
            size_t pos = 0;
            while (pos < s.size()) {
                size_t found = s.find(kv.first, pos);
                if (found == std::string::npos) { out += s.substr(pos); break; }
                out += s.substr(pos, found - pos);
                out += kv.second;
                pos = found + kv.first.size();
            }
            s = out;
        }
        return Value(s);
    };
    
    // APPEND_RUNTIME_DIC(code) - Append runtime dictionary (Phase 6).
    // Parse code as a synthetic dictionary and register its functions.
    builtins_["APPEND_RUNTIME_DIC"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) { lastError_ = 1; return Value(0); }
        try {
            Lexer lexer(args[0].asString());
            Parser parser(lexer.tokenize());
            auto functions = parser.parse();
            beginSource("__runtime__");
            for (const auto& func : functions) {
                registerFunction(func->name, func);
            }
            return Value(1);
        } catch (const std::exception& e) {
            lastError_ = 1;
            lastErrorDesc_ = e.what();
            errorLog_.push_back("APPEND_RUNTIME_DIC: " + std::string(e.what()));
            return Value(0);
        }
    };

    // FUNCDECL_READ(funcname) - Read function declaration metadata (Phase 5).
    builtins_["FUNCDECL_READ"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        std::string decl;
        return Value(funcDeclRead(args[0].asString(), decl) ? decl : "");
    };

    // FUNCDECL_WRITE(funcname, decl) - Write function declaration metadata (Phase 5).
    builtins_["FUNCDECL_WRITE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.size() < 2) return Value(0);
        return Value(funcDeclWrite(args[0].asString(), args[1].asString()) ? 1 : 0);
    };

    // FUNCDECL_ERASE(funcname) - Erase function declaration (Phase 5).
    builtins_["FUNCDECL_ERASE"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(0);
        return Value(funcDeclErase(args[0].asString()) ? 1 : 0);
    };
    
    // OUTPUTNUM(funcname) - 本家 YAYA 仕様: 指定した関数名を実行し、
    // その関数が array/sequential 型として収集した候補要素数を返す。
    // （数値のフォーマット関数ではない。関数が見つからない/引数不正時は -1）
    builtins_["OUTPUTNUM"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value(-1);
        std::string funcName = args[0].asString();
        if (funcName.empty() || !hasFunction(funcName)) return Value(-1);
        execute(funcName, {});
        return Value(lastOutputNum_);
    };
    
    // ホスト専用（辞書からは書けない名前）: yaya.txt などの保存設定が見つからなかったロードでも、
    // 既定の変数ファイルを読み込み、unload で自動保存する（従来の Ourin の動き）。
    // 保存設定があるときは configureDefaultPersistence が本家 Tc608-8 の規則で扱うので何もしない。
    builtins_[kUnconfiguredPersistenceRestore] = [this](const std::vector<Value>&) -> Value {
        if (hasSaveConfiguration_) return Value(0);
        unconfiguredPersistence_ = true;
        return Value(restoreVariableFile("") ? 1 : 0);
    };

    // EmBeD_HiStOrY - `%[n]` の実行時参照。n=0 は直前の埋め込み値。
    builtins_["EmBeD_HiStOrY"] = [this](const std::vector<Value>& args) -> Value {
        if (args.empty()) return Value("");
        const auto offset = args[0].asInt64();
        if (offset < 0 || static_cast<std::uint64_t>(offset) >= embeddedHistory_.size()) {
            return Value("");
        }
        const auto index = embeddedHistory_.size() - 1 - static_cast<size_t>(offset);
        return Value(embeddedHistory_[index]);
    };
}

namespace {

// map のキーのうち s の接頭辞になっている最も長い名前の長さ（無ければ 0）。
// 接頭辞は s 以下で先頭の文字が同じなので、その範囲のキーだけを調べる。
template <typename Map, typename Usable>
size_t longestNamePrefix(const Map& names, const std::string& s, Usable usable) {
    if (s.empty()) return 0;
    size_t longest = 0;
    const auto last = names.upper_bound(s);
    for (auto it = names.lower_bound(s.substr(0, 1)); it != last; ++it) {
        const std::string& name = it->first;
        if (name.size() > longest && s.compare(0, name.size(), name) == 0 && usable(it->second)) {
            longest = name.size();
        }
    }
    return longest;
}

// ローカル変数表（名前 ID の線形表）で、値のある変数の名前のうち s の最長の接頭辞の長さ。
size_t longestLocalNamePrefix(const LocalMap& locals, const std::string& s) {
    size_t longest = 0;
    for (const auto& item : locals.items()) {
        if (item.value.isVoid()) continue;
        const std::string& name = yaya_names::lookup(item.id);
        if (name.size() > longest && s.compare(0, name.size(), name) == 0) longest = name.size();
    }
    return longest;
}

} // namespace

// 文字列中の埋め込み要素を YAYA 本家と同じ規則で展開する（既定の embed.lazy on の動き）。
// - %(式): 名前に関係なく式として評価する（CParser0::ConvertEmbedStringToFormula で TOSTR(式)）。
// - %名前: 次の % までを対象に、実行時にある変数・関数・システム関数の名前の最長一致で展開する
//   （CFunction::SolveEmbedCell）。一致しなければ % を含めて残すので、SSP の %username などは
//   YAYA に同じ名前が無ければベースウェアへそのまま渡る。
// - %[n]: この文字列の括弧なしの埋め込みのうち、先頭から 0 始まりで n 番目の展開結果。
//   %(式) の結果は数えない（本家の nindex と CFunction::ExecHistoryP2）。
// シングルクォートの文字列はここへ来ない（prepareLiteral で定数になる）。
std::string VM::interpolateString(const std::string& str) {
    std::string result;
    size_t pos = 0;

    // Nested interpolation can occur while evaluating an embedded expression.
    // Preserve the caller's history while the nested expression is evaluated.
    std::vector<std::string> previousHistory;
    previousHistory.swap(embeddedHistory_);

    auto trim = [](std::string value) {
        const auto first = value.find_first_not_of(" \t\r\n");
        if (first == std::string::npos) return std::string();
        const auto last = value.find_last_not_of(" \t\r\n");
        return value.substr(first, last - first + 1);
    };

    auto evaluateEmbeddedExpression = [this](const std::string& expression) -> std::optional<Value> {
        try {
            // public な parse() は関数定義を要求するため、合成関数で包んで本体を実行する。
            // 同じ式を評価のたびに字句解析・構文解析し直さないよう、結果を覚えておく。
            const auto fn = parseSnippet(expression);
            if (!fn) return std::nullopt;

            Value value;
            for (const auto& stmt : fn->body) {
                value = executeNode(stmt);
            }
            return value;
        } catch (...) {
            return std::nullopt;
        }
    };

    // 括弧なしの埋め込み。segment は % の次から次の % の手前まで。
    // 戻り値は {文字列に入るもの, %[n] で参照されるもの}。
    auto expandNamedEmbed = [&](const std::string& segment) -> std::pair<std::string, std::string> {
        const std::string unmatched = "%" + segment;
        const auto hasValue = [](const Value& value) { return !value.isVoid(); };

        size_t nameLength = 0;
        bool isFunction = false;
        if (segment[0] == '_') {
            // ローカル変数だけを探す。
            if (!localScopes_.empty()) nameLength = longestLocalNamePrefix(localScopes_.back().values, segment);
        } else {
            // 変数、それより長ければユーザー関数、さらに長ければシステム関数。
            nameLength = longestNamePrefix(variables_, segment, hasValue);
            // reference は変数表とは別に持っている。
            static const std::string referenceName = "reference";
            if (!references_.empty() && segment.compare(0, referenceName.size(), referenceName) == 0) {
                nameLength = std::max(nameLength, referenceName.size());
            }
            const size_t functionLength = longestNamePrefix(functions_, segment,
                [](const std::vector<FunctionDecl>& decls) {
                    return std::any_of(decls.begin(), decls.end(), [](const FunctionDecl& d) { return d.enabled; });
                });
            if (functionLength > nameLength) {
                nameLength = functionLength;
                isFunction = true;
            }
            const size_t builtinLength = longestNamePrefix(builtins_, segment, [](const auto&) { return true; });
            if (builtinLength > nameLength) {
                nameLength = builtinLength;
                isFunction = true;
            }
        }
        if (nameLength == 0) return {unmatched, unmatched};

        // 関数なら続く (…) を引数に、さらに続く […] を添字に含める。本家は名前の直後の文字を
        // 確かめずに数えるため、直後が開き括弧でないのに閉じ括弧で深さが 0 になった範囲は
        // 括弧の釣り合わない式になり、式として読めず全体が文字列のまま残る。
        bool unbalanced = false;
        int depth = 1;
        size_t i = 0;
        if (isFunction) {
            for (i = nameLength + 1; i < segment.size(); ++i) {
                depth += (segment[i] == '(') - (segment[i] == ')');
                if (depth == 0) break;
            }
            if (depth == 0) {
                unbalanced = segment[nameLength] != '(';
                nameLength = i + 1;
            }
        }
        depth = 1;
        for (i = nameLength + 1; i < segment.size(); ++i) {
            if (depth == 0 && segment[i] != '[') break;
            depth += (segment[i] == '[') - (segment[i] == ']');
        }
        if (depth == 0) {
            unbalanced = unbalanced || segment[nameLength] != '[';
            nameLength = i;
        }
        if (unbalanced) return {unmatched, unmatched};

        const auto value = evaluateEmbeddedExpression(segment.substr(0, nameLength));
        if (!value) return {unmatched, unmatched};
        const std::string text = value->asString();
        return {text + segment.substr(nameLength), text};
    };

    while (pos < str.length()) {
        const size_t start = str.find('%', pos);
        if (start == std::string::npos) {
            result += str.substr(pos);
            break;
        }

        result += str.substr(pos, start - pos);

        const char next = start + 1 < str.length() ? str[start + 1] : '\0';
        if (next != '(' && next != '[') {
            const size_t segmentEnd = std::min(str.find('%', start + 1), str.length());
            const std::string segment = str.substr(start + 1, segmentEnd - start - 1);
            if (segment.empty()) {
                // 末尾や %% の % は文字のまま。
                result += '%';
            } else {
                auto [expansion, embedded] = expandNamedEmbed(segment);
                result += expansion;
                embeddedHistory_.push_back(std::move(embedded));
            }
            pos = segmentEnd;
            continue;
        }

        if (next == '[') {
            // Find matching ] while allowing nested brackets and quoted strings.
            int depth = 1;
            char quote = '\0';
            size_t end = start + 2;
            for (; end < str.length(); ++end) {
                const char c = str[end];
                if (quote != '\0') {
                    if (c == quote) quote = '\0';
                    continue;
                }
                if (c == '\'' || c == '"') {
                    quote = c;
                } else if (c == '[') {
                    depth++;
                } else if (c == ']') {
                    depth--;
                    if (depth == 0) break;
                }
            }
            if (depth != 0) {
                result += str.substr(start);
                break;
            }

            const std::string expression = trim(str.substr(start + 2, end - start - 2));
            const std::string original = str.substr(start, end - start + 1);
            bool substituted = false;
            if (!expression.empty()) {
                if (const auto offsetValue = evaluateEmbeddedExpression(expression)) {
                    const auto index = offsetValue->asInt64();
                    if (index >= 0 &&
                        static_cast<std::uint64_t>(index) < embeddedHistory_.size()) {
                        result += embeddedHistory_[static_cast<size_t>(index)];
                        substituted = true;
                    }
                }
            }
            if (!substituted) result += original;
            pos = end + 1;
            continue;
        }

        // Find matching ) - need to handle nested parentheses for function calls.
        int depth = 1;
        size_t end = start + 2;
        while (end < str.length() && depth > 0) {
            if (str[end] == '(') depth++;
            else if (str[end] == ')') depth--;
            if (depth > 0) end++;
        }

        if (depth != 0) {
            result += str.substr(start);
            break;
        }

        const std::string expr = str.substr(start + 2, end - start - 2);

        std::string expansion;
        if (const auto value = evaluateEmbeddedExpression(expr)) {
            expansion = value->asString();
        } else {
            const Value variableValue = getVariable(expr);
            if (!variableValue.isVoid()) expansion = variableValue.asString();
        }

        result += expansion;
        pos = end + 1;
    }

    embeddedHistory_ = std::move(previousHistory);
    return result;
}

// 文字列埋め込み %(...) と EVAL に渡された断片を、合成関数として構文解析する。
// 同じ断片は何度も評価されるので結果を覚えておく（長い断片と件数には上限を設ける）。
std::shared_ptr<AST::FunctionNode> VM::parseSnippet(const std::string& source) {
    const bool cacheable = source.size() <= 512;
    if (cacheable) {
        const auto cached = snippetCache_.find(source);
        if (cached != snippetCache_.end()) return cached->second;
    }
    Lexer lexer("__snippet__{\n" + source + "\n}");
    Parser parser(lexer.tokenize());
    auto functions = parser.parse();
    std::shared_ptr<AST::FunctionNode> found;
    for (const auto& fn : functions) {
        if (fn && fn->name == "__snippet__") {
            found = fn;
            break;
        }
    }
    if (cacheable && found) {
        if (snippetCache_.size() >= 8192) snippetCache_.clear();
        snippetCache_.emplace(source, found);
    }
    return found;
}
