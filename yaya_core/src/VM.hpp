#pragma once

#include <pthread.h>

#include "AST.hpp"
#include "Value.hpp"
#include <map>
#include <fstream>
#include <string>
#include <vector>
#include <functional>
#include <optional>
#include <set>
#include <nlohmann/json.hpp>
#include <random>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <string_view>
#include <thread>
#include <unordered_map>
#include "RandomEngine.hpp"

// 変数名の intern。ローカル変数は名前 ID をキーにした小さな表で持つ。
namespace yaya_names {
int intern(std::string_view name);
const std::string& lookup(int id);
}

/// 関数ローカル変数の表。関数あたりの変数は少数なので、ID の線形探索が
/// 文字列キーの木構造より速い。要素の追加で他要素へのポインタは無効になる。
class LocalMap {
public:
    struct Item {
        int id;
        Value value;
    };

    Value* find(int id) noexcept {
        for (auto& item : items_) {
            if (item.id == id) return &item.value;
        }
        return nullptr;
    }
    const Value* find(int id) const noexcept {
        for (const auto& item : items_) {
            if (item.id == id) return &item.value;
        }
        return nullptr;
    }
    Value& slot(int id) {
        if (Value* found = find(id)) return *found;
        items_.push_back(Item{id, Value()});
        return items_.back().value;
    }
    /// hint は前回この名前が見つかった位置。同じ関数の局所変数は毎回同じ順に作られるので、
    /// ほとんどの場合は 1 回の比較で見つかる。
    Value* find(int id, std::uint32_t& hint) noexcept {
        if (hint < items_.size() && items_[hint].id == id) return &items_[hint].value;
        for (std::size_t i = 0; i < items_.size(); ++i) {
            if (items_[i].id == id) {
                hint = static_cast<std::uint32_t>(i);
                return &items_[i].value;
            }
        }
        return nullptr;
    }
    Value& slot(int id, std::uint32_t& hint) {
        if (Value* found = find(id, hint)) return *found;
        hint = static_cast<std::uint32_t>(items_.size());
        items_.push_back(Item{id, Value()});
        return items_.back().value;
    }
    bool contains(int id) const noexcept { return find(id) != nullptr; }
    const std::vector<Item>& items() const noexcept { return items_; }
    std::vector<Item>& storage() noexcept { return items_; }

private:
    std::vector<Item> items_;
};

/// 関数呼び出しごとの追跡ログを stderr に出すか（環境変数 OURIN_YAYA_TRACE=1）。
/// 既定では出さない。毎フレーム request が来るゴーストではログ出力そのものが負荷になる。
bool yayaTraceEnabled();

// Callback interface for VM to request operations from host
class VMCallback {
public:
    virtual ~VMCallback() = default;
    
    // File I/O operations
    virtual nlohmann::json fileOperation(const std::string& op, const nlohmann::json& params) = 0;
    
    // Execute system command
    virtual nlohmann::json executeCommand(const std::string& command, bool wait) = 0;
    // EXECUTE / EXECUTE_WAIT は常にこの経路でホストへ委ねる。
    virtual nlohmann::json executeCommandWithArguments(const std::string& command, bool wait, const std::string& arguments) {
        if (!arguments.empty()) return {{"ok", false}, {"status", 501}};
        return executeCommand(command, wait);
    }
    
    // Plugin/SAORI operations
    virtual nlohmann::json pluginOperation(const std::string& op, const nlohmann::json& params) = 0;

    // FMO (Forged Memory Object) 読み取り。op="read" でスナップショット文字列
    // （`id.key\x01value\r\n` 形式）を返す。デフォルトは未対応（空）。
    virtual nlohmann::json fmoOperation(const std::string& op, const nlohmann::json& params) {
        (void)op; (void)params;
        return nlohmann::json{{"ok", false}, {"error", "FMO host callback unavailable"}};
    }

    // Dynamic dictionary operations (Phase 6). Returns success flag.
    virtual bool dicLoad(const std::string& relativePath, const std::string& encoding) { (void)relativePath; (void)encoding; return false; }
    virtual bool dicUnload(const std::string& relativePath) { (void)relativePath; return false; }
};

class VM {
public:
    VM();
    ~VM();

    // ホスト（SHIORI request を処理するスレッド）が VM に触れる間保持するロック。
    // THREADSTART で起動したワーカーは文の切れ目でこのロックを譲る。
    class HostLock {
    public:
        explicit HostLock(VM& vm) : vm_(vm) { vm_.acquireHost(); }
        ~HostLock() { vm_.releaseHost(); }
        HostLock(const HostLock&) = delete;
        HostLock& operator=(const HostLock&) = delete;
    private:
        VM& vm_;
    };

    /// 動作中のワーカースレッドへ中断を求め、最大 timeoutMs 待つ（unload 用）。
    void stopAllWorkers(int timeoutMs);

    /// システム関数（組込関数）があるか。#ifdef __AYA_SYSTEM_SYSFUNC_名前__ の判定に使う。
    bool hasBuiltinFunction(const std::string& name) const { return builtins_.find(name) != builtins_.end(); }

    // Set callback for host operations
    void setCallback(VMCallback* callback) { callback_ = callback; }

    /// One function declaration within the (possibly overloaded) registry.
    struct FunctionDecl {
        std::shared_ptr<AST::FunctionNode> node;
        int sourceId = 0;           // owning dictionary source id (0 = builtin/core)
        int declarationOrder = 0;   // global load order (stable iteration)
        bool enabled = true;        // toggled by UNDEFFUNC
        bool nonoverload = false;   // YAYA `nonoverload` attribute
        bool isWhen = false;        // YAYA `when` attribute
    };

    // Begin a new parse/load scope; functions registered afterwards belong to `sourceId`.
    // Returns the new source id. If sourceName is non-empty it is recorded for DICUNLOAD.
    int beginSource(const std::string& sourceName = "");
    // Register a function (attaches to the current source scope).
    void registerFunction(const std::string& name, std::shared_ptr<AST::FunctionNode> func);
    // Unregister every declaration owned by `sourceId` (DICUNLOAD).
    void unloadSource(int sourceId);
    // Find the source id whose name matches (DICUNLOAD by filename). Returns -1 if not found.
    int findSource(const std::string& sourceName) const;
    // Disable all enabled declarations of a function name (UNDEFFUNC).
    bool undefFunction(const std::string& name);
    // Read/modify declaration metadata (FUNCDECL_*).
    bool funcDeclRead(const std::string& name, std::string& out) const;
    bool funcDeclWrite(const std::string& name, const std::string& decl);
    bool funcDeclErase(const std::string& name);

    // Execute a function by name
    Value execute(const std::string& functionName, const std::vector<Value>& args);
    
    // Set/get variables
    void setVariable(const std::string& name, const Value& value);
    Value getVariable(const std::string& name) const;
    
    // Set reference values (from SHIORI request)
    void setReferences(const std::vector<std::string>& refs);

    // Check if a function is registered
    bool hasFunction(const std::string& name) const;

    // YAYA の fncdepth: ユーザー関数の呼び出しの深さの上限（yaya-shiori の CCallLimit）。
    // 既定 32、0 は無制限、0 以外で 2 未満は 2。超えた呼び出しは本体を実行せずに空を返す。
    static constexpr int DEFAULT_FUNCTION_DEPTH = 32;
    // ホスト（YayaCore）だけが呼ぶ内部関数の名前。辞書の識別子には \x01 を書けない。
    static constexpr const char* kUnconfiguredPersistenceRestore = "\x01ourin.restore-unconfigured-variables";
    void setMaxFunctionDepth(int depth) {
        maxFunctionDepth_ = depth < 0 ? DEFAULT_FUNCTION_DEPTH : (depth == 1 ? 2 : depth);
    }
    int maxFunctionDepth() const { return maxFunctionDepth_; }

    // Set the ghost root path used to anchor relative persistence/DICLOAD paths.
    void setGhostRootPath(const std::string& path) { ghostRootPath_ = path; }
    // An embedded SAORI can read its own package and use shadow copies of
    // shell descriptors supplied by the host. Standalone dictionaries have
    // no shadow mappings.
    void setHostedFiles(std::string root, std::map<std::string, std::string> files) {
        hostedRoot_ = std::move(root);
        hostedFiles_ = std::move(files);
    }
    void setSaveFilePath(const std::string& path) { saveFilePath_ = path; }
    std::string getGhostRootPath() const { return ghostRootPath_; }

    void configureDefaultPersistence(bool autoSave, bool encodedSave, std::string saveCharset,
                                     std::string oldSaveCharset, std::string preferredDefaultSavePath = {});
    void saveDefaultVariablesAutomatically();

    // 辞書ロード時プリプロセッサ (#globaldefine) からの登録口。
    // ISGLOBALDEFINE / SETGLOBALDEFINE / PROCESSGLOBALDEFINE と同じマップを共有する。
    void registerGlobalDefine(const std::string& name, const std::string& value) {
        globalDefines_[name] = value;
    }

private:
    VMCallback* callback_ = nullptr;
    // Function registry: supports multiple declarations per name (YAYA overload).
    std::map<std::string, std::vector<FunctionDecl>> functions_;
    // Source-id management for dictionary ownership (DICLOAD/DICUNLOAD).
    int nextSourceId_ = 1;
    int currentSourceId_ = 0;
    std::map<int, std::string> sourceNames_;
    int nextDeclarationOrder_ = 0;

    // Variable storage (global variables)
    std::map<std::string, Value> variables_;

    // グローバル変数が削除されるたびに進む世代番号。構文木に覚えさせた
    // 格納場所ポインタ（AST::VarCache）はこの番号が変わると無効になる。
    std::uint32_t globalsGen_ = 1;
    // 関数表が変わるたびに進む世代番号（AST::CallCache の無効化用）。
    std::uint32_t functionsGen_ = 1;

    // Local variable scope stack (for variables starting with '_')
    struct LocalVariables {
        LocalMap values;
        std::map<std::string, std::string> delimiters;
        const std::string* functionName = nullptr;   // 診断用（タイムアウト時の呼び出し経路）
    };
    std::vector<LocalVariables> localScopes_;
    // 関数呼び出しごとの確保を避けるため、使い終えたローカル表の領域を再利用する。
    std::vector<std::vector<LocalMap::Item>> localStoragePool_;

    // Ourin's original one-argument SETDELIM extension.
    std::string arrayDelimiter_ = ",";
    const std::string* configuredDelimiter(const std::string& name) const;
    std::string variableDelimiter(const std::string& name) const;
    void setVariableDelimiter(const std::string& name, const std::string& delimiter);

    // FCHARSET で設定するテキストファイルの既定文字コード。
    // 0=Shift_JIS/CP932、1=UTF-8、127=OS既定（macOSではUTF-8として扱う）。
    int fileCharset_ = 1;
    // FOPEN で開いたファイル（YAYA はファイル名で識別する）。VM ごとに持つので、unload で
    // VM を作り直すと開いていたファイルはすべて閉じる。キーは解決済みのフルパス。
    struct YayaOpenFile {
        std::unique_ptr<std::fstream> stream;
        bool binary = false;
        bool firstLine = true;
    };
    std::map<std::string, YayaOpenFile> openFiles_;

    // SHIORI reference values
    std::vector<Value> references_;

    // Persistence/settings (Phase 7)
    std::string hostedRoot_;
    std::map<std::string, std::string> hostedFiles_;
    std::string saveFilePath_; // Host-provided module load path, independent of basepath.
    std::string ghostRootPath_;                          // base dir for SAVEVAR/RESTOREVAR/DICLOAD
    std::map<std::string, Value> settings_;              // GETSETTING/SETSETTING store
    std::vector<std::string> tempVarNames_;              // SHIORI3FW.RegisterTempVar (not persisted)
    struct SavedVariableAttributes {
        std::string delimiter;
        std::string callbacks;
    };
    std::map<std::string, SavedVariableAttributes> savedVariableAttributes_;
    std::set<std::string> migrationSources_;
    std::string configuredSavePath_;
    std::string legacyDefaultSavePath_;
    bool hasSaveConfiguration_ = false;
    // 保存設定の無いロードで、ホストの要求により既定の変数ファイルを使うか。
    bool unconfiguredPersistence_ = false;
    bool defaultSaveBlocked_ = false;
    std::string defaultVariablePath() const;
    std::string variableFilePath(const std::string& name) const;
    std::string saveSetting(const std::string& name, const char* fallback) const;
    bool saveVariableFile(const std::string& name);
    bool restoreVariableFile(const std::string& name);
    int lastError_ = 0;                                   // GETLASTERROR/SETLASTERROR
    std::string lastErrorDesc_;                           // optional last error description
    std::vector<std::string> errorLog_;                   // GETERRORLOG/CLEARERRORLOG

    // SAORI multi-value response storage (Phase 8): last REQUESTLIB extras.
    std::vector<Value> saoriValueex_;                     // valueex0, valueex1, ...
    std::string saoriCharset_;                            // CHARSETLIB default charset
    std::map<std::string, std::string> saoriModuleCharsets_;
    std::string saoriModuleKey(std::string name) const;
    std::string saoriRequestCharset(const std::string& module, const std::string& fallback = "UTF-8") const;

    // Runtime global defines (Phase 10): name → replacement text.
    std::map<std::string, std::string> globalDefines_;

    // LSO() 用: 直近に評価された parallel（本家の {a,b,c} ランダム選択相当）で
    // 選ばれた候補のインデックス。未選択時は -1。
    int lastSelectedIndex_ = -1;

    // OUTPUTNUM() 用: 直近に execute() した array/sequential 関数が収集した候補数。
    int lastOutputNum_ = 0;

    // 文字列中の `%[n]` が参照する、同一文字列内の直前の埋め込み値。
    std::vector<std::string> embeddedHistory_;

    // Built-in functions
    std::map<std::string, std::function<Value(const std::vector<Value>&)>> builtins_;

    // 直近の RE_SEARCH / RE_MATCH / RE_GREP のマッチ結果
    // （RE_GETSTR / RE_GETPOS / RE_GETLEN で取得する）
    std::vector<Value> reMatchStrings_;
    std::vector<Value> reMatchPositions_;
    std::vector<Value> reMatchLengths_;
    // RE_OPTION で設定する正規表現オプション（bit0: icase, bit1: multiline）
    int reOptions_ = 0;

    // 再帰深度制限（無限ループ防止）。fncdepth が無制限でもこれは超えない。
    int recursion_depth_ = 0;
    // The native evaluator consumes stack for both expressions and calls.
    static constexpr int MAX_RECURSION_DEPTH = 128;

    // 実行中のユーザー関数の深さと、その上限（fncdepth）。
    int functionDepth_ = 0;
    int maxFunctionDepth_ = DEFAULT_FUNCTION_DEPTH;

    // 実行タイムアウト（無限ループ防止）
    std::chrono::steady_clock::time_point execution_start_time_;
    static constexpr int MAX_EXECUTION_TIME_MS = 120000; // 120秒（load()初期化用）

    // YAYA 前置 '&'（参照渡し）の解決用ヘルパ。
    // ノードが UnaryOpNode("&", operand) で、operand が変数または配列要素参照なら
    // その格納位置を表す RefTarget を返す（配列添字はこの時点で評価する）。
    // `&array[i][j]` のような入れ子添字も、ルート変数からの添字列として保持する。
    struct RefTarget {
        std::string varName;
        std::vector<int> arrayIndices;
        // `_` 変数は呼び出し元のローカルスコープを保持する必要がある。
        // ネストした関数の実行中に現在の最上位スコープへ書くと、呼び出し元ではなく
        // 呼び出し先の同名ローカル変数を更新してしまうため、解決時の深さを記録する。
        bool isLocal = false;
        size_t localScopeIndex = 0;
    };

    struct ReferenceArgument {
        size_t argumentIndex = 0;
        RefTarget target;
        std::optional<size_t> arrayWidth;
    };

    // 通常のユーザー関数呼び出しへ渡す参照引数。execute() の入口で1フレーム消費し、
    // 関数終了時に更新済みの `_argv[index]` を呼び出し元の格納場所へ書き戻す。
    std::vector<std::vector<ReferenceArgument>> pendingReferenceArguments_;

    // return / break / continue は例外ではなく状態で伝える（例外は 1 回あたり
    // マイクロ秒単位のコストがあり、関数呼び出しの多い辞書で支配的になる）。
    // Stop は THREADSTOP・unload・実行時間超過による打ち切りで、関数境界でも消えない。
    enum Control : int { CtlNone = 0, CtlReturn, CtlBreak, CtlContinue, CtlStop };
    int ctl_ = CtlNone;
    Value ctlValue_;          // return の値、または break で持ち出す出力
    int tickBudget_ = 0;      // slowTick() までの残り文数
    bool intFailHard_ = false; // tryEvalInt が型違いで失敗したか（未定義・void は含めない）

    using BuiltinFn = std::function<Value(const std::vector<Value>&)>;

    // Execution helpers
    Value executeNode(const std::shared_ptr<AST::Node>& node) { return exec(node.get()); }
    Value exec(const AST::Node* node);
    Value executeBlock(const std::vector<std::shared_ptr<AST::Node>>& statements);
    // Execute a single function declaration body honoring its type modifier (array/sequential/void).
    // Used both for direct calls and overload concatenation.
    Value executeFunctionDecl(const FunctionDecl& decl);
    Value evaluateBinaryOp(const std::string& op, const Value& left, const Value& right);
    Value evaluateUnaryOp(const std::string& op, const Value& operand);
    Value callBuiltin(const std::string& name, const std::vector<Value>& args);
    std::string interpolateString(const std::string& str);

    Value binaryOp(int opcode, const Value& left, const Value& right);
    Value execCall(const AST::CallNode* call, bool wantResult);
    Value assignNestedElement(const AST::Node* lhs, int kind, Value rhs, bool wantResult);
    Value execAssignFamily(const AST::CallNode* call, int kind, bool wantResult);
    Value execArrayAccess(const AST::ArrayAccessNode* access);
    bool execBool(const AST::Node* node);
    /// 副作用なしの整数式として評価できたら true。失敗時は何も変更しない。
    bool tryEvalInt(const AST::Node* node, std::int64_t& out);
    /// 副作用なしで値の場所を得る（定数・値のある変数・整数添字の配列要素）。
    const Value* peek(const AST::Node* node);
    void prepareLiteral(const AST::LiteralNode* literal);
    Value* findSlot(const std::string& name, AST::VarCache& cache);
    Value& makeSlot(const std::string& name, AST::VarCache& cache);
    void resolveCall(const std::string& name, AST::CallCache& cache);
    Value callUser(const std::string& functionName, std::vector<FunctionDecl>& decls,
                   std::vector<Value>&& args);
    void pushLocalScope();
    void popLocalScope();
    void tick() {
        if (--tickBudget_ <= 0 ||
            (activeWorker_ != nullptr && yieldRequested_.load(std::memory_order_relaxed))) {
            slowTick();
        }
    }
    void slowTick();

    // 文字列埋め込み %(...) と EVAL の構文解析結果キャッシュ。
    std::unordered_map<std::string, std::shared_ptr<AST::FunctionNode>> snippetCache_;
    std::shared_ptr<AST::FunctionNode> parseSnippet(const std::string& source);

    // ---- スレッド（THREADSTART 系）----
    // 辞書の関数を同時に実行できるのは 1 スレッドだけ（GIL 方式）。実行権を持つ
    // スレッドの実行状態が VM のメンバに載っており、譲るときに退避・復元する。
    struct ExecState {
        std::vector<LocalVariables> localScopes;
        int recursionDepth = 0;
        int functionDepth = 0;
        std::chrono::steady_clock::time_point executionStart;
        std::vector<std::string> embeddedHistory;
        std::vector<std::vector<ReferenceArgument>> pendingReferenceArguments;
        int ctl = CtlNone;
        Value ctlValue;
        int tickBudget = 0;
        int lastSelectedIndex = -1;
        int lastOutputNum = 0;
        std::vector<Value> reMatchStrings;
        std::vector<Value> reMatchPositions;
        std::vector<Value> reMatchLengths;
        int lastError = 0;
        std::string lastErrorDesc;
    };
    struct Worker {
        int id = 0;
        std::string functionName;
        std::vector<Value> args;
        // 再帰下降の評価器が深く積むので、既定（macOS は 512KB）より大きいスタックで起こす。
        pthread_t thread{};
        bool started = false;
        ExecState state;
        std::atomic<bool> stopRequested{false};
        // -1 相当は表に無いこと。0: 実行中 / 1: 正常終了 / 2: 中断 / 3: エラー終了
        int status = 0;
        std::atomic<bool> finished{false};
        bool closeWhenFinished = false;
        Value result;
    };
    void swapExecState(ExecState& state);
    void acquireHost();
    void releaseHost();
    void workerAcquire(Worker* worker);
    void workerRelease(Worker* worker);
    void workerYield();
    void workerMain(Worker* worker);
    /// 実行権を手放して最大 ms 待つ（SLEEP / THREADJOIN）。pred が真になれば早く戻る。
    void waitReleased(std::int64_t ms, const std::function<bool()>& pred);
    void pruneFinishedWorkers();
    bool hasLiveWorkers() const {
        for (const auto& entry : workers_) {
            if (!entry.second->finished) return true;
        }
        return false;
    }
    static void* workerEntry(void* context);
    int startWorker(const std::string& functionName, std::vector<Value>&& args);
    void joinWorkerThread(Worker& worker);

    std::mutex gilMutex_;
    std::condition_variable gilCv_;
    bool gilHeld_ = false;
    int hostWaiting_ = 0;
    int hostDepth_ = 0;
    std::thread::id hostThread_;
    std::uint64_t nextTicket_ = 0;
    std::uint64_t servingTicket_ = 0;
    std::atomic<int> workersWaiting_{0};  // GIL の外（実行ループ）からも読むため atomic
    std::atomic<bool> yieldRequested_{false};
    Worker* activeWorker_ = nullptr;      // 実行権を持つワーカー（ホストなら nullptr）
    std::map<int, std::shared_ptr<Worker>> workers_;
    std::vector<int> finishedOrder_;
    int nextWorkerId_ = 1;
    bool unloading_ = false;

    std::optional<RefTarget> tryResolveReference(const AST::Node* node);
    Value readReference(const RefTarget& target);
    void writeReference(const RefTarget& target, const Value& value);
    
    // Register built-in functions
    void registerBuiltins();
};
