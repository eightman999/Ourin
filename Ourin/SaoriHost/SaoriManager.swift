import Foundation

public final class SaoriManager {
    private let registry: SaoriRegistry
    /// 内蔵モジュール（internal_*）を呼ぶときの、呼び出し元ゴーストの情報。ゴーストを読み込んだときに設定する。
    /// 互換モジュール（string.dll など）にも同じゴーストを伝える。
    var internalContext: InternalSaoriContext = .none {
        didSet { compatHost.configure(ghostRoot: internalContext.ghostRoot, deliverEvent: internalContext.deliverEvent) }
    }
    /// このゴーストが load した互換モジュール（DLL を読まずに差し替えたもの）。
    let compatHost = CompatSaoriHost()
    /// GET Version を済ませたモジュール（同一ローダーには一度だけ送る）。
    private var handshaken: Set<ObjectIdentifier> = []

    public init(registry: SaoriRegistry = SaoriRegistry()) {
        self.registry = registry
    }

    public func addSearchPath(_ path: URL, prioritized: Bool = false) {
        registry.addSearchPath(path, prioritized: prioritized)
    }

    public func discover(under base: URL) {
        registry.discoverSaoriDirectory(under: base)
    }

    func setGhostRoot(_ root: URL) {
        registry.setGhostRoot(root)
    }

    /// `internal_crypto` / `Internal_Crypto.dll` のような名前から、内蔵モジュールの名前を取り出す。内蔵でなければ nil。
    static func internalModuleName(_ name: String) -> String? {
        var base = (name as NSString).lastPathComponent
        if base.lowercased().hasSuffix(".dll") { base = String(base.dropLast(4)) }
        return InternalSaoriRegistry.isInternalName(base) ? base : nil
    }

    /// 互換モジュールの名前なら、その名前（`saori/string.dll` → `string`）。
    static func compatModuleName(_ name: String) -> String? {
        CompatSaoriRegistry.compatName(name)
    }

    /// 互換モジュールを用意する（DLL の load の代わり）。
    func loadCompatModule(named name: String) {
        compatHost.load(module: name)
    }

    @discardableResult
    public func loadModule(named name: String) throws -> SaoriLoader {
        let loader = try registry.loadModule(named: name)
        // A restarted helper is a new session even if the allocator reused
        // the previous loader's address.
        if !loader.versionHandshaken {
            try ensureVersionHandshake(loader: loader)
        }
        return loader
    }

    /// 内蔵モジュールへの要求。DLL 宛ての要求には Module ヘッダが無いので、ここで補う。
    func internalRequest(moduleName: String, requestText: String, charset: String) -> String {
        guard var request = try? SaoriProtocol.parseRequest(requestText) else {
            return SaoriProtocol.buildResponse(InternalSaoriRegistry.errorResponse(.invalidParameter, charset: charset))
        }
        var headers = request.headers
        headers["Module"] = moduleName
        if request.headerValue("Charset") == nil { headers["Charset"] = charset }
        request = SaoriRequest(method: request.method, target: request.target, version: request.version, headers: headers, body: request.body)
        return SaoriProtocol.buildResponse(InternalSaoriRegistry.shared.handle(request: request, context: internalContext))
    }

    public func unloadModule(named name: String) {
        if Self.compatModuleName(name) != nil {
            compatHost.unload(module: name)
            return
        }
        if let loader = registry.loadedModule(named: name) {
            handshaken.remove(ObjectIdentifier(loader))
        }
        registry.unloadModule(named: name)
    }

    public func unloadAll() {
        compatHost.unloadAll()
        handshaken.removeAll()
        registry.unloadAll()
    }

    public func request(moduleName: String, requestText: String, charset: String = "UTF-8") throws -> String {
        // 内蔵モジュールは DLL を読まず、ベースウェア自身が処理する。
        if let internalName = Self.internalModuleName(moduleName) {
            return internalRequest(moduleName: internalName, requestText: requestText, charset: charset)
        }
        // 互換モジュールは、ゴーストの DLL があっても読まずに内蔵の機能で処理する（ファイル名で判定）。
        if Self.compatModuleName(moduleName) != nil {
            return compatHost.handle(module: moduleName, requestText: requestText, charset: charset)
        }
        // REQUESTLIB/execute may be used without a preceding LOADLIB. Use the
        // public load path so the lifecycle/version handshake is guaranteed for
        // every first request, including direct SAORI calls from SHIORI code.
        let loader = try loadModule(named: moduleName)
        return try loader.send(requestText, charset: charset)
    }

    /// FUNCTIONEX generates this header in the VM. Limit the change to that
    /// exact prefix so argument lines and arbitrary REQUESTLIB data stay intact.
    func requestFromFunctionEx(moduleName: String, requestText: String) throws -> String {
        if Self.internalModuleName(moduleName) != nil || Self.compatModuleName(moduleName) != nil {
            return try request(moduleName: moduleName, requestText: requestText)
        }
        let loader = try loadModule(named: moduleName)
        let prefix = "EXECUTE SAORI/1.0\r\nCharset: UTF-8\r\n"
        guard let charset = loader.negotiatedCharset, requestText.hasPrefix(prefix) else {
            return try loader.send(requestText)
        }
        let wire = "EXECUTE SAORI/1.0\r\nCharset: \(charset)\r\n" + requestText.dropFirst(prefix.count)
        return try loader.send(wire, charset: charset)
    }

    public func execute(
        moduleName: String,
        arguments: [String],
        charset: String? = nil,
        securityLevel: String? = nil,
        securityOrigin: String? = nil
    ) throws -> SaoriResponse {
        let builtIn = Self.internalModuleName(moduleName) != nil || Self.compatModuleName(moduleName) != nil
        let loader = builtIn ? nil : try loadModule(named: moduleName)
        let charset = charset ?? loader?.negotiatedCharset ?? "UTF-8"
        var headers: [String: String] = ["Charset": charset, "Sender": "Ourin"]
        for (idx, value) in arguments.enumerated() {
            headers["Argument\(idx)"] = value
        }
        if let securityLevel, !securityLevel.isEmpty {
            headers["SecurityLevel"] = securityLevel
        }
        if let securityOrigin, !securityOrigin.isEmpty {
            headers["SecurityOrigin"] = securityOrigin
        }
        let request = SaoriRequest(method: "EXECUTE", target: nil, version: "SAORI/1.0", headers: headers, body: nil)
        let wire = SaoriProtocol.buildRequest(request)
        let responseText = try loader?.send(wire, charset: charset)
            ?? self.request(moduleName: moduleName, requestText: wire, charset: charset)
        return try SaoriProtocol.parseResponse(responseText)
    }

    /// Bridge target for yaya_core pluginOperation.
    public func handlePluginOperation(_ operation: String, params: [String: Any]) -> [String: Any] {
        switch operation {
        case "saori_load":
            guard let module = params["module"] as? String else {
                return ["ok": false, "error": "module parameter required"]
            }
            // 内蔵モジュールは読み込み不要（名前を確かめるだけ）。
            if let internalName = Self.internalModuleName(module) {
                return InternalSaoriRegistry.shared.module(named: internalName) != nil
                    ? ["ok": true] : ["ok": false, "error": "unknown module"]
            }
            if Self.compatModuleName(module) != nil {
                loadCompatModule(named: module)
                return ["ok": true]
            }
            do {
                _ = try loadModule(named: module)
                return ["ok": true]
            } catch {
                return ["ok": false, "error": "\(error)"]
            }

        case "saori_unload":
            guard let module = params["module"] as? String else {
                return ["ok": false, "error": "module parameter required"]
            }
            if Self.internalModuleName(module) != nil { return ["ok": true] }
            unloadModule(named: module)
            return ["ok": true]

        case "saori_request":
            guard let module = params["module"] as? String else {
                return ["ok": false, "error": "module parameter required"]
            }
            let charset = (params["charset"] as? String) ?? "UTF-8"
            let text = (params["request"] as? String) ?? ""
            do {
                let response = try params["negotiateCharset"] as? Bool == true
                    ? requestFromFunctionEx(moduleName: module, requestText: text)
                    : request(moduleName: module, requestText: text, charset: charset)
                return ["ok": true, "response": response]
            } catch {
                return ["ok": false, "error": "\(error)"]
            }

        case "saori_execute":
            guard let module = params["module"] as? String else {
                return ["ok": false, "error": "module parameter required"]
            }
            let charset = params["charset"] as? String
            let securityLevel = params["securityLevel"] as? String
            let securityOrigin = params["securityOrigin"] as? String
            let arguments = (params["arguments"] as? [String]) ?? []
            do {
                let response = try execute(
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

    private func ensureVersionHandshake(loader: SaoriLoader) throws {
        let request = SaoriRequest(
            method: "GET",
            target: "Version",
            version: "SAORI/1.0",
            headers: ["Charset": "UTF-8", "Sender": "Ourin"],
            body: nil
        )
        let wire = SaoriProtocol.buildRequest(request)
        let responseText = try loader.send(wire, charset: "UTF-8")
        let response = try SaoriProtocol.parseResponse(responseText)
        guard response.statusCode == 200 || response.statusCode == 204 else {
            throw NSError(
                domain: "SaoriManager",
                code: response.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "SAORI GET Version failed: \(response.statusCode) \(response.statusMessage)"]
            )
        }
        loader.didReceiveVersion(response)
    }
}
