import Foundation

/// satori_core helperへ送るJSON Lines要求。
/// YAYAと同じSHIORI境界を採用し、ベースウェア側の配送経路を共用する。
private struct SatoriRequest: Codable {
    let cmd: String
    let ghost_root: String?
    let dic: [String]?
    let method: String?
    let id: String?
    let headers: [String: String]?
    let ref: [String]?
    let protocol_version: String?
    let escape_unknown: Bool?
    let saori_paths: [String]?
    let allow_fill_desktop: Bool?

    init(cmd: String, ghostRoot: String? = nil, dic: [String]? = nil,
         method: String? = nil, id: String? = nil,
         headers: [String: String]? = nil, refs: [String]? = nil,
         protocolVersion: String? = nil, escapeUnknown: Bool? = nil,
         saoriPaths: [String]? = nil, allowFillDesktop: Bool? = nil) {
        self.cmd = cmd
        self.ghost_root = ghostRoot
        self.dic = dic
        self.method = method
        self.id = id
        self.headers = headers
        self.ref = refs
        self.protocol_version = protocolVersion
        self.escape_unknown = escapeUnknown
        self.saori_paths = saoriPaths
        self.allow_fill_desktop = allowFillDesktop
    }
}

private struct SatoriReply: Decodable {
    let response: ShioriRuntimeResponse
    let fillDesktop: FillDesktopAction?

    private enum CodingKeys: String, CodingKey { case fillDesktop = "fill_desktop" }

    init(from decoder: any Decoder) throws {
        response = try ShioriRuntimeResponse(from: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let effect = try fields.decodeIfPresent([UInt8].self, forKey: .fillDesktop)
        fillDesktop = effect.flatMap(FillDesktopAction.init(wireValue:))
    }
}

/// 里々ランタイムとのJSON Lines IPCアダプタ。
///
/// 辞書の解釈は `satori_core` に閉じ込め、Swift側はSHIORI要求と応答だけを扱う。
/// これにより、将来の里々エンジン更新でGhostManagerやSSTP経路を変更せずに済む。
final class SatoriAdapter: GhostShioriRuntime {
    let kind: ShioriRuntimeKind = .satori
    private(set) var isLoaded = false
    var resourceManager: ResourceManager?

    private var process = Process()
    private var inputPipe = Pipe()
    private var outputPipe = Pipe()
    private var errorPipe = Pipe()
    private let ioQueue = DispatchQueue(label: "satori.adapter.io")
    private let recoveryLock = NSLock()
    private let executableURL: URL
    private let fillDesktop: FillDesktopPresentation
    private var lastLoadContext: ShioriRuntimeLoadContext?
    /// 最初のロードで helper に渡した SAORI 探索パス。helper 再起動時に同じ値を渡し直す。
    private var lastSaoriPaths: [URL] = []
    private var communication = ShioriCommunicationOptions()

    convenience init?() {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "satori_core") else {
            NSLog("[SatoriAdapter] Could not locate satori_core executable in bundle")
            return nil
        }
        self.init(executableURL: executable)
    }

    init?(executableURL: URL, fillDesktopEffect: ((FillDesktopAction) -> Void)? = nil) {
        self.executableURL = executableURL
        self.fillDesktop = FillDesktopPresentation(testEffect: fillDesktopEffect)
        guard launchHelper() else { return nil }
    }

    @discardableResult
    private func launchHelper() -> Bool {
        stopStandardErrorMonitoring()
        process = Process()
        inputPipe = Pipe()
        outputPipe = Pipe()
        errorPipe = Pipe()
        process.executableURL = executableURL
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        Self.monitorStandardError(errorPipe.fileHandleForReading)

        do {
            try process.run()
            return true
        } catch {
            stopStandardErrorMonitoring()
            NSLog("[SatoriAdapter] Failed to launch satori_core: %@", error.localizedDescription)
            return false
        }
    }

    /// EOF remains readable until the dispatch source is cancelled. Leaving the
    /// handler installed spins a CPU core for every helper that has exited.
    static func monitorStandardError(_ handle: FileHandle) {
        handle.readabilityHandler = { handle in
            do {
                guard let data = try handle.read(upToCount: 65_536), !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                if Log.verbose, let text = String(data: data, encoding: .utf8), !text.isEmpty {
                    NSLog("[satori_core stderr] %@", text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            } catch {
                handle.readabilityHandler = nil
            }
        }
    }

    private func stopStandardErrorMonitoring() {
        let handle = errorPipe.fileHandleForReading
        handle.readabilityHandler = nil
        try? handle.close()
    }

    @discardableResult
    func load(
        ghostRoot: URL,
        dicEntries: [String],
        communication: ShioriCommunicationOptions = .init(),
        saoriPaths: [URL] = []
    ) -> Bool {
        if isLoaded { fillDesktop.remove() }
        isLoaded = false
        guard process.isRunning else { return false }
        let request = SatoriRequest(
            cmd: "load",
            ghostRoot: UkagakaModuleABI.physicalPath(for: ghostRoot) ?? ghostRoot.path,
            dic: dicEntries,
            protocolVersion: communication.version ?? "SHIORI/3.0",
            escapeUnknown: communication.escapeUnknown,
            saoriPaths: saoriPaths.map { UkagakaModuleABI.physicalPath(for: $0) ?? $0.path }
        )
        isLoaded = exchange(request, timeout: 10)?.ok == true
        if isLoaded {
            self.communication = communication
        }
        return isLoaded
    }

    @discardableResult
    func load(context: ShioriRuntimeLoadContext) -> Bool {
        let registry = SaoriRegistry()
        registry.discoverSaoriDirectory(under: context.ghostURL)
        registry.addSearchPath(context.ghostRoot.appendingPathComponent(".saori", isDirectory: true))
        registry.addSearchPath(context.ghostRoot.appendingPathComponent("saori", isDirectory: true))
        let existingPaths = registry.searchPaths.filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        let loaded = load(
            ghostRoot: context.ghostRoot,
            dicEntries: context.dictionaryEntries.map { $0.path },
            communication: context.communication,
            saoriPaths: existingPaths
        )
        if loaded {
            lastLoadContext = context
            lastSaoriPaths = existingPaths
        }
        return loaded
    }

    func request(method: String, id: String, headers: [String: String], refs: [String], timeout: TimeInterval) -> ShioriRuntimeResponse? {
        guard recoverIfNeeded() else { return nil }
        let securityLevels = headers.filter {
            $0.key.caseInsensitiveCompare("SecurityLevel") == .orderedSame
        }.values
        let allowFillDesktop = !securityLevels.isEmpty && securityLevels.allSatisfy {
            $0.caseInsensitiveCompare("local") == .orderedSame
        }
        let request = SatoriRequest(cmd: "request", method: method, id: id, headers: headers,
                                    refs: refs, allowFillDesktop: allowFillDesktop)
        guard let response = exchange(request, timeout: timeout) else { return nil }
        guard communication.escapeUnknown else { return response }
        return ShioriRuntimeResponse(
            ok: response.ok,
            status: response.status,
            headers: response.headers?.mapValues(EncodingAdapter.restoreEscapedUnicode),
            value: response.value.map(EncodingAdapter.restoreEscapedUnicode),
            error: response.error.map(EncodingAdapter.restoreEscapedUnicode),
            loaded_dics: response.loaded_dics
        )
    }

    func unload() {
        fillDesktop.remove()
        lastLoadContext = nil
        lastSaoriPaths = []
        isLoaded = false
        if process.isRunning {
            _ = exchange(SatoriRequest(cmd: "unload"), timeout: 3)
        }
        if process.isRunning {
            process.terminate()
            for _ in 0..<30 where process.isRunning {
                usleep(10_000)
            }
            if process.isRunning {
                #if os(macOS)
                kill(pid_t(process.processIdentifier), SIGKILL)
                #endif
            }
        }
        stopStandardErrorMonitoring()
        try? inputPipe.fileHandleForWriting.close()
        try? outputPipe.fileHandleForReading.close()
    }

    deinit {
        unload()
    }

    private func send(_ request: SatoriRequest) throws {
        let data = try JSONEncoder().encode(request)
        inputPipe.fileHandleForWriting.write(data)
        inputPipe.fileHandleForWriting.write(Data([0x0a]))
    }

    private func readLine() throws -> Data? {
        var data = Data()
        while true {
            let byte = outputPipe.fileHandleForReading.readData(ofLength: 1)
            if byte.isEmpty { return data.isEmpty ? nil : data }
            if byte == Data([0x0a]) { return data }
            data.append(byte)
        }
    }

    private func exchange(_ request: SatoriRequest, timeout: TimeInterval) -> ShioriRuntimeResponse? {
        let group = DispatchGroup()
        var result: SatoriReply?
        group.enter()
        ioQueue.async {
            defer { group.leave() }
            do {
                try self.send(request)
                guard let line = try self.readLine() else { return }
                result = try JSONDecoder().decode(SatoriReply.self, from: line)
            } catch {
                NSLog("[SatoriAdapter] IPC failed: %@", error.localizedDescription)
            }
        }
        guard group.wait(timeout: .now() + timeout) == .success else {
            NSLog("[SatoriAdapter] IPC timed out for %@ %@", request.method ?? request.cmd, request.id ?? "")
            forceTerminate()
            return nil
        }
        if result == nil {
            forceTerminate()
        }
        if request.allow_fill_desktop == true, let action = result?.fillDesktop {
            fillDesktop.apply(action)
        }
        return result?.response
    }

    private func forceTerminate() {
        fillDesktop.remove()
        isLoaded = false
        stopStandardErrorMonitoring()
        guard process.isRunning else { return }
        process.terminate()
        usleep(200_000)
        if process.isRunning {
            #if os(macOS)
            kill(pid_t(process.processIdentifier), SIGKILL)
            #endif
        }
    }

    private func waitForIOQueueToDrain(timeout: TimeInterval = 2.0) -> Bool {
        let group = DispatchGroup()
        group.enter()
        ioQueue.async { group.leave() }
        return group.wait(timeout: .now() + timeout) == .success
    }

    private func recoverIfNeeded() -> Bool {
        if isLoaded, process.isRunning { return true }
        recoveryLock.lock()
        defer { recoveryLock.unlock() }
        if isLoaded, process.isRunning { return true }
        guard let context = lastLoadContext else { return false }
        guard waitForIOQueueToDrain() else {
            NSLog("[SatoriAdapter] Timed-out I/O generation did not drain; recovery aborted")
            return false
        }
        guard launchHelper() else { return false }
        let restored = load(
            ghostRoot: context.ghostRoot,
            dicEntries: context.dictionaryEntries.map { $0.path },
            communication: context.communication,
            saoriPaths: lastSaoriPaths
        )
        if !restored {
            forceTerminate()
        }
        return restored
    }
}
