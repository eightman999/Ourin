import Foundation

/// SHIORIモジュール名からOurin内のランタイム種別を決める。
struct ShioriRuntimeFactory {
    /// 通常起動と再ロードで共有する、唯一のSHIORIモジュール選択規則。
    /// descript.txtを読めない旧ゴーストだけは従来互換でYAYAへフォールバックする。
    static func moduleName(for configuration: GhostConfiguration?) -> String {
        nativeOverride(for: configuration) ?? configuration?.shiori ?? "yaya.dll"
    }

    static func nativeOverride(for configuration: GhostConfiguration?) -> String? {
        guard let nativeModule = configuration?.shioriMacOS?.trimmingCharacters(in: .whitespacesAndNewlines),
              !nativeModule.isEmpty else { return nil }
        return nativeModule
    }

    static func kind(for moduleName: String) -> ShioriRuntimeKind {
        let rawName = URL(fileURLWithPath: moduleName.replacingOccurrences(of: "\\", with: "/")).deletingPathExtension().lastPathComponent.lowercased()
        let name = rawName.hasPrefix("lib") ? String(rawName.dropFirst(3)) : rawName
        switch name {
        case "yaya", "yaya_core":
            return .yaya
        case "satori", "satoriya", "satori_core":
            return .satori
        case "shiolink", "shiolink_core":
            return .shiolink
        case "rishu_proxy":
            return .rishu
        default:
            return .native
        }
    }

    /// モジュール名に対応するランタイムを生成する。実ロードは共通のload(context:)で行う。
    static func makeRuntime(for moduleName: String) -> GhostShioriRuntime? {
        switch kind(for: moduleName) {
        case .yaya:
            return YayaAdapter()
        case .satori:
            return SatoriAdapter()
        case .shiolink:
            return ShiolinkAdapter()
        case .rishu:
            return RishuProxyAdapter()
        case .native:
            return NativeShioriRuntime()
        case .windowsDLL:
            // A filename alone never grants permission to launch a PE.
            return nil
        }
    }

    private static func makeDefaultRuntime(context: ShioriRuntimeLoadContext) -> GhostShioriRuntime? {
        if kind(for: context.moduleName) == .native, context.dictionaryBase != nil,
           BundledShioriEngine.recognize(moduleName: context.moduleName, ghostRoot: context.ghostRoot) == nil {
            return YayaAdapter()
        }
        return makeRuntime(for: context.moduleName)
    }

    static func makeRuntime(context: ShioriRuntimeLoadContext) -> GhostShioriRuntime? {
        if context.nativeModuleOverride { return NativeShioriRuntime() }
        // Explicit per-ghost port selection preserves the original Windows descriptor.
        if let directory = ShioriEnginePlugins.dictionaryDirectory(for: context),
           UkagakaModuleABI.resolveCaseInsensitive("SHIOLINK.ourin.ini", in: directory) != nil {
            if let configuration = try? ShiolinkConfiguration.loadExplicit(context: context) {
                if let selected = configuration.moduleOverride {
                    if selected.caseInsensitiveCompare(URL(fileURLWithPath: context.moduleName
                        .replacingOccurrences(of: "\\", with: "/")).lastPathComponent) == .orderedSame {
                        return ShiolinkAdapter()
                    }
                    // A port for a different DLL must not change this module's normal route.
                    return makeDefaultRuntime(context: context)
                }
                if kind(for: context.moduleName) == .shiolink { return ShiolinkAdapter() }
            }
            // Native modules keep their existing lookup path. Built-in engines must
            // not hide an invalid explicit transport by running a different VM.
            return kind(for: context.moduleName) == .native ? NativeShioriRuntime() : nil
        }
        if ShioriEnginePlugins.ghostProvidedNativeModule(context: context) != nil {
            return NativeShioriRuntime()
        }
        switch ShioriEnginePlugins.resolution(context: context) {
        case .selected(let engine):
            if engine.descriptor.kind == "native" { return NativeShioriRuntime() }
            return ShiolinkAdapter()
        case .unavailableSelection, .ambiguous:
            return nil
        case .noMatch:
            if let configuration = WindowsDLLConfiguration.current {
                // A known engine (including a renamed YAYA) keeps its normal route
                // unless the launcher explicitly prefers this exact Windows DLL.
                let known = kind(for: context.moduleName) != .native || context.dictionaryBase != nil
                    || BundledShioriEngine.resolveModuleURL(moduleName: context.moduleName,
                        ghostURL: context.ghostURL, ghostRoot: context.ghostRoot) != nil
                if let module = configuration.resolve(context.moduleName, in: context.ghostRoot,
                                                       role: .shiori, onlyIfPreferred: known) {
                    return WindowsShioriRuntime(module: module)
                }
            }
            return makeDefaultRuntime(context: context)
        }
    }

    /// 移行期間中の既存呼び出し互換。新規コードはmakeRuntime(for:)を使う。
    static func makeProcessRuntime(for moduleName: String) -> GhostShioriRuntime? {
        makeRuntime(for: moduleName)
    }
}

/// Bundle/Dylib/XPC SHIORIを共通ランタイム境界へ接続する。
final class NativeShioriRuntime: GhostShioriRuntime {
    typealias LoaderFactory = (_ context: ShioriRuntimeLoadContext) -> ShioriRequesting?

    let kind: ShioriRuntimeKind = .native
    private(set) var isLoaded = false
    var resourceManager: ResourceManager?

    private let loaderFactory: LoaderFactory
    private var loader: ShioriRequesting?
    private var communication = ShioriCommunicationOptions()

    init(loaderFactory: @escaping LoaderFactory = { context in
        if context.nativeModuleOverride {
            let path = context.moduleName.replacingOccurrences(of: "\\", with: "/")
            guard !path.hasPrefix("/"), !path.contains(":") else { return nil }
            let relative = path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            let root = context.ghostRoot.resolvingSymlinksInPath().standardizedFileURL
            let rootComponents = root.pathComponents
            let ghostComponents = context.ghostURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard rootComponents.starts(with: ghostComponents),
                  (try? ShioriEnginePlugins.containedURL(relative, in: root)) != nil,
                  let moduleURL = UkagakaModuleABI.resolveCaseInsensitive(relative, in: root),
                  moduleURL.resolvingSymlinksInPath().pathComponents.starts(with: rootComponents),
                  let executable = UkagakaModuleABI.executableURL(forModuleAt: moduleURL),
                  executable.resolvingSymlinksInPath().pathComponents.starts(with: rootComponents) else {
                return nil
            }
            return ShioriLoader(moduleURL: moduleURL, communication: context.communication,
                                loadDirectory: moduleURL.deletingLastPathComponent())
        }
        let loadDirectory = ShioriEnginePlugins.dictionaryDirectory(for: context) ?? context.ghostRoot
            .appendingPathComponent(context.moduleName.replacingOccurrences(of: "\\", with: "/"))
            .deletingLastPathComponent()
        if let moduleURL = ShioriEnginePlugins.ghostProvidedNativeModule(context: context) {
            return ShioriLoader(moduleURL: moduleURL, communication: context.communication, loadDirectory: loadDirectory)
        }
        if let moduleURL = ShioriEnginePlugins.nativeModule(context: context) {
            return ShioriLoader(moduleURL: moduleURL, communication: context.communication, loadDirectory: loadDirectory)
        }
        if let moduleURL = BundledShioriEngine.resolveModuleURL(
            moduleName: context.moduleName, ghostURL: context.ghostURL, ghostRoot: context.ghostRoot
        ) {
            return ShioriLoader(moduleURL: moduleURL, communication: context.communication, loadDirectory: loadDirectory)
        }
        return ShioriLoader(module: context.moduleName, base: context.ghostURL,
                            communication: context.communication, loadDirectory: loadDirectory)
    }) {
        self.loaderFactory = loaderFactory
    }

    @discardableResult
    func load(context: ShioriRuntimeLoadContext) -> Bool {
        unload()
        var options = context.communication
        if !context.nativeModuleOverride, options.encoding == nil, options.forceEncoding == nil,
           let plugin = ShioriEnginePlugins.matching(context: context), plugin.descriptor.kind == "native",
           let charset = plugin.descriptor.charset {
            options.encoding = charset
        }
        let effectiveContext = ShioriRuntimeLoadContext(
            ghostURL: context.ghostURL, ghostRoot: context.ghostRoot, moduleName: context.moduleName,
            nativeModuleOverride: context.nativeModuleOverride,
            dictionaryBase: context.dictionaryBase,
            dictionaryConfig: context.dictionaryConfig,
            dictionaryEntries: context.dictionaryEntries, dictionaryEncoding: context.dictionaryEncoding,
            communication: options)
        guard let loaded = loaderFactory(effectiveContext) else {
            NSLog("[NativeShioriRuntime] Failed to load %@", context.moduleName)
            return false
        }
        loader = loaded
        communication = options
        isLoaded = true
        return true
    }

    func request(
        method: String,
        id: String,
        headers: [String: String],
        refs: [String],
        timeout: TimeInterval
    ) -> ShioriRuntimeResponse? {
        _ = timeout // 直接ロード型は同期ABI。隔離型XPCの期限はXpcBackendが管理する。
        guard isLoaded, let loader else { return nil }
        let request = ShioriWireCodec.makeRequest(
            method: method,
            id: id,
            headers: headers,
            refs: refs,
            protocolVersion: communication.version ?? "SHIORI/3.0",
            charset: communication.outboundCharset
        )
        guard let response = loader.request(request) else { return nil }
        return ShioriWireCodec.parseResponse(response)
    }

    func unload() {
        loader?.unload()
        loader = nil
        isLoaded = false
    }
}
