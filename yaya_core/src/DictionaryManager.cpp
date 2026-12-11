#include "DictionaryManager.hpp"
#include "Lexer.hpp"
#include "Parser.hpp"
#include "Value.hpp"
#include <fstream>
#include <sstream>
#include <iostream>
#include <chrono>
#include <algorithm>
#include <cctype>
#include <cerrno>
#include <filesystem>
#include <initializer_list>
#include <set>
#include <string_view>
#include <vector>
#include <iconv.h>

namespace {

std::string trimConfigOption(std::string option) {
    const auto first = option.find_first_not_of(" \t\r");
    if (first == std::string::npos) return {};
    return option.substr(first, option.find_last_not_of(" \t\r") - first + 1);
}

// UTF-8 として妥当なバイト列かを検査する（構造チェックのみ）
bool isValidUTF8(const std::string& s) {
    const unsigned char* b = reinterpret_cast<const unsigned char*>(s.data());
    size_t n = s.size();
    size_t i = 0;
    while (i < n) {
        unsigned char c = b[i];
        size_t len;
        if (c < 0x80) { i++; continue; }
        else if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        else return false;
        if (i + len > n) return false;
        for (size_t j = 1; j < len; ++j) {
            if ((b[i + j] & 0xC0) != 0x80) return false;
        }
        i += len;
    }
    return true;
}

bool hasNonAscii(const std::string& s) {
    for (unsigned char c : s) {
        if (c >= 0x80) return true;
    }
    return false;
}

// yaya.txt の charset 表記ゆれを吸収する。戻り値: "UTF-8" / "CP932" / "AUTO"、
// または中国語・韓国語の iconv 名 "CP950"（Big5）/ "CP936"（GB2312・GBK）/ "GB18030" / "CP949"（EUC-KR・UHC）。
// Windows で書かれた辞書は Windows のコードページ（拡張文字を含む）で読む。
std::string normalizeEncodingName(std::string enc) {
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
    std::cerr << "[DictionaryManager] Unknown encoding name '" << enc
              << "', falling back to auto-detection" << std::endl;
    return "AUTO";
}

bool convertWithIconv(const std::string& input, const char* fromCode, std::string& output) {
    iconv_t cd = iconv_open("UTF-8", fromCode);
    if (cd == (iconv_t)-1) {
        std::cerr << "[DictionaryManager] iconv_open(UTF-8, " << fromCode
                  << ") failed: " << strerror(errno) << std::endl;
        return false;
    }
    std::string result;
    result.reserve(input.size() * 2);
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

// An empty result is YAYA's OS-default charset. On POSIX it is UTF-8,
// except in include arguments, where it inherits charset.setting.
std::string persistenceCharset(std::string name) {
    std::transform(name.begin(), name.end(), name.begin(),
                   [](unsigned char c) { return std::tolower(c); });
    name.erase(std::remove_if(name.begin(), name.end(),
                              [](char c) { return c == '-' || c == '_' || c == '.' || c == ' ' || c == '\t'; }),
               name.end());
    const auto is = [&name](std::initializer_list<std::string_view> aliases) {
        return std::find(aliases.begin(), aliases.end(), name) != aliases.end();
    };
    if (is({"utf8", "utf8n", "cp65001", "csutf8"})) return "UTF-8";
    if (is({"shiftjis", "sjis", "xsjis", "mskanji", "csshiftjis", "cp932", "ms932",
            "windows932", "windows31j", "cswindows31j", "xmscp932"})) return "CP932";
    if (is({"eucjp", "xeucjp", "ujis", "cseucpkdfmtjapanese", "cp20932", "cp51932",
            "eucjpms"})) return "EUC-JP";
    if (is({"iso2022jp", "jis", "csiso2022jp", "cp50220", "cp50221", "cp50222"}))
        return "ISO-2022-JP";
    if (is({"big5", "csbig5", "cp950", "ms950", "windows950"})) return "BIG5";
    if (is({"gb2312", "csgb2312", "euccn", "xeuccn", "gbk", "cp936", "ms936", "windows936"}))
        return "GB2312";
    if (is({"euckr", "cseuckr", "ksc5601", "ksc56011987", "uhc", "cp949", "ms949", "windows949"}))
        return "EUC-KR";
    if (name == "binary") return "binary";
    return {};
}

std::string stripConfigComments(std::string_view line, bool& inBlockComment) {
    std::string result;
    char quote = '\0';
    for (size_t i = 0; i < line.size(); ++i) {
        if (inBlockComment) {
            i = line.find("*/", i);
            if (i == std::string_view::npos) break;
            ++i;
            inBlockComment = false;
            continue;
        }
        if (quote == '\0') {
            if (line.compare(i, 2, "//") == 0) break;
            if (line.compare(i, 2, "/*") == 0) {
                inBlockComment = true;
                ++i;
                continue;
            }
            if (line[i] == '"' || line[i] == '\'') quote = line[i];
        } else if (line[i] == quote) {
            quote = '\0';
        }
        result.push_back(line[i]);
    }
    return result;
}

bool configPathWithin(const std::filesystem::path& root, const std::filesystem::path& path) {
    const auto relative = path.lexically_relative(root);
    return !relative.empty() && *relative.begin() != "..";
}

class VariablePersistenceConfig {
public:
    explicit VariablePersistenceConfig(std::filesystem::path root) : root_(std::move(root)) {}

    bool read(const std::filesystem::path& path, const std::filesystem::path& base,
              std::string fileCharset = {}) {
        const auto canonical = containedPath(path);
        std::error_code error;
        if (canonical.empty() || !std::filesystem::is_regular_file(canonical, error)) return false;
        if (activeFiles_.count(canonical)) return true;
        std::ifstream config(canonical, std::ios::binary);
        if (!config) return false;

        activeFiles_.insert(canonical);
        bool inBlockComment = false;
        bool utf8BOM = false;
        std::string line;
        for (bool first = true; std::getline(config, line); first = false) {
            if (first && line.compare(0, 3, "\xef\xbb\xbf") == 0) {
                utf8BOM = true;
                line.erase(0, 3);
            }
            const auto& charset = fileCharset.empty() ? settingCharset_ : fileCharset;
            if (charset != "UTF-8" && (hasNonAscii(line) || charset == "ISO-2022-JP") &&
                !(utf8BOM && isValidUTF8(line))) {
                std::string decoded;
                if (convertWithIconv(line, charset.c_str(), decoded)) line = std::move(decoded);
                else if (!isValidUTF8(line)) continue;
            }
            const auto option = stripConfigComments(line, inBlockComment);
            const auto comma = option.find(',');
            if (comma == std::string::npos) continue;
            apply(trimConfigOption(option.substr(0, comma)), trimConfigOption(option.substr(comma + 1)), base);
        }
        activeFiles_.erase(canonical);
        return !config.bad();
    }

    bool autoSave = true;
    bool encodedSave = false;
    std::string saveCharset = "UTF-8";
    std::string oldSaveCharset = "CP932";

private:
    std::filesystem::path containedPath(const std::filesystem::path& candidate) const {
        if (!configPathWithin(root_, candidate.lexically_normal())) return {};
        std::error_code error;
        const auto canonical = std::filesystem::canonical(candidate, error);
        if (error || !configPathWithin(root_, canonical)) return {};
        return canonical;
    }

    void apply(const std::string& key, const std::string& value, const std::filesystem::path& base) {
        if (key == "save.auto") autoSave = value != "off";
        else if (key == "save.encode") encodedSave = value == "on";
        else if (key == "charset" || key == "charset.setting" ||
                 key == "charset.save" || key == "charset.save.old") {
            const auto named = persistenceCharset(value);
            const std::string charset = named.empty() ? "UTF-8" : named;
            if (key == "charset" || key == "charset.setting") settingCharset_ = charset;
            if (key == "charset" || key == "charset.save") saveCharset = charset;
            if (key == "charset" || key == "charset.save.old") oldSaveCharset = charset;
        } else if (key == "include" || key == "includeEX" || key == "dicdir") {
            const auto comma = value.find(',');
            auto filename = trimConfigOption(value.substr(0, comma));
            std::replace(filename.begin(), filename.end(), '\\', '/');
            const std::filesystem::path relative(filename);
            if (relative.empty() || relative.is_absolute() || filename.find('\0') != std::string::npos) return;
            const auto path = base / relative;
            const auto encoding = comma == std::string::npos ? std::string() : trimConfigOption(value.substr(comma + 1));
            if (key == "dicdir") {
                if (encoding.empty()) readDirectory(path);
            } else {
                auto named = persistenceCharset(encoding);
                read(path, key == "includeEX" ? path.parent_path() : base,
                     named.empty() ? settingCharset_ : std::move(named));
            }
        }
    }

    void readDirectory(const std::filesystem::path& directory) {
        const auto canonical = containedPath(directory);
        std::error_code error;
        if (canonical.empty() || !std::filesystem::is_directory(canonical, error) ||
            !activeDirectories_.insert(canonical).second) return;
        // dicdir reads an order file as includeEX. Without one, it recurses
        // into subdirectories in the same lexical order as dictionary discovery.
        if (!read(directory / "_loading_order_override.txt", directory, settingCharset_) &&
            !read(directory / "_loading_order.txt", directory, settingCharset_)) {
            std::vector<std::filesystem::path> children;
            for (std::filesystem::directory_iterator it(canonical, error), end; !error && it != end;
                 it.increment(error)) {
                const auto name = it->path().filename();
                const auto extension = name.extension();
                std::error_code typeError;
                if (name.native().front() != '.' && extension != ".bak" && extension != ".tmp" &&
                    it->is_directory(typeError)) {
                    children.push_back(directory / name);
                }
            }
            std::sort(children.begin(), children.end());
            for (const auto& child : children) readDirectory(child);
        }
        activeDirectories_.erase(canonical);
    }

    const std::filesystem::path root_;
    std::string settingCharset_ = "CP932";
    std::set<std::filesystem::path> activeFiles_;
    std::set<std::filesystem::path> activeDirectories_;
};

bool applyPersistenceConfig(VM& vm, const std::filesystem::path& root, const std::filesystem::path& file,
                            std::string preferredSavePath = {}) {
    VariablePersistenceConfig options(root);
    if (!options.read(file, file.parent_path())) return false;
    vm.configureDefaultPersistence(options.autoSave, options.encodedSave,
                                   std::move(options.saveCharset), std::move(options.oldSaveCharset),
                                   std::move(preferredSavePath));
    return true;
}

void configureVariablePersistence(VM& vm, const std::string& ghostRoot,
                                  const std::optional<DictionaryManager::PersistenceConfiguration>& source) {
    std::error_code error;
    const auto runtimeRoot = std::filesystem::canonical(ghostRoot, error);
    if (error) return;
    if (source) {
        const std::filesystem::path candidate(source->path);
        const std::filesystem::path boundary(source->root);
        if (!candidate.is_absolute() || !candidate.has_filename() || !boundary.is_absolute() ||
            source->path.find('\0') != std::string::npos || source->root.find('\0') != std::string::npos) return;
        const auto root = std::filesystem::canonical(boundary, error);
        if (error || !configPathWithin(root, runtimeRoot)) return;
        const auto directory = std::filesystem::canonical(candidate.parent_path(), error);
        if (error || !configPathWithin(root, directory)) return;
        const auto module = source->moduleBasename.empty() ? candidate.stem().string() : source->moduleBasename;
        if (module.empty() || module == "." || module == ".." || module.find_first_of("/\\:") != std::string::npos ||
            module.find('\0') != std::string::npos) return;
        const auto save = directory / (module + "_variable.cfg");
        applyPersistenceConfig(vm, root, directory / candidate.filename(), save.string());
        return;
    }
    for (const char* filename : {"yaya.txt", "aya5.txt", "aya.txt"}) {
        const auto path = runtimeRoot / filename;
        if (!std::filesystem::is_regular_file(std::filesystem::symlink_status(path, error))) continue;
        if (applyPersistenceConfig(vm, runtimeRoot, path)) return;
    }
}

} // namespace

DictionaryManager::DictionaryManager() {
    vm_ = std::make_unique<VM>();
}

void DictionaryManager::setCallback(VMCallback* callback) {
    storedCallback_ = callback;
    if (vm_) {
        vm_->setCallback(callback);
    }
}

std::string DictionaryManager::loadFile(const std::string& path) {
    std::ifstream file(path, std::ios::binary);
    if (!file.is_open()) {
        std::cerr << "[DictionaryManager] Failed to open file: " << path << std::endl;
        return "";
    }

    std::stringstream buffer;
    buffer << file.rdbuf();
    return buffer.str();
}

// 辞書バイト列を UTF-8 テキストに正規化する。
// 優先順位: UTF-8 BOM → 指定エンコーディング → 自動判定（UTF-8妥当性 → CP932変換）。
// 既存の UTF-8 辞書を壊さないため、宣言が CP932 でも内容が妥当な非ASCII UTF-8 なら UTF-8 として扱う。
std::string DictionaryManager::decodeContent(const std::string& raw,
                                             const std::string& encoding,
                                             const std::string& filename) {
    // UTF-8 BOM があれば除去して UTF-8 として確定
    if (raw.size() >= 3 &&
        (unsigned char)raw[0] == 0xEF &&
        (unsigned char)raw[1] == 0xBB &&
        (unsigned char)raw[2] == 0xBF) {
        return raw.substr(3);
    }

    const std::string norm = normalizeEncodingName(encoding);

    if (norm == "UTF-8") {
        if (isValidUTF8(raw)) return raw;
        std::string converted;
        if (convertWithIconv(raw, "CP932", converted)) {
            std::cerr << "[DictionaryManager] WARNING: " << filename
                      << " declared UTF-8 but contains invalid UTF-8; converted from CP932" << std::endl;
            return converted;
        }
        std::cerr << "[DictionaryManager] ERROR: " << filename
                  << " is not valid UTF-8 and CP932 conversion failed; loading raw bytes (may mis-parse)" << std::endl;
        return raw;
    }

    if (norm != "AUTO") {
        // CP932・Big5・GBK・EUC-KR など。宣言と異なり実体が UTF-8 のケース
        // （作者が charset 更新を忘れた等）を保護する
        if (hasNonAscii(raw) && isValidUTF8(raw)) {
            std::cerr << "[DictionaryManager] WARNING: " << filename
                      << " declared " << norm << " but content is valid UTF-8; using as UTF-8" << std::endl;
            return raw;
        }
        std::string converted;
        if (convertWithIconv(raw, norm.c_str(), converted)) {
            return converted;
        }
        std::cerr << "[DictionaryManager] ERROR: " << filename
                  << ": " << norm << " -> UTF-8 conversion failed; loading raw bytes (may mis-parse)" << std::endl;
        return raw;
    }

    // AUTO: UTF-8 として妥当ならそのまま、そうでなければ CP932 とみなして変換
    if (isValidUTF8(raw)) return raw;
    std::string converted;
    if (convertWithIconv(raw, "CP932", converted)) {
        std::cerr << "[DictionaryManager] " << filename
                  << ": detected CP932/Shift_JIS, converted to UTF-8" << std::endl;
        return converted;
    }
    std::cerr << "[DictionaryManager] ERROR: " << filename
              << ": encoding detection failed (not UTF-8, CP932 conversion failed); loading raw bytes" << std::endl;
    return raw;
}

// 行頭 #define / #globaldefine ディレクティブを解釈し、宣言行より後ろの行へ
// 登録順の単純テキスト置換を適用する（本家 YAYA プリプロセッサ互換の生置換）。
// - #define は当該ファイル内のみ有効
// - #globaldefine は以降にロードされる全ファイルにも有効（メンバに蓄積）
// - 適用順は「global（登録順）→ ファイル内 define（登録順）」
// - ディレクティブ行自体は残置する（Lexer の '#' 行コメント読み飛ばしが安全網）
std::string DictionaryManager::preprocessDirectives(const std::string& content) {
    std::vector<std::pair<std::string, std::string>> fileDefines;

    // "#keyword NAME value..." を分解。NAME は最初の空白まで、value は行末まで（前方空白除去）。
    auto parseDirective = [](const std::string& line, const char* keyword,
                             std::string& name, std::string& value) -> bool {
        size_t klen = std::char_traits<char>::length(keyword);
        if (line.compare(0, klen, keyword) != 0) return false;
        size_t p = klen;
        if (p >= line.size() || (line[p] != ' ' && line[p] != '\t')) return false;
        while (p < line.size() && (line[p] == ' ' || line[p] == '\t')) p++;
        size_t nameEnd = p;
        while (nameEnd < line.size() && line[nameEnd] != ' ' && line[nameEnd] != '\t') nameEnd++;
        if (nameEnd == p) return false;
        name = line.substr(p, nameEnd - p);
        size_t valStart = nameEnd;
        while (valStart < line.size() && (line[valStart] == ' ' || line[valStart] == '\t')) valStart++;
        value = line.substr(valStart);
        while (!value.empty() && value.back() == '\r') value.pop_back();
        while (!name.empty() && name.back() == '\r') name.pop_back();
        return true;
    };

    auto replaceAll = [](std::string& s, const std::string& from, const std::string& to) {
        if (from.empty()) return;
        size_t pos = 0;
        while ((pos = s.find(from, pos)) != std::string::npos) {
            s.replace(pos, from.size(), to);
            pos += to.size();
        }
    };

    // ---- #ifdef / #ifndef / #elifdef / #elifndef / #else / #endif（YAYA Tc600 系）----
    // 無効な区間の行は読み捨てる（行番号がずれないよう、空行として残す）。
    enum class CondState { Active, Waiting, Done };
    struct Cond {
        CondState state;
        bool elseFound = false;
    };
    std::vector<Cond> conds;

    auto isDefined = [&](const std::string& symbol) -> bool {
        static const char* const systemDefines[] = {
            "__AYA_SYSTEM_YAYA6__", "__AYA_SYSTEM_FILE__", "__AYA_SYSTEM_LINE__", "__AYA_SYSTEM_FUNC__",
        };
        for (const char* systemDefine : systemDefines) {
            if (symbol == systemDefine) return true;
        }
        // __AYA_SYSTEM_SYSFUNC_関数名__ : そのシステム関数があるか
        static const std::string prefix = "__AYA_SYSTEM_SYSFUNC_";
        static const std::string suffix = "__";
        if (symbol.size() > prefix.size() + suffix.size() &&
            symbol.compare(0, prefix.size(), prefix) == 0 &&
            symbol.compare(symbol.size() - suffix.size(), suffix.size(), suffix) == 0) {
            const std::string function =
                symbol.substr(prefix.size(), symbol.size() - prefix.size() - suffix.size());
            return vm_ && vm_->hasBuiltinFunction(function);
        }
        for (const auto& def : fileDefines) {
            if (def.first == symbol) return true;
        }
        for (const auto& def : preprocessorGlobalDefines_) {
            if (def.first == symbol) return true;
        }
        return false;
    };

    // 条件付きの前処理行なら true（行は消費済み）。line は行頭の空白を除いたもの。
    auto handleConditional = [&](const std::string& trimmed) -> bool {
        const bool skipping = !conds.empty() && conds.back().state != CondState::Active;
        if (trimmed.empty() || trimmed[0] != '#') return skipping;

        std::string directive = trimmed;
        const size_t comment = directive.find("//");
        if (comment != std::string::npos) directive.erase(comment);
        while (!directive.empty() && (directive.back() == '\r' || directive.back() == ' ' ||
                                      directive.back() == '\t')) directive.pop_back();
        std::string pname = directive;
        std::string arg;
        const size_t separator = directive.find_first_of(" \t");
        if (separator != std::string::npos) {
            pname = directive.substr(0, separator);
            const size_t argStart = directive.find_first_not_of(" \t", separator);
            if (argStart != std::string::npos) arg = directive.substr(argStart);
        }

        const bool isIf = pname == "#ifdef" || pname == "#ifndef";
        const bool isElif = pname == "#elifdef" || pname == "#elifndef";
        const bool isElse = pname == "#else";
        const bool isEndif = pname == "#endif";
        if (!isIf && !isElif && !isElse && !isEndif) {
            if (skipping) return true;
            if (pname == "#error" || pname == "#warning") {
                std::cerr << "[DictionaryManager] " << pname << (arg.empty() ? "" : " : ") << arg << std::endl;
                return true;
            }
            return false;   // #define / #globaldefine など
        }

        bool cond = false;
        if (isIf || isElif) {
            if (arg.empty() || arg.find_first_of(" \t") != std::string::npos) {
                std::cerr << "[DictionaryManager] ERROR: malformed " << pname << std::endl;
            } else {
                cond = isDefined(arg);
                if (pname == "#ifndef" || pname == "#elifndef") cond = !cond;
            }
        }
        if (isIf) {
            if (skipping) conds.push_back({CondState::Done});
            else conds.push_back({cond ? CondState::Active : CondState::Waiting});
            return true;
        }
        if (conds.empty()) {
            std::cerr << "[DictionaryManager] ERROR: " << pname << " without #ifdef" << std::endl;
            return true;
        }
        if (isEndif) {
            conds.pop_back();
            return true;
        }
        Cond& top = conds.back();
        if (top.elseFound) {
            std::cerr << "[DictionaryManager] ERROR: " << pname << " after #else" << std::endl;
            return true;
        }
        if (isElse) {
            top.elseFound = true;
            cond = true;
        }
        if (top.state == CondState::Waiting) {
            if (cond) top.state = CondState::Active;
        } else {
            top.state = CondState::Done;
        }
        return true;
    };

    std::string out;
    out.reserve(content.size());
    size_t lineStart = 0;
    while (lineStart <= content.size()) {
        size_t lineEnd = content.find('\n', lineStart);
        std::string line = (lineEnd == std::string::npos)
            ? content.substr(lineStart)
            : content.substr(lineStart, lineEnd - lineStart);

        if (!conds.empty() || line.find('#') != std::string::npos) {
            const size_t first = line.find_first_not_of(" \t");
            if (handleConditional(first == std::string::npos ? std::string() : line.substr(first))) {
                if (lineEnd == std::string::npos) break;
                out += '\n';
                lineStart = lineEnd + 1;
                continue;
            }
        }

        std::string name, value;
        if (parseDirective(line, "#globaldefine", name, value)) {
            preprocessorGlobalDefines_.emplace_back(name, value);
            if (vm_) vm_->registerGlobalDefine(name, value);
        } else if (parseDirective(line, "#define", name, value)) {
            fileDefines.emplace_back(name, value);
        } else if (!preprocessorGlobalDefines_.empty() || !fileDefines.empty()) {
            for (const auto& def : preprocessorGlobalDefines_) {
                replaceAll(line, def.first, def.second);
            }
            for (const auto& def : fileDefines) {
                replaceAll(line, def.first, def.second);
            }
        }

        out += line;
        if (lineEnd == std::string::npos) break;
        out += '\n';
        lineStart = lineEnd + 1;
    }
    if (!conds.empty()) {
        std::cerr << "[DictionaryManager] ERROR: unterminated #ifdef/#ifndef" << std::endl;
    }
    return out;
}

bool DictionaryManager::parseDictionary(const std::string& content, const std::string& sourceName) {
    try {
        // std::cerr << "[DictionaryManager] Tokenizing..." << std::endl;
        auto start_time = std::chrono::steady_clock::now();

        // 行頭 #define / #globaldefine を解釈・置換してから字句解析へ
        std::string preprocessed = preprocessDirectives(content);

        // Tokenize
        Lexer lexer(preprocessed);
        auto tokens = lexer.tokenize();

        auto tokenize_time = std::chrono::steady_clock::now();
        auto tokenize_duration = std::chrono::duration_cast<std::chrono::milliseconds>(tokenize_time - start_time).count();
        // std::cerr << "[DictionaryManager] Got " << tokens.size() << " tokens in " << tokenize_duration << "ms, parsing AST..." << std::endl;

        // Parse with timeout check
        Parser parser(tokens);
        // std::cerr << "[DictionaryManager] Parser created, calling parse()..." << std::endl;
        auto functions = parser.parse();

        auto end_time = std::chrono::steady_clock::now();
        auto parse_duration = std::chrono::duration_cast<std::chrono::milliseconds>(end_time - tokenize_time).count();
        auto total_duration = std::chrono::duration_cast<std::chrono::milliseconds>(end_time - start_time).count();

        // std::cerr << "[DictionaryManager] Parsed " << functions.size() << " functions" << std::endl;
        // std::cerr << "[DictionaryManager] Timing: tokenize=" << tokenize_duration << "ms, parse=" << parse_duration << "ms, total=" << total_duration << "ms" << std::endl;

        // ★ パフォーマンス警告（デバッグ用） - 重要なので残す
        if (total_duration > 3000) { // 3秒以上
            std::cerr << "[DictionaryManager] WARNING: Parsing took " << total_duration << "ms (>3s)" << std::endl;
        }

        // Register functions in VM under a fresh source scope (for DICLOAD/DICUNLOAD ownership).
        // std::cerr << "[DictionaryManager] Registering " << functions.size() << " functions..." << std::endl;
        vm_->beginSource(sourceName);
        for (const auto& func : functions) {
            vm_->registerFunction(func->name, func);
        }

        // std::cerr << "[DictionaryManager] Registration complete" << std::endl;
        return true;
    } catch (const std::exception& e) {
        std::cerr << "[DictionaryManager] Parse error: " << e.what() << std::endl;
        return false;
    }
}

bool DictionaryManager::load(const std::vector<std::string>& dicPaths,
                             const std::string& encoding) {
    // Legacy entry point: convert flat paths to entries with inherited default encoding.
    std::vector<DicEntry> entries;
    entries.reserve(dicPaths.size());
    for (const auto& p : dicPaths) {
        entries.push_back({p, ""});
    }
    return load(entries, encoding);
}

bool DictionaryManager::load(const std::vector<DicEntry>& dicEntries,
                             const std::string& defaultEncoding,
                             const std::optional<PersistenceConfiguration>& persistenceConfig) {
    auto load_start = std::chrono::steady_clock::now();
    // std::cerr << "[DictionaryManager] Starting load of " << dicEntries.size() << " dictionaries" << std::endl;

    // Reset VM and loaded files list
    vm_ = std::make_unique<VM>();
    if (storedCallback_) vm_->setCallback(storedCallback_);  // preserve callback through reset
    if (!ghostRoot_.empty()) vm_->setGhostRootPath(ghostRoot_);
    vm_->setMaxFunctionDepth(maxFunctionDepth_);
    vm_->setSaveFilePath(saveFilePath_);
    loadedDicFiles_.clear();
    preprocessorGlobalDefines_.clear();

    int success_count = 0;
    int fail_count = 0;

    // Load and parse each dictionary file
    for (size_t i = 0; i < dicEntries.size(); ++i) {
        const auto& entry = dicEntries[i];
        const auto& path = entry.path;
        auto file_start = std::chrono::steady_clock::now();

        // ファイル名のみ表示（パスが長すぎる場合）
        std::string filename = path;
        auto lastSlash = path.find_last_of("/\\");
        if (lastSlash != std::string::npos) {
            filename = path.substr(lastSlash + 1);
        }

        // std::cerr << "[DictionaryManager] [" << (i+1) << "/" << dicEntries.size() << "] Loading: " << filename << std::endl;

        std::string content = loadFile(path);
        if (content.empty()) {
            std::cerr << "[DictionaryManager] Failed to load file: " << filename << std::endl;
            fail_count++;
            continue;
        }

        // 文字コードを UTF-8 に正規化。per-dic エンコーディング優先、次にデフォルト。
        std::string effectiveEncoding = entry.encoding.empty() ? defaultEncoding : entry.encoding;
        content = decodeContent(content, effectiveEncoding, filename);

        // std::cerr << "[DictionaryManager] Loaded " << content.size() << " bytes, parsing..." << std::endl;

        if (!parseDictionary(content, path)) {
            std::cerr << "[DictionaryManager] Failed to parse: " << filename << std::endl;
            fail_count++;
            // Continue loading other files even if one fails
        } else {
            auto file_end = std::chrono::steady_clock::now();
            auto file_duration = std::chrono::duration_cast<std::chrono::milliseconds>(file_end - file_start).count();
            // std::cerr << "[DictionaryManager] Successfully parsed: " << filename << " (took " << file_duration << "ms)" << std::endl;
            loadedDicFiles_.push_back(path);  // Store successfully loaded file path
            success_count++;
        }
    }

    auto load_end = std::chrono::steady_clock::now();
    auto total_duration = std::chrono::duration_cast<std::chrono::milliseconds>(load_end - load_start).count();

    // 簡潔なサマリーのみ出力
    std::cerr << "[DictionaryManager] Loaded " << success_count << "/" << dicEntries.size()
              << " dictionaries in " << total_duration << "ms" << std::endl;
    if (fail_count > 0) {
        std::cerr << "[DictionaryManager] " << fail_count << " failed" << std::endl;
    }

    // Restore before the framework's load handler. Partial dictionary loads
    // still work as before without replacing their saved profile on unload.
    if (!ghostRoot_.empty() && !dicEntries.empty() && fail_count == 0) {
        configureVariablePersistence(*vm_, ghostRoot_, persistenceConfig);
    }
    // 全辞書が読めなかった場合のみ失敗扱い（一部失敗は継続）
    return success_count > 0 || dicEntries.empty();
}

void DictionaryManager::unload() {
    if (vm_) {
        // THREADSTART のスレッドを止めてから変数を保存する（最大 5 秒待つ）。THREAD* は Ourin 独自の拡張。
        VM::HostLock lock(*vm_);
        vm_->stopAllWorkers(5000);
        vm_->saveDefaultVariablesAutomatically();
    }
    vm_.reset();
    loadedDicFiles_.clear();
}

Value DictionaryManager::executeValue(const std::string& functionName,
                                      const std::vector<std::string>& args) {
    if (!vm_) {
        std::cerr << "[DictionaryManager::execute] ERROR: VM is null!" << std::endl;
        return Value();
    }

    const bool trace = yayaTraceEnabled();
    if (trace) std::cerr << "[DictionaryManager::execute] Function: " << functionName << ", args: " << args.size() << std::endl;

    // ワーカースレッドが動いていれば、文の切れ目で実行権を譲ってもらう。
    VM::HostLock lock(*vm_);

    // Set SHIORI references
    vm_->setReferences(args);

    // Convert string args to Value args for _argv
    std::vector<Value> valueArgs;
    for (const auto& a : args) {
        valueArgs.push_back(Value(a));
    }

    // Execute the function
    if (trace) std::cerr << "[DictionaryManager::execute] Calling vm_->execute()..." << std::endl;
    Value result = vm_->execute(functionName, valueArgs);
    if (trace) std::cerr << "[DictionaryManager::execute] VM execution complete" << std::endl;
    return result;
}

std::string DictionaryManager::execute(const std::string& functionName,
                                       const std::vector<std::string>& args) {
    Value result = executeValue(functionName, args);
    std::string resultStr = result.asString();
    if (yayaTraceEnabled()) std::cerr << "[DictionaryManager::execute] Result length: " << resultStr.length() << std::endl;
    return resultStr;
}

void DictionaryManager::setGhostRoot(const std::string& root) {
    ghostRoot_ = root;
    if (vm_) vm_->setGhostRootPath(root);
}

void DictionaryManager::setMaxFunctionDepth(int depth) {
    maxFunctionDepth_ = depth;
    if (vm_) {
        vm_->setMaxFunctionDepth(depth);
        maxFunctionDepth_ = vm_->maxFunctionDepth();
    }
}

bool DictionaryManager::dicLoad(const std::string& relativePath, const std::string& encoding) {
    if (!vm_) return false;
    // Sandbox: reject absolute paths and parent traversal.
    if (relativePath.empty() || relativePath[0] == '/' ||
        relativePath.find("..") != std::string::npos) {
        return false;
    }
    std::string fullPath = ghostRoot_;
    if (!fullPath.empty() && fullPath.back() != '/') fullPath += '/';
    fullPath += relativePath;

    std::string content = loadFile(fullPath);
    if (content.empty()) return false;
    content = decodeContent(content, encoding.empty() ? "auto" : encoding, relativePath);
    if (!parseDictionary(content, fullPath)) return false;
    // Avoid duplicate tracking in the loaded-files list.
    if (std::find(loadedDicFiles_.begin(), loadedDicFiles_.end(), fullPath) == loadedDicFiles_.end()) {
        loadedDicFiles_.push_back(fullPath);
    }
    return true;
}

bool DictionaryManager::dicUnload(const std::string& relativePath) {
    if (!vm_) return false;
    int sourceId = vm_->findSource(relativePath);
    if (sourceId <= 0) return false;
    vm_->unloadSource(sourceId);
    // Remove from loaded-files list (match by basename).
    auto basename = [](const std::string& p) -> std::string {
        auto pos = p.find_last_of("/\\");
        return (pos == std::string::npos) ? p : p.substr(pos + 1);
    };
    std::string want = basename(relativePath);
    loadedDicFiles_.erase(std::remove_if(loadedDicFiles_.begin(), loadedDicFiles_.end(),
        [&](const std::string& p) { return basename(p) == want; }), loadedDicFiles_.end());
    return true;
}

bool DictionaryManager::appendRuntimeDic(const std::string& code) {
    if (!vm_) return false;
    return parseDictionary(code, "__runtime__");
}

bool DictionaryManager::hasFunction(const std::string& functionName) const {
    if (!vm_) return false;
    VM::HostLock lock(*vm_);
    return vm_->hasFunction(functionName);
}
