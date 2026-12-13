import Foundation

/// Codable request sent to yaya_core helper.
struct YayaRequest: Codable {
    struct PersistenceConfiguration: Codable {
        let path: String
        let root: String
        let module_basename: String

        init(file: URL, ghost: URL, moduleBasename: String) {
            path = file.standardizedFileURL.path
            root = ghost.standardizedFileURL.path
            module_basename = moduleBasename
        }
    }

    let cmd: String
    let ghost_root: String?
    var saori_root: String?
    var shell_descriptors: [String: String]?
    /// Keep the caller's directory spelling in the dictionary's load callback.
    let load_directory: String?
    let persistence_config: PersistenceConfiguration?
    let dic: [String]?
    /// Structured dic entries with per-file encoding: [["path":..,"encoding":..], ...].
    /// Takes precedence over `dic` when present (transition compatibility).
    let dic_entries: [[String: String]]?
    let encoding: String?
    let env: [String:String]?
    let method: String?
    let id: String?
    let headers: [String:String]?
    let ref: [String]?
    let message_path: String?
    /// YAYA の設定の fncdepth（関数の呼び出しの深さの上限。0 は無制限）。nil なら yaya_core の既定。
    let fncdepth: Int?
    let save_file: String?
    /// `raw_request` 用。辞書の `request` へそのまま渡す要求文。
    let raw: String?
    /// EXECUTE / EXECUTE_WAIT をホスト（`YayaExecutionGate`）へ委ねる。本体の load では常に true。
    let host_execute: Bool?

    // Convenience initializer that keeps existing call sites simple.
    init(cmd: String, ghost_root: String? = nil, dic: [String]? = nil, dic_entries: [[String: String]]? = nil,
         encoding: String? = nil, env: [String:String]? = nil, method: String? = nil,
         id: String? = nil, headers: [String:String]? = nil, ref: [String]? = nil,
         messagePath: String? = nil, fncdepth: Int? = nil, saveFile: String? = nil, raw: String? = nil,
         hostExecute: Bool? = nil, loadDirectory: String? = nil,
         persistenceConfig: PersistenceConfiguration? = nil) {
        self.cmd = cmd; self.ghost_root = ghost_root; self.dic = dic; self.dic_entries = dic_entries
        self.encoding = encoding; self.env = env; self.method = method; self.id = id
        self.headers = headers; self.ref = ref
        self.message_path = messagePath
        self.fncdepth = fncdepth
        self.save_file = saveFile
        self.raw = raw
        self.host_execute = hostExecute
        self.load_directory = loadDirectory
        self.persistence_config = persistenceConfig
    }
}

/// Adapter that communicates with YAYA core via JSON line IPC.
final class YayaAdapter: GhostShioriRuntime {
    private var proc = Process()
    private var inPipe = Pipe()
    private var outPipe = Pipe()
    private var errPipe = Pipe()
    private let ioQueue = DispatchQueue(label: "yaya.adapter.io")
    private static let hostOperationMarker = Data("\"host_op\"".utf8)
    /// helper の標準出力から読んだ未処理バイト列（`ioQueue` 専用）。
    private var readBuffer = Data()
    private var readBufferStart = 0
    private var readChunk = [UInt8](repeating: 0, count: 64 * 1024)
    private let recoveryLock = NSLock()
    private let executableURL: URL
    private var lastLoadContext: ShioriRuntimeLoadContext?

    let kind: ShioriRuntimeKind = .yaya
    private(set) var isLoaded = false

    /// Resource manager for handling SHIORI resource GET requests
    public var resourceManager: ResourceManager?
    private let saoriManager = SaoriManager()
    private var saoriRoot: URL?
    private var shellFiles: [String: String]?
    private var isSaoriModule: Bool { saoriRoot != nil }
    /// EXECUTE / EXECUTE_WAIT の確認・許可リスト・実行を担う。
    var executionGate = YayaExecutionGate.shared
    private var currentGhostRoot: URL?

    /// FMO スナップショット供給クロージャ（READFMO 用）。
    /// AppDelegate が起動時に設定する。`id.key\x01value\r\n` 形式の文字列を返すこと。
    public static var fmoSnapshotProvider: (() -> String)?

    /// Create adapter. The helper executable is searched in the app bundle by default.
    convenience init?() {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: "yaya_core") else {
            NSLog("[YayaAdapter] Could not locate yaya_core executable in bundle")
            return nil
        }
        self.init(executableURL: url)
    }

    /// テストおよび再起動可能なtransport用の明示実行ファイルinitializer。
    init?(executableURL: URL) {
        self.executableURL = executableURL
        guard launchHelper() else { return nil }
    }

    @discardableResult
    private func launchHelper() -> Bool {
        proc = Process()
        inPipe = Pipe()
        outPipe = Pipe()
        errPipe = Pipe()
        // 前の世代の helper が残した読みかけは、新しい helper の応答ではない。
        readBuffer.removeAll(keepingCapacity: true)
        readBufferStart = 0
        let url = executableURL
        proc.executableURL = url
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Monitor stderr in background, but avoid flooding logs unless verbose
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard let str = String(data: data, encoding: .utf8), !str.isEmpty else { return }
            let text = str.trimmingCharacters(in: .newlines)
            // Split by lines in case multiple messages arrive at once
            for rawLine in text.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                if Log.verbose {
                    NSLog("[yaya_core stderr] \(line)")
                } else {
                    // Only surface important lines in non-verbose mode
                    if line.localizedCaseInsensitiveContains("error") ||
                       line.localizedCaseInsensitiveContains("failed") {
                        NSLog("[yaya_core stderr] \(line)")
                    }
                }
            }
        }

        do {
            try proc.run()
            NSLog("[YayaAdapter] Launched yaya_core at \(url.path)")
            return true
        } catch {
            NSLog("[YayaAdapter] Failed to launch yaya_core at \(url.path): \(error)")
            return false
        }
    }

    /// Send encodable object as one JSON line.
    private func send<T: Encodable>(_ obj: T) throws {
        let data = try JSONEncoder().encode(obj)
        try sendJSONLine(data)
    }

    private func sendJSONObject(_ obj: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: obj)
        try sendJSONLine(data)
    }

    private func sendJSONLine(_ data: Data) throws {
        inPipe.fileHandleForWriting.write(data)
        inPipe.fileHandleForWriting.write(Data([0x0a]))
    }

    /// Read a single line from helper.
    ///
    /// 1バイトずつ読むと、100KB 級の応答（1フレーム分のスクリプト）で read が
    /// 10万回走る。まとめて読み、改行より後ろは次の行のために残す。
    /// `ioQueue` 上からだけ呼ばれる。
    private func readLine() throws -> Data? {
        let fd = outPipe.fileHandleForReading.fileDescriptor
        while true {
            let scanStart = readBufferStart
            // Data の firstIndex(of:) は 1 バイトずつの添字アクセスになり遅いので memchr で探す。
            let newlineIndex: Int? = readBuffer.withUnsafeBytes { raw -> Int? in
                guard let base = raw.baseAddress, raw.count > scanStart,
                      let hit = memchr(base + scanStart, 0x0a, raw.count - scanStart) else { return nil }
                return base.distance(to: UnsafeRawPointer(hit))
            }
            if let newline = newlineIndex {
                let line = readBuffer.subdata(in: readBufferStart..<newline)
                readBufferStart = newline + 1
                if readBufferStart >= readBuffer.count {
                    readBuffer.removeAll(keepingCapacity: true)
                    readBufferStart = 0
                }
                return line.isEmpty ? nil : line
            }
            if readBufferStart > 0 {
                readBuffer.removeSubrange(0..<readBufferStart)
                readBufferStart = 0
            }
            let count = readChunk.withUnsafeMutableBytes { raw -> Int in
                while true {
                    let n = Darwin.read(fd, raw.baseAddress, raw.count)
                    if n < 0, errno == EINTR { continue }
                    return n
                }
            }
            guard count > 0 else {
                // EOF または読み取り失敗。途中までの行は従来どおり返す。
                let rest = readBuffer
                readBuffer.removeAll(keepingCapacity: true)
                return rest.isEmpty ? nil : rest
            }
            readChunk.withUnsafeBytes { raw in
                readBuffer.append(raw.bindMemory(to: UInt8.self).baseAddress!, count: count)
            }
        }
    }

    /// Send request and decode response.
    private func exchange(_ req: YayaRequest) throws -> YayaResponse? {
        Log.debug("[YayaAdapter] exchange() sending request: cmd=\(req.cmd), id=\(req.id ?? "nil")")
        try send(req)
        Log.debug("[YayaAdapter] exchange() request sent, waiting for response...")
        while true {
            guard let line = try readLine() else {
                NSLog("[YayaAdapter] exchange() readLine() returned nil")
                return nil
            }

            // 通常の応答は host_op を含まない。大きな応答を二度解析しないよう先に確かめる。
            if line.range(of: Self.hostOperationMarker) != nil,
               let jsonAny = try? JSONSerialization.jsonObject(with: line),
               let jsonObj = jsonAny as? [String: Any],
               let hostOp = jsonObj["host_op"] as? String {
                try handleHostOperation(hostOp, payload: jsonObj)
                continue
            }

            Log.debug("[YayaAdapter] exchange() received \(line.count) bytes, decoding...")
            let response = try JSONDecoder().decode(YayaResponse.self, from: line)
            Log.debug("[YayaAdapter] exchange() decoded response: ok=\(response.ok)")
            if let value = response.value {
                let preview = String(value.prefix(200))
                Log.debug("[YayaAdapter] Decoded value preview: \(preview)")
            }
            return response
        }
    }

    private func handleHostOperation(_ hostOp: String, payload: [String: Any]) throws {
        // A nested SAORI may process its own dictionaries but must not open
        // another helper, call native libraries or inherit host operations.
        guard !isSaoriModule else {
            try sendJSONObject(["ok": false, "error": "host operation unavailable in SAORI"])
            return
        }
        switch hostOp {
        case "plugin":
            let req = payload["params"] as? [String: Any] ?? [:]
            let operation = req["operation"] as? String ?? ""
            let params = req["params"] as? [String: Any] ?? [:]
            let response = handlePluginOperation(operation, params: params)
            try sendJSONObject(response)
        case "execute":
            let params = payload["params"] as? [String: Any] ?? [:]
            try sendJSONObject(executionGate.handle(params: params, ghostRoot: currentGhostRoot))
        case "fmo":
            // READFMO からの同期問い合わせ。現在の FMO スナップショットを返す。
            let req = payload["params"] as? [String: Any] ?? [:]
            let operation = req["operation"] as? String ?? ""
            switch operation {
            case "read":
                let snapshot = Self.fmoSnapshotProvider?() ?? ""
                try sendJSONObject(["ok": true, "snapshot": snapshot])
            default:
                try sendJSONObject(["ok": false, "error": "unsupported fmo operation: \(operation)"])
            }
        default:
            try sendJSONObject(["ok": false, "error": "unsupported host_op: \(hostOp)"])
        }
    }

    /// Try an exchange with timeout; returns nil on timeout.
    private func exchange(_ req: YayaRequest, timeout: TimeInterval) -> YayaResponse? {
        var result: YayaResponse?
        let group = DispatchGroup()
        group.enter()
        ioQueue.async {
            defer { group.leave() }
            do { result = try self.exchange(req) } catch { result = nil }
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            NSLog("[YayaAdapter] exchange timed out for cmd=\(req.cmd)")
            // 読み取りタスクを残すと直列ioQueueが永久に詰まり、遅延応答を次要求へ
            // 誤配送する。プロセス終了でpipeをEOFにして、当該世代を必ず破棄する。
            forceTerminate()
            return nil
        }
        if result == nil {
            forceTerminate()
        }
        return result
    }

    /// Load dictionaries for a ghost and perform capability handshake.
    /// - Parameter encoding: yaya.txt の charset 指定（"Shift_JIS" 等）。"auto" は自動判定（UTF-8妥当→UTF-8、それ以外はCP932変換）。
    @discardableResult
    func load(ghostRoot: URL, dicEntries: [DicEntry], encoding: String = "auto", functionDepthLimit: Int? = nil,
              saveFile: String? = nil, shioriHandshake: Bool = true,
              persistenceConfig: YayaRequest.PersistenceConfiguration? = nil) -> Bool {
        isLoaded = false
        guard proc.isRunning else {
            NSLog("[YayaAdapter] load() rejected because yaya_core is not running")
            return false
        }
        saoriManager.setGhostRoot(ghostRoot)
        let physicalRoot = UkagakaModuleABI.physicalPath(for: ghostRoot) ?? ghostRoot.path
        let profile = ghostRoot.appendingPathComponent("profile", isDirectory: true)
        if !FileManager.default.fileExists(atPath: profile.path) {
            do {
                try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
            } catch {
                Log.debug("[YayaAdapter] Could not create the ghost profile: \(error)")
            }
        }
        Log.debug("[YayaAdapter] load() called with ghostRoot: \(ghostRoot.path), dics: \(dicEntries.count) files")

        // First, try to load messagetxt file if available
        let messagetxtDir = URL(fileURLWithPath: physicalRoot).appendingPathComponent("messagetxt")
        if FileManager.default.fileExists(atPath: messagetxtDir.path) {
            // Try to load language-specific message file (prefer japanese.txt for now)
            let messageFileNames = ["japanese.txt", "english.txt", "simplified-chinese.txt", "traditional-chinese.txt", "classical-chinese.txt"]
            for fileName in messageFileNames {
                let messagePath = messagetxtDir.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: messagePath.path) {
                    Log.debug("[YayaAdapter] Loading message file: \(fileName)")
                    let messageRequest = YayaRequest(cmd: "load_messages",
                        messagePath: UkagakaModuleABI.physicalPath(for: messagePath) ?? messagePath.path)
                    if let response = exchange(messageRequest, timeout: 10.0), response.ok {
                        Log.debug("[YayaAdapter] Successfully loaded message file: \(fileName)")
                    } else {
                        NSLog("[YayaAdapter] Failed to load message file: \(fileName)")
                    }
                    break // Only load first available message file
                }
            }
        }

        // Then load dictionary files. Prefer structured entries (per-dic encoding) over flat list.
        let structured: [[String: String]] = dicEntries.map { e in
            var dict: [String: String] = ["path": e.path]
            if let enc = e.encoding { dict["encoding"] = enc }
            return dict
        }
        var req = YayaRequest(cmd: "load", ghost_root: physicalRoot, dic: dicEntries.map { $0.path },
                              dic_entries: structured, encoding: encoding,
                              env: ["LANG":"ja_JP.UTF-8"], method: nil, id: nil,
                              headers: ["Charset":"UTF-8"], ref: nil, fncdepth: functionDepthLimit, saveFile: saveFile,
                              hostExecute: true, loadDirectory: ghostRoot.path,
                              persistenceConfig: persistenceConfig)
        currentGhostRoot = ghostRoot

        if let root = saoriRoot {
            guard let physical = UkagakaModuleABI.physicalPath(for: root) else { return false }
            req.saori_root = physical
            req.shell_descriptors = shellFiles
        }
        // 辞書ロードはタイムアウト付きで実行する。
        // ヘルパー側のパース不具合（無限ループ等）でロードが返らなくても、
        // GhostManager の起動バックグラウンドスレッドを永久にブロックさせない。
        // 正常時でも多数辞書のパースに時間がかかるため、余裕のある上限にする。
        let response = exchange(req, timeout: 60.0)
        guard let response = response else {
            NSLog("[YayaAdapter] load() timed out or returned no response; tearing down helper")
            forceTerminate()
            return false
        }
        Log.debug("[YayaAdapter] load() response: ok=\(response.ok), status=\(response.status), error=\(response.error ?? "nil")")
        guard response.ok else {
            NSLog("[YayaAdapter] load() failed: response.ok is false")
            return false
        }

        // Log loaded dictionary files if available
        if let loadedDics = response.loaded_dics, !loadedDics.isEmpty {
            Log.debug("[YayaAdapter] Successfully loaded \(loadedDics.count) dictionary files:")
            for (index, dicPath) in loadedDics.enumerated() {
                // Extract just the filename from the full path for cleaner output
                if let filename = dicPath.components(separatedBy: "/").last {
                    Log.debug("[YayaAdapter]   [\(index + 1)] \(filename)")
                } else {
                    Log.debug("[YayaAdapter]   [\(index + 1)] \(dicPath)")
                }
            }
        }

        isLoaded = true
        // SHIORI 以外（PLUGIN として使う yaya.dll 等）には SHIORI の capability 要求を送らない。
        guard shioriHandshake else { return true }
        guard capability() != nil else {
            NSLog("[YayaAdapter] capability handshake failed; tearing down helper")
            forceTerminate()
            return false
        }
        NSLog("[YayaAdapter] load() succeeded")
        return true
    }

    /// YAYA stores <module>_variable.cfg beside the original module, even with basepath.
    static func saveFilePath(for context: ShioriRuntimeLoadContext) -> String? {
        let master = context.ghostURL.appendingPathComponent("ghost/master", isDirectory: true)
        let module = context.moduleName.replacingOccurrences(of: "\\", with: "/")
        let url = master.appendingPathComponent(module).standardizedFileURL.deletingPathExtension()
        let save = URL(fileURLWithPath: url.path + "_variable.cfg").resolvingSymlinksInPath()
        let package = context.ghostURL.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard save.path.hasPrefix(package) else { return nil }
        return save.path
    }

    @discardableResult
    func load(context: ShioriRuntimeLoadContext) -> Bool {
        saoriManager.discover(under: context.ghostURL)
        let root = context.yayaRoot
        // 内蔵モジュールの `--async` の結果は、このゴーストへイベントで届ける。
        let ghostURL = context.ghostURL
        saoriManager.internalContext = InternalSaoriContext(
            ghostRoot: context.ghostRoot,
            deliverEvent: { name, params in
                EventBridge.shared.notifyCustom(name, params: params, toGhostAt: ghostURL)
            }
        )
        saoriManager.addSearchPath(root.appendingPathComponent(".saori", isDirectory: true))
        saoriManager.addSearchPath(root.appendingPathComponent("saori", isDirectory: true))
        // YAYA の LOADLIB 等には辞書の実行時基準からの相対パスが渡る（例: `saori\foo.dll`）。
        // ゴースト固有の SAORI を baseware 既定の saori/ より先に探す。
        saoriManager.addSearchPath(root, prioritized: true)
        let loaded = loadDictionaries(context)
        if loaded {
            lastLoadContext = context
        }
        return loaded
    }

    /// 変数の保存先は persistence_config（yaya.txt の隣・モジュール名）で決めるため、
    /// 旧来の save_file（`saveFilePath(for:)`）は送らない。
    private func loadDictionaries(_ context: ShioriRuntimeLoadContext) -> Bool {
        load(ghostRoot: context.yayaRoot, dicEntries: context.dictionaryEntries, encoding: context.dictionaryEncoding,
             functionDepthLimit: context.functionDepthLimit,
             persistenceConfig: context.dictionaryConfig.map {
                 .init(file: $0.file, ghost: context.ghostURL, moduleBasename: $0.moduleBasename)
             })
    }

    /// ヘルパープロセスを即座に停止する（タイムアウト時の後始末用）。
    /// unload() と異なり "unload" コマンドを送らない（ハング中のヘルパーには届かないため）。
    private func forceTerminate() {
        isLoaded = false
        guard proc.isRunning else { return }
        proc.terminate()
        usleep(200_000) // 0.2s
        if proc.isRunning {
            #if os(macOS)
            kill(pid_t(proc.processIdentifier), SIGKILL)
            #endif
        }
    }

    private func waitForIOQueueToDrain(timeout: TimeInterval = 2.0) -> Bool {
        let group = DispatchGroup()
        group.enter()
        ioQueue.async { group.leave() }
        return group.wait(timeout: .now() + timeout) == .success
    }

    /// timeout/EOFで破棄したhelperを新しいProcess/Pipe世代で再生成し、直前の辞書を復元する。
    private func recoverIfNeeded() -> Bool {
        if isLoaded, proc.isRunning { return true }
        recoveryLock.lock()
        defer { recoveryLock.unlock() }
        if isLoaded, proc.isRunning { return true }
        guard let context = lastLoadContext else { return false }
        guard waitForIOQueueToDrain() else {
            NSLog("[YayaAdapter] Timed-out I/O generation did not drain; recovery aborted")
            return false
        }
        guard launchHelper() else { return false }
        let restored = loadDictionaries(context)
        if !restored {
            forceTerminate()
        }
        return restored
    }

    /// Send SHIORI request with timeout (default 10 seconds).
    /// Handles SHIORI Resource GET requests by querying ResourceManager first.
    func request(method: String, id: String, headers: [String:String] = [:], refs: [String] = [], timeout: TimeInterval = 10.0) -> YayaResponse? {
        guard recoverIfNeeded() else { return nil }
        // Handle SHIORI Resource GET requests
        if method.uppercased() == "GET", let rm = resourceManager {
            let resourceId = id.lowercased()

            // Known SHIORI resources that should be handled by ResourceManager
            let knownResources = [
                "username", "homeurl", "useorigin1",
                "sakura.defaultleft", "sakura.defaulttop", "sakura.defaultx", "sakura.defaulty",
                "kero.defaultleft", "kero.defaulttop", "kero.defaultx", "kero.defaulty"
            ]

            // Check if this is a char*.default* resource pattern
            let isCharResource = resourceId.hasPrefix("char") &&
                (resourceId.hasSuffix(".defaultleft") || resourceId.hasSuffix(".defaulttop") ||
                 resourceId.hasSuffix(".defaultx") || resourceId.hasSuffix(".defaulty"))

            if knownResources.contains(resourceId) || isCharResource {
                if let value = rm.get(resourceId) {
                    // Return cached resource value
                    return YayaResponse(ok: true, status: 200, headers: ["Charset": "UTF-8"], value: value, error: nil, loaded_dics: nil)
                } else {
                    // Resource not set, fall through to YAYA
                    // (YAYA might have a default value)
                }
            }
        }

        // Normal SHIORI request to YAYA
        let req = YayaRequest(cmd: "request", ghost_root: nil, dic: nil, encoding: nil, env: nil, method: method, id: id, headers: headers, ref: refs)
        return exchange(req, timeout: timeout)
    }

    /// yaya.dll をプラグイン等の SHIORI 以外の形で使うモジュールとして辞書を読み込む。
    /// 設定ファイルは DLL と同名の `.txt`（yaya.dll → yaya.txt）。SAORI はモジュールのフォルダから探す。
    func loadModule(root: URL, configName: String, saoriRoot: URL? = nil,
                    shellFiles: [String: String]? = nil) -> Bool {
        self.saoriRoot = saoriRoot
        self.shellFiles = shellFiles
        let asSaori = isSaoriModule
        saoriManager.addSearchPath(root.appendingPathComponent("saori", isDirectory: true))
        saoriManager.addSearchPath(root, prioritized: true)
        var collector = DicCollector(ghostBoundary: asSaori ? root : nil, containedPaths: asSaori)
        let configURL = root.appendingPathComponent(configName)
        let content = (try? String(contentsOf: configURL, encoding: .utf8))
            ?? (try? String(contentsOf: configURL, encoding: .shiftJIS))
        if let content {
            collectDicEntries(content: content, baseURL: root, sourceName: configName, collector: &collector, visited: [])
        } else {
            guard !asSaori else { return false }
            let contents = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            collector.entries = contents
                .filter { $0.pathExtension.lowercased() == "dic" }
                .map { DicEntry(path: $0.lastPathComponent, encoding: nil, sourceConfig: "(fallback)", sourceLine: 0) }
        }
        if asSaori && collector.entries.isEmpty { return false }
        return load(
            ghostRoot: root,
            dicEntries: collector.entries,
            encoding: collector.globalCharset ?? "auto",
            shioriHandshake: false,
            persistenceConfig: content.map { _ in
                .init(file: configURL, ghost: root, moduleBasename: configURL.deletingPathExtension().lastPathComponent)
            }
        )
    }

    /// 要求文を辞書の `request` へそのまま渡し、戻り値の文字列を返す（PLUGIN/2.0 等）。
    func rawRequest(_ text: String, timeout: TimeInterval = 10.0) -> String? {
        guard recoverIfNeeded() else { return nil }
        guard let response = exchange(YayaRequest(cmd: "raw_request", raw: text), timeout: timeout),
              response.ok else { return nil }
        return response.value
    }

    /// Query adapter capability using SHIORI GET.
    @discardableResult
    func capability() -> YayaResponse? {
        request(method: "GET", id: "capability")
    }

    /// Unload current dictionaries and terminate helper.
    func unload() {
        lastLoadContext = nil
        isLoaded = false
        guard proc.isRunning else {
            saoriManager.unloadAll()
            return
        }
        let req = YayaRequest(cmd: "unload", ghost_root: nil, dic: nil, encoding: nil, env: nil, method: nil, id: nil, headers: nil, ref: nil)
        // Try graceful unload with a short timeout.
        _ = exchange(req, timeout: 1.0)
        if proc.isRunning {
            proc.terminate()
        }
        // Give the helper a moment to exit, then force kill if needed.
        usleep(300_000) // 0.3s
        if proc.isRunning {
            NSLog("[YayaAdapter] Forcing kill of yaya_core (pid=\(proc.processIdentifier))")
            #if os(macOS)
            let pid = proc.processIdentifier
            kill(pid_t(pid), SIGKILL)
            #endif
        }
        saoriManager.unloadAll()
    }

    deinit {
        unload()
        errPipe.fileHandleForReading.readabilityHandler = nil
    }

    /// Bridge helper for yaya_core SAORI request operations.
    func handleSaoriRequest(module: String, request: String, charset: String = "UTF-8",
                            negotiateCharset: Bool = false) -> String? {
        do {
            if negotiateCharset {
                return try saoriManager.requestFromFunctionEx(moduleName: module, requestText: request)
            }
            return try saoriManager.request(moduleName: module, requestText: request, charset: charset)
        } catch {
            NSLog("[YayaAdapter] SAORI request failed: \(error)")
            return nil
        }
    }

    func handlePluginOperation(_ operation: String, params: [String: Any]) -> [String: Any] {
        switch operation {
        case "saori_load":
            guard let module = params["module"] as? String, !module.isEmpty else {
                return ["ok": false, "error": "module parameter required"]
            }
            // 内蔵モジュール（internal_*）は読み込み不要。名前が正しいかだけ確かめる。
            if let internalName = SaoriManager.internalModuleName(module) {
                return InternalSaoriRegistry.shared.module(named: internalName) != nil
                    ? ["ok": true] : ["ok": false, "error": "unknown module"]
            }
            // 互換モジュール（string.dll など）は DLL を読まずに内蔵の機能を用意する。
            if SaoriManager.compatModuleName(module) != nil {
                saoriManager.loadCompatModule(named: module)
                return ["ok": true]
            }
            do {
                _ = try saoriManager.loadModule(named: module)
                return ["ok": true]
            } catch {
                NSLog("[YayaAdapter] SAORI load failed: \(error)")
                return ["ok": false, "error": "\(error)"]
            }

        case "saori_unload":
            guard let module = params["module"] as? String, !module.isEmpty else {
                return ["ok": false, "error": "module parameter required"]
            }
            if SaoriManager.internalModuleName(module) != nil { return ["ok": true] }
            saoriManager.unloadModule(named: module)
            return ["ok": true]

        case "saori_request":
            guard let module = params["module"] as? String, !module.isEmpty else {
                return ["ok": false, "error": "module parameter required"]
            }
            let requestText = (params["request"] as? String) ?? ""
            let charset = (params["charset"] as? String) ?? "UTF-8"
            guard let response = handleSaoriRequest(module: module, request: requestText, charset: charset,
                                                   negotiateCharset: params["negotiateCharset"] as? Bool == true) else {
                return ["ok": false, "error": "saori request failed"]
            }
            // Parse the SAORI response so the helper can use Result/Value0.. directly
            // even when it does not parse raw text itself.
            var parsed: [String: Any] = ["ok": true, "response": response]
            if let saoriResp = try? SaoriProtocol.parseResponse(response) {
                parsed["status"] = saoriResp.statusCode
                if let result = saoriResp.headerValue("Result") { parsed["result"] = result }
                let values = saoriResp.headers.compactMap { key, value -> (Int, String)? in
                    let lowerKey = key.lowercased()
                    guard lowerKey.hasPrefix("value"),
                          let index = Int(lowerKey.dropFirst("value".count)) else {
                        return nil
                    }
                    return (index, value)
                }
                .sorted { $0.0 < $1.0 }
                .map(\.1)
                if !values.isEmpty { parsed["values"] = values }
            }
            return parsed

        case "saori_execute":
            guard let module = params["module"] as? String, !module.isEmpty else {
                return ["ok": false, "error": "module parameter required"]
            }
            let charset = params["charset"] as? String
            let securityLevel = params["securityLevel"] as? String
            let securityOrigin = params["securityOrigin"] as? String
            let arguments = (params["arguments"] as? [String]) ?? []
            do {
                let response = try saoriManager.execute(
                    moduleName: module,
                    arguments: arguments,
                    charset: charset,
                    securityLevel: securityLevel,
                    securityOrigin: securityOrigin
                )
                return ["ok": true, "status": response.statusCode, "response": SaoriProtocol.buildResponse(response)]
            } catch {
                return ["ok": false, "error": "\(error)"]
            }

        default:
            return ["ok": false, "error": "unsupported operation: \(operation)"]
        }
    }
}

/// Build GET request headers following SHIORI/3.0M rules.
func buildGET(id: String, refs: [String]) -> Data {
    var headers = ["ID": id, "Charset": "UTF-8", "Sender": "Ourin"]
    for (i, r) in refs.enumerated() { headers["Reference\(i)"] = r }
    let ordered = headers.keys.sorted().map { "\($0): \(headers[$0]!)\r\n" }.joined()
    return Data((ordered + "\r\n").utf8)
}
