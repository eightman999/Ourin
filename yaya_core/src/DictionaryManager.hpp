#pragma once

#include <string>
#include <vector>
#include <memory>
#include <optional>
#include "VM.hpp"

class DictionaryManager {
public:
    DictionaryManager();
    
    // Set VM callback for host operations
    void setCallback(VMCallback* callback);

    /// Structured dic entry: (relative path, optional per-file encoding hint).
    /// Empty encoding => inherit the default encoding passed to load().
    struct DicEntry {
        std::string path;
        std::string encoding;  // may be empty
    };

    struct PersistenceConfiguration {
        std::string path;
        std::string root;
        std::string moduleBasename;
    };

    // Load with a single global encoding (legacy/compat).
    bool load(const std::vector<std::string>& dicPaths,
              const std::string& encoding);
    // Load with per-file encoding metadata. Entries with empty encoding fall back to defaultEncoding.
    bool load(const std::vector<DicEntry>& dicEntries,
              const std::string& defaultEncoding,
              const std::optional<PersistenceConfiguration>& persistenceConfig = std::nullopt);
    void unload();
    /// Execute a function while preserving the YAYA return type.
    ///
    /// The SHIORI host must distinguish a script string from numeric control
    /// results such as the `0` returned by Emily4's no-op mouse handlers.
    /// `execute()` remains the string-compatible boundary for existing callers.
    Value executeValue(const std::string& functionName,
                       const std::vector<std::string>& args);
    std::string execute(const std::string& functionName,
                        const std::vector<std::string>& args);

    // Check if a function exists in the loaded dictionaries
    bool hasFunction(const std::string& functionName) const;

    // Get list of loaded dictionary files
    const std::vector<std::string>& getLoadedDicFiles() const { return loadedDicFiles_; }

    // --- Dynamic dictionary operations (Phase 6) ---
    // Load a single dictionary file at runtime (DICLOAD). Resolves under ghostRoot.
    bool dicLoad(const std::string& relativePath, const std::string& encoding);
    // Unload a previously loaded dictionary file by relative/basename (DICUNLOAD).
    bool dicUnload(const std::string& relativePath);
    // Append runtime code as a synthetic dictionary (APPEND_RUNTIME_DIC).
    bool appendRuntimeDic(const std::string& code);
    // Set the base directory used to anchor relative paths.
    void setGhostRoot(const std::string& root);
    void setHostedFiles(std::string root, std::map<std::string, std::string> files) {
        if (vm_) vm_->setHostedFiles(std::move(root), std::move(files));
    }
    // YAYA の fncdepth（ユーザー関数の呼び出しの深さの上限）。load で作り直す VM にも引き継ぐ。
    void setMaxFunctionDepth(int depth);
    void setSaveFilePath(const std::string& path) { saveFilePath_ = path; if (vm_) vm_->setSaveFilePath(path); }

private:
    std::unique_ptr<VM> vm_;
    VMCallback* storedCallback_ = nullptr;  // preserved across VM resets
    std::vector<std::string> loadedDicFiles_;  // Paths of successfully loaded dic files
    std::string ghostRoot_;
    std::string saveFilePath_;
    int maxFunctionDepth_ = VM::DEFAULT_FUNCTION_DEPTH;
    // #globaldefine で登録された置換（登録順を保持）。load() 開始時にクリアされ、
    // 登録以降にロードされる全ファイルへ適用される。
    std::vector<std::pair<std::string, std::string>> preprocessorGlobalDefines_;
    std::string loadFile(const std::string& path);
    std::string decodeContent(const std::string& raw,
                              const std::string& encoding,
                              const std::string& filename);
    // 行頭 #define / #globaldefine ディレクティブの解釈とテキスト置換（本家YAYA互換）
    std::string preprocessDirectives(const std::string& content);
    bool parseDictionary(const std::string& content, const std::string& sourceName);
};
