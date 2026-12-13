import Foundation

public struct PluginMenuDefinition: Equatable {
    public let itemID: String
    public let messageKey: String
    public let fallbackTitle: String?

    public init(itemID: String, messageKey: String, fallbackTitle: String? = nil) {
        self.itemID = itemID
        self.messageKey = messageKey
        self.fallbackTitle = fallbackTitle
    }
}

public struct PluginMenuEntry: Equatable {
    public static let actionPrefix = "plugin_menu:"

    public let pluginID: String
    public let pluginName: String
    public let compatibilityPath: String
    public let executablePath: String
    public let packagePath: String?
    public let itemID: String
    public let title: String
    public let canDispatchRequests: Bool

    public var actionIdentifier: String {
        "\(Self.actionPrefix)\(Self.encodeActionComponent(pluginID)):\(Self.encodeActionComponent(itemID))"
    }

    public static func parseActionIdentifier(_ action: String) -> (pluginID: String, itemID: String)? {
        guard action.hasPrefix(actionPrefix) else { return nil }
        let raw = String(action.dropFirst(actionPrefix.count))
        let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let pluginID = String(parts[0]).removingPercentEncoding,
              let itemID = String(parts[1]).removingPercentEncoding,
              !pluginID.isEmpty,
              !itemID.isEmpty else { return nil }
        return (pluginID, itemID)
    }

    private static func encodeActionComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// Parsed metadata from descript.txt
public struct PluginMeta {
    public let name: String
    public let id: String
    public let filename: String
    public let charset: String?
    public let secondChangeInterval: Int?
    public let otherGhostTalk: Bool?
    public let otherGhostTalkTiming: PluginOtherGhostTalkTiming?

    func receivesOtherGhostTalk(at phase: PluginOtherGhostTalkTiming) -> Bool {
        otherGhostTalk == true && (otherGhostTalkTiming ?? .after) == phase
    }

    public let craftman: String?
    public let craftmanURL: String?
    public let isNative: Bool
    public let installType: String?
    public let installDirectory: String?
    public let localizedMessages: [String: [String: String]]
    public let menuDefinitions: [PluginMenuDefinition]

    /// descript.txt の `filename` 由来の互換パス（元 DLL パス）。
    /// `pluginlist.index(n).path` はこれを返す（従来互換）。
    public let compatibilityPath: String
    /// 実ロード対象。native `.plugin` / `.bundle` のパス。legacy の場合は compatibilityPath と同一。
    public let executablePath: String
    /// install.txt 付き package directory のパス（無い場合は nil）。
    public let packagePath: String?
    /// descript.txt `othersurfacechange`（SSP 本体のキー）。他ゴーストのサーフェス変更を OnOtherSurfaceChange で受け取る。
    public var otherSurfaceChange: Bool = false
    var packageIdentity: UkagakaPackageIdentity?
    public var uuid: String? { packageIdentity?.uuid }
    public var uuidBase: String? { packageIdentity?.uuidBase }
    weak var windowsHost: WindowsDLL?
    public var isWindowsDLL: Bool { windowsHost?.isLoaded == true }
    public var canDispatchRequests: Bool { isNative || isWindowsDLL }

    /// 従来の `path`。`compatibilityPath` の alias。
    public var path: String { compatibilityPath }

    func matchesPath(_ identifier: String) -> Bool {
        UkagakaPackageIdentity.samePath(compatibilityPath, identifier) ||
            UkagakaPackageIdentity.samePath(executablePath, identifier) ||
            UkagakaPackageIdentity.samePath(packagePath, identifier)
    }

    public func message(for key: String, language: String? = nil) -> String? {
        if let language {
            let normalized = PluginRegistry.normalizedMessageLanguage(language)
            if let value = localizedMessages[normalized]?[key] {
                return value
            }
        }

        for preferred in Locale.preferredLanguages {
            let normalized = PluginRegistry.normalizedMessageLanguage(preferred)
            if let value = localizedMessages[normalized]?[key] {
                return value
            }
        }

        return localizedMessages["japanese"]?[key]
            ?? localizedMessages["english"]?[key]
            ?? localizedMessages.values.lazy.compactMap { $0[key] }.first
    }

    public func menuTitle(for definition: PluginMenuDefinition, language: String? = nil) -> String {
        message(for: definition.messageKey, language: language)
            ?? definition.fallbackTitle
            ?? message(for: "menu.title", language: language)
            ?? name
    }
}

/// macOS ホスト上で plugin metadata を SSP 互換名と実行実体の両面から見るためのビュー。
///
/// `path` / `compatibilityPath` は descript.txt の `filename` から得られる互換パスを指す。
/// 未許可・ロード失敗の Windows DLL は metadata-only、実行中のものは windowsDLL。
public struct PluginCompatibilityEntry: Equatable {
    public enum ExecutionState: String {
        case native
        case windowsDLL
        case metadataOnly
    }

    public let name: String
    public let id: String
    public let filename: String
    public let charset: String
    public let craftman: String?
    public let craftmanURL: String?
    public let native: Bool
    public let executionState: ExecutionState
    public let canDispatchRequests: Bool
    public let compatibilityPath: String
    public let executablePath: String
    public let packagePath: String?
    public let installType: String?
    public let installDirectory: String?
    public let localizedMessages: [String: [String: String]]
    public let localizedMessageLanguages: [String]
    let packageIdentity: UkagakaPackageIdentity?
    public var uuid: String? { packageIdentity?.uuid }
    public var uuidBase: String? { packageIdentity?.uuidBase }

    public var path: String {
        compatibilityPath
    }
}

public extension PluginMeta {
    var compatibilityEntry: PluginCompatibilityEntry {
        PluginCompatibilityEntry(
            name: name,
            id: id,
            filename: filename,
            charset: charset ?? "UTF-8",
            craftman: craftman,
            craftmanURL: craftmanURL,
            native: isNative,
            executionState: isNative ? .native : (isWindowsDLL ? .windowsDLL : .metadataOnly),
            canDispatchRequests: canDispatchRequests,
            compatibilityPath: compatibilityPath,
            executablePath: windowsHost?.url.path ?? executablePath,
            packagePath: packagePath,
            installType: installType,
            installDirectory: installDirectory,
            localizedMessages: localizedMessages,
            localizedMessageLanguages: localizedMessages.keys.sorted(),
            packageIdentity: packageIdentity
        )
    }
}

public enum PluginOtherGhostTalkTiming: String {
    case before
    case after
}

public struct LegacyPluginRecord {
    public let meta: PluginMeta
    public let directoryURL: URL
    /// install.txt 付き package directory の URL（無い場合は nil）。
    public let packageURL: URL?

    init(meta: PluginMeta, directoryURL: URL, packageURL: URL? = nil) {
        self.meta = meta
        self.directoryURL = directoryURL
        self.packageURL = packageURL
    }
}

/// Registry for discovering and managing plugins
public final class PluginRegistry {
    public private(set) var plugins: [Plugin] = []
    public private(set) var metas: [Plugin: PluginMeta] = [:]
    public private(set) var legacyMetas: [LegacyPluginRecord] = []

    public var allMetas: [PluginMeta] {
        metas.values.map { $0 } + legacyMetas.map { $0.meta }
    }

    /// UI・property・診断向けの互換ビュー。
    ///
    /// ネイティブ・Windows 実行中・情報のみの区別を保つ。
    public var compatibilityEntries: [PluginCompatibilityEntry] {
        allMetas
            .map(\.compatibilityEntry)
            .sorted {
                let lhsName = $0.name.localizedStandardCompare($1.name)
                if lhsName != .orderedSame { return lhsName == .orderedAscending }
                let lhsID = $0.id.localizedStandardCompare($1.id)
                if lhsID != .orderedSame { return lhsID == .orderedAscending }
                return $0.compatibilityPath.localizedStandardCompare($1.compatibilityPath) == .orderedAscending
            }
    }

    /// Resolve on each delivery, including timer ticks. UUIDs are case-sensitive
    /// and only participate after the existing ID/name/path lookup.
    func resolveTargets(spec: String) -> [Plugin] {
        let token = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return [] }
        if token.caseInsensitiveCompare("random") == .orderedSame {
            return plugins.randomElement().map { [$0] } ?? []
        }
        if token.caseInsensitiveCompare("lastinstalled") == .orderedSame {
            guard let latest = NarRegistry.shared.lastInstalled("plugin"),
                  let loaded = plugins.first(where: { metas[$0]?.matchesPath(latest.path) == true }) else { return [] }
            return [loaded]
        }
        func matches(_ meta: PluginMeta) -> Bool {
            meta.id.caseInsensitiveCompare(token) == .orderedSame
                || meta.name.caseInsensitiveCompare(token) == .orderedSame
                || meta.filename.caseInsensitiveCompare(token) == .orderedSame
                || meta.matchesPath(token)
        }
        let direct = plugins.filter { plugin in
            if let meta = metas[plugin] { return matches(meta) }
            return plugin.url.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(token) == .orderedSame
        }
        guard direct.isEmpty, UkagakaPackageIdentity.isUUID(token),
              !legacyMetas.contains(where: { matches($0.meta) }) else { return direct }
        // A shared UUID is not a broadcast. Use pluginlist order, independent
        // of dictionary iteration order during discovery.
        guard let entry = compatibilityEntries.first(where: { $0.uuid == token && $0.canDispatchRequests }),
              let target = plugins.first(where: { metas[$0]?.id == entry.id }) else { return [] }
        return [target]
    }

    public func pluginMenuEntries(language: String? = nil) -> [PluginMenuEntry] {
        allMetas.flatMap { meta in
            meta.menuDefinitions.map { definition in
                PluginMenuEntry(
                    pluginID: meta.id,
                    pluginName: meta.name,
                    compatibilityPath: meta.compatibilityPath,
                    executablePath: meta.executablePath,
                    packagePath: meta.packagePath,
                    itemID: definition.itemID,
                    title: meta.menuTitle(for: definition, language: language),
                    canDispatchRequests: meta.canDispatchRequests
                )
            }
        }
        .sorted {
            let lhsTitle = $0.title.localizedStandardCompare($1.title)
            if lhsTitle != .orderedSame { return lhsTitle == .orderedAscending }
            let lhsPlugin = $0.pluginName.localizedStandardCompare($1.pluginName)
            if lhsPlugin != .orderedSame { return lhsPlugin == .orderedAscending }
            return $0.itemID.localizedStandardCompare($1.itemID) == .orderedAscending
        }
    }

    public func pluginMenuEntry(forActionIdentifier action: String, language: String? = nil) -> PluginMenuEntry? {
        guard let parsed = PluginMenuEntry.parseActionIdentifier(action) else { return nil }
        return pluginMenuEntries(language: language).first {
            $0.pluginID == parsed.pluginID && $0.itemID == parsed.itemID
        }
    }

    /// 現在ロード済みの plugin ID の集合（重複抑止用）。
    private var loadedIDs: Set<String> = []

    public init() {}

    /// Discover plugin bundles and load them.
    ///
    /// 優先順位（同一 ID が複数ある場合は高いものを採用）:
    /// 1. install.txt 付き package directory 内の native `.plugin`
    /// 2. 直置き native `.plugin`
    /// 3. Explicitly approved Windows module
    /// 4. legacy metadata-only directory
    public func discoverAndLoad() {
        discoverAndLoad(in: Self.searchPaths())
    }

    /// Use the same resolution and approval checks for isolated package trees
    /// without loading plugins installed in the user's Application Support.
    func discoverAndLoad(in directories: [URL]) {
        unloadAll()
        // 全検索パスから候補を収集し、ID ごとに優先順位の高いものを選ぶ。
        var candidates: [String: [PluginCandidate]] = [:]  // id -> candidates (descending priority)
        for dir in directories {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items {
                collectCandidates(at: item, into: &candidates)
            }
        }

        // 各 ID について最優先候補をロードする。
        loadedIDs.removeAll()
        for (_, cands) in candidates {
            let winner = cands.sorted { $0.priority < $1.priority }.first
            loadCandidate(winner)
        }
    }

    /// Unload all loaded plugins
    public func unloadAll() {
        for p in plugins { p.unload() }
        plugins.removeAll()
        metas.removeAll()
        legacyMetas.removeAll()
        loadedIDs.removeAll()
    }

    // MARK: - Event Dispatch

    /// Send GET event to all plugins and collect responses with scripts
    public func dispatchGet(id: String, references: [String: String] = [:]) -> [(Plugin, PluginResponse)] {
        var results: [(Plugin, PluginResponse)] = []
        for plugin in plugins {
            do {
                let response = try plugin.get(id: id, references: references)
                // Only collect responses with script content
                if response.script != nil || response.value != nil {
                    results.append((plugin, response))
                }
            } catch {
                NSLog("Plugin GET dispatch failed for \(id): \(error)")
            }
        }
        return results
    }

    /// Send NOTIFY event to all plugins (responses are typically ignored)
    public func dispatchNotify(id: String, references: [String: String] = [:]) {
        for plugin in plugins {
            do {
                _ = try plugin.notify(id: id, references: references)
            } catch {
                NSLog("Plugin NOTIFY dispatch failed for \(id): \(error)")
            }
        }
    }

    /// Get versions of all loaded plugins
    public func getAllVersions() -> [Plugin: String] {
        var versions: [Plugin: String] = [:]
        for plugin in plugins {
            do {
                if let version = try plugin.version() {
                    versions[plugin] = version
                }
            } catch {
                NSLog("Failed to get plugin version: \(error)")
            }
        }
        return versions
    }

    /// Dispatch specific event types based on PLUGIN/2.0M spec

    /// OnMenuExec - User selected a plugin menu item
    public func dispatchOnMenuExec(reference0: String) -> [(Plugin, PluginResponse)] {
        return dispatchGet(id: "OnMenuExec", references: ["Reference0": reference0])
    }

    /// OnSecondChange - Timer tick (NOTIFY forced event)
    public func dispatchOnSecondChange() {
        dispatchNotify(id: "OnSecondChange")
    }

    /// OnMinuteChange - Minute changed (NOTIFY forced event)
    public func dispatchOnMinuteChange() {
        dispatchNotify(id: "OnMinuteChange")
    }

    /// OnOtherGhostTalk - Another ghost is talking
    public func dispatchOnOtherGhostTalk(script: String, ghostName: String) {
        dispatchOnOtherGhostTalk(script: script, ghostName: ghostName, baseName: "")
    }

    /// Synchronous NOTIFY compatibility API. Keep the same subscription,
    /// phase and Reference layout as the normal event dispatcher.
    public func dispatchOnOtherGhostTalk(script: String, ghostName: String, baseName: String,
                                         reasons: String = "", eventID: String = "", references: [String] = [],
                                         phase: PluginOtherGhostTalkTiming = .after) {
        let refs = PluginFrame.otherGhostTalkReferences(ghostName: ghostName, baseName: baseName, reasons: reasons,
                                                        eventID: eventID, script: script, refs: references)
        let frame = PluginFrame(id: "OnOtherGhostTalk", references: refs, notify: true)
        let wire = frame.build()
        for plugin in plugins where metas[plugin]?.receivesOtherGhostTalk(at: phase) == true {
            _ = plugin.send(wire, charset: frame.charset)
        }
    }

    /// OnGhostChanging - Ghost is about to change
    public func dispatchOnGhostChanging(newGhost: String) -> [(Plugin, PluginResponse)] {
        return dispatchGet(id: "OnGhostChanging", references: ["Reference0": newGhost])
    }

    /// OnGhostChanged - Ghost has changed
    public func dispatchOnGhostChanged(previousGhost: String, currentGhost: String) {
        let refs = [
            "Reference0": previousGhost,
            "Reference1": currentGhost
        ]
        dispatchNotify(id: "OnGhostChanged", references: refs)
    }

    /// OnShellChanging - Shell is about to change
    public func dispatchOnShellChanging(newShell: String) -> [(Plugin, PluginResponse)] {
        return dispatchGet(id: "OnShellChanging", references: ["Reference0": newShell])
    }

    /// OnShellChanged - Shell has changed
    public func dispatchOnShellChanged(previousShell: String, currentShell: String) {
        let refs = [
            "Reference0": previousShell,
            "Reference1": currentShell
        ]
        dispatchNotify(id: "OnShellChanged", references: refs)
    }

    // MARK: - Candidate collection (Fix 2: 同一 ID 二重ロード抑止)

    /// 検出されたプラグイン候補。数値が小さいほど優先度が高い。
    private enum PluginCandidate {
        case nativePackage(bundleURL: URL, packageURL: URL, installManifest: InstallManifest?)
        case nativeDirect(bundleURL: URL)
        case windows(LegacyPluginRecord, WindowsDLL)
        case legacy(record: LegacyPluginRecord)

        var priority: Int {
            switch self {
            case .nativePackage: return 0
            case .nativeDirect: return 1
            case .windows: return 2
            case .legacy: return 3
            }
        }

        var id: String {
            switch self {
            case .nativePackage(_, let pkg, _):
                return PluginRegistry.peekID(at: pkg) ?? ""
            case .nativeDirect(let bundleURL):
                return PluginRegistry.peekID(at: bundleURL)
                    ?? PluginRegistry.peekID(at: bundleURL.deletingLastPathComponent()) ?? ""
            case .windows(let record, _), .legacy(let record):
                return record.meta.id
            }
        }

        var bundleURL: URL? {
            switch self {
            case .nativePackage(let url, _, _): return url
            case .nativeDirect(let url): return url
            case .windows(_, let module): return module.url
            case .legacy: return nil
            }
        }
    }

    private func windowsCandidate(for record: LegacyPluginRecord) -> PluginCandidate? {
        guard let dll = WindowsDLLConfiguration.current?.resolve(
            record.meta.filename, in: record.directoryURL, role: .plugin
        ) else { return nil }
        return .windows(record, dll)
    }

    /// 1 項目を走査し、候補リストへ追加する。
    private func collectCandidates(at item: URL, into candidates: inout [String: [PluginCandidate]]) {
        if item.pathExtension == "plugin" || item.pathExtension == "bundle" {
            if PluginRegistry.isNonExecutableMigrationBundle(at: item) {
                NSLog("Plugin skipped (migration record has no executable): \(item.path)")
                return
            }
            let id = PluginRegistry.peekID(at: item)
                ?? PluginRegistry.peekID(at: item.deletingLastPathComponent()) ?? ""
            candidates[id, default: []].append(.nativeDirect(bundleURL: item))
            return
        }

        if isDirectory(item) {
            if PluginRegistry.isNonExecutableMigrationDirectory(at: item) {
                if let record = PluginRegistry.readLegacyMeta(from: item),
                   let candidate = windowsCandidate(for: record) {
                    candidates[record.meta.id, default: []].append(candidate)
                    return
                }
                NSLog("Plugin metadata skipped (migration record): \(item.path)")
                return
            }
            // package directory (install.txt 付き)
            if let installManifest = PluginRegistry.readInstallManifest(from: item),
               installManifest.type.lowercased() == "plugin" {
                PluginRegistry.convertWindowsModule(in: item)
                let bundles = PluginRegistry.nativePluginModules(in: item)
                if !bundles.isEmpty {
                    for bundleURL in bundles {
                        let id = PluginRegistry.peekID(at: item) ?? ""
                        candidates[id, default: []].append(
                            .nativePackage(bundleURL: bundleURL, packageURL: item, installManifest: installManifest)
                        )
                    }
                    return
                }
                let record = PluginRegistry.readLegacyMeta(from: item, installManifest: installManifest, packageURL: item)
                // A historical scaffold is never executable. It can sit beside
                // the original, independently approved DLL in the same package.
                if let record, let candidate = windowsCandidate(for: record) {
                    candidates[record.meta.id, default: []].append(candidate)
                    return
                }
                if PluginRegistry.allNativePluginBundles(in: item).contains(where: {
                    PluginRegistry.isNonExecutableMigrationBundle(at: $0)
                }) {
                    NSLog("Plugin package skipped (migration record has no executable): \(item.path)")
                    return
                }
                // legacy package
                if let record {
                    candidates[record.meta.id, default: []].append(.legacy(record: record))
                }
                return
            }

            // install.txt 無しの設置済みディレクトリ（SSP の plugin/<name>/ と同形）。
            // descript.txt の filename に対応する macOS ネイティブ実体があれば実行対象にする。
            if let id = PluginRegistry.peekID(at: item) {
                PluginRegistry.convertWindowsModule(in: item)
                let modules = PluginRegistry.nativePluginModules(in: item)
                if !modules.isEmpty {
                    for moduleURL in modules {
                        candidates[id, default: []].append(
                            .nativePackage(bundleURL: moduleURL, packageURL: item, installManifest: nil)
                        )
                    }
                    return
                }
            }

            // legacy directory (install.txt 無し)
            if let record = PluginRegistry.readLegacyMeta(from: item) {
                candidates[record.meta.id, default: []].append(windowsCandidate(for: record) ?? .legacy(record: record))
            }
        }
    }

    /// 候補を実際にロード/登録する。同一 ID は最初の1件のみ。
    private func loadCandidate(_ candidate: PluginCandidate?) {
        guard let candidate else { return }
        let id = candidate.id
        if !id.isEmpty && loadedIDs.contains(id) {
            NSLog("Plugin skipped (duplicate ID \(id)): \(candidate.bundleURL?.lastPathComponent ?? "?")")
            return
        }

        switch candidate {
        case .nativePackage(let bundleURL, let packageURL, let installManifest):
            loadNativePlugin(bundleURL: bundleURL, metadataRootURL: packageURL, installManifest: installManifest, loadPathURL: packageURL)
        case .nativeDirect(let bundleURL):
            loadNativePlugin(bundleURL: bundleURL, metadataRootURL: nil, installManifest: nil, loadPathURL: bundleURL)
        case .windows(let record, let dll):
            let plugin = Plugin(windowsDLL: dll)
            // SSP BUGTRAQ Shared Value creates values.dat on its first failed
            // load. Preserve the file verbatim and permit a single fresh load
            // only when this particular module created it.
            let sharedValue = record.meta.id.caseInsensitiveCompare("ABED14AF-F34B-4ff2-95B7-30ED37D5802D") == .orderedSame
                && dll.url.lastPathComponent.caseInsensitiveCompare("shared_value.dll") == .orderedSame
            let state = sharedValue ? dll.url.deletingLastPathComponent().appendingPathComponent("values.dat") : nil
            if dll.load(retryIfCreated: state) {
                var meta = record.meta
                meta.windowsHost = dll
                plugins.append(plugin)
                metas[plugin] = meta
            } else {
                appendLegacyMeta(record)
            }
        case .legacy(let record):
            appendLegacyMeta(record)
        }

        if !id.isEmpty {
            loadedIDs.insert(id)
        }
    }

    /// 変換結果（UI・診断用）。キーはプラグインフォルダのパス。
    private(set) static var conversionReports: [String: DLLPluginConverter.Report] = [:]
    private static let conversionLock = NSLock()

    /// Windows DLL のプラグインを、内蔵エンジンで動く `.plugin` へ変換する（変換できない DLL は記録だけ残す）。
    private static func convertWindowsModule(in directoryURL: URL) {
        guard let report = DLLPluginConverter.convert(pluginDirectory: directoryURL) else { return }
        conversionLock.lock()
        conversionReports[directoryURL.standardizedFileURL.path] = report
        conversionLock.unlock()
        switch report.outcome {
        case .converted(let bundleURL, let engine):
            NSLog("Plugin DLL converted: \(report.moduleName) -> \(bundleURL.lastPathComponent) (engine=\(engine.rawValue))")
        case .nativeModuleExists:
            break
        case .unsupported(let reason):
            NSLog("Plugin DLL not convertible: \(directoryURL.lastPathComponent): \(reason)")
        }
    }

    /// descript.txt から ID だけ読み取る（候補ソート用・軽量）。
    private static func peekID(at directoryURL: URL) -> String? {
        let descript = LegacyDescriptor.readDictionary(from: directoryURL.appendingPathComponent("descript.txt"))
            ?? LegacyDescriptor.readDictionary(from: directoryURL.appendingPathComponent("Contents/Resources/descript.txt"))
        return descript?["id"].flatMap { $0.isEmpty ? nil : $0 }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    // MARK: Utilities
    private func loadNativePlugin(bundleURL: URL,
                                  metadataRootURL: URL?,
                                  installManifest: InstallManifest?,
                                  loadPathURL: URL) {
        do {
            let plug = try Plugin(url: bundleURL)
            let loaded = plug.load(directoryURL: loadPathURL)
            let meta = PluginRegistry.readMeta(from: plug, metadataRootURL: metadataRootURL,
                                               installManifest: installManifest, isNative: loaded)
            // A failed module has no live instance. Keep its descriptor for
            // diagnostics, but never schedule request() or call unload().
            guard loaded else {
                NSLog("Plugin initialization failed: \(bundleURL.lastPathComponent)")
                if let meta {
                    appendLegacyMeta(LegacyPluginRecord(meta: meta, directoryURL: metadataRootURL ?? bundleURL,
                                                        packageURL: metadataRootURL))
                }
                return
            }
            plugins.append(plug)
            if let meta {
                metas[plug] = meta
                if !meta.id.isEmpty {
                    loadedIDs.insert(meta.id)
                }
            }
        } catch {
            NSLog("Plugin load failed: \(error)")
        }
    }

    private func appendLegacyMeta(_ legacy: LegacyPluginRecord) {
        if legacyMetas.contains(where: { $0.directoryURL.standardizedFileURL.path == legacy.directoryURL.standardizedFileURL.path }) {
            return
        }
        if !legacy.meta.id.isEmpty && loadedIDs.contains(legacy.meta.id) {
            NSLog("Legacy plugin skipped (duplicate ID \(legacy.meta.id)): \(legacy.meta.name)")
            return
        }
        legacyMetas.append(legacy)
        if !legacy.meta.id.isEmpty {
            loadedIDs.insert(legacy.meta.id)
        }
        NSLog("Plugin registered as metadata only: \(legacy.meta.name) (\(legacy.meta.filename))")
    }

    static func searchPaths() -> [URL] {
        var urls: [URL] = []
        if let builtIn = Bundle.main.builtInPlugInsURL {
            urls.append(builtIn)
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            urls.append(appSupport.appendingPathComponent("Ourin/PlugIns", isDirectory: true))
        }
        // 公開リソースの plugin/（SSP 標準・小文字）を NAR 設置先と一致させて探索する。
        if let pluginDir = try? OurinPaths.subdirectory("plugin") {
            urls.append(pluginDir)
        }
        return urls
    }

    private static func readMeta(from plugin: Plugin,
                                 metadataRootURL: URL?,
                                 installManifest: InstallManifest?,
                                 isNative: Bool = true) -> PluginMeta? {
        let bundle = plugin.bundle
        let descriptorURL = metadataRootURL?.appendingPathComponent("descript.txt")
            ?? bundle?.url(forResource: "descript", withExtension: "txt")
            ?? plugin.url.deletingLastPathComponent().appendingPathComponent("descript.txt")
        let directoryURL = metadataRootURL ?? bundle?.bundleURL ?? plugin.url.deletingLastPathComponent()
        return readMetaDictionary(
            LegacyDescriptor.readDictionary(from: descriptorURL),
            directoryURL: directoryURL,
            isNative: isNative,
            installManifest: installManifest,
            localizedMessages: readMessages(from: metadataRootURL) ?? readMessages(from: bundle?.resourceURL),
            executableURL: plugin.url,
            packageURL: metadataRootURL
        )
    }

    private static func readLegacyMeta(from directoryURL: URL,
                                       installManifest: InstallManifest? = nil,
                                       packageURL: URL? = nil) -> LegacyPluginRecord? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let resolvedPackageURL = packageURL ?? (installManifest != nil ? directoryURL : nil)
        guard let meta = readMetaDictionary(
            LegacyDescriptor.readDictionary(from: directoryURL.appendingPathComponent("descript.txt")),
            directoryURL: directoryURL,
            isNative: false,
            installManifest: installManifest ?? readInstallManifest(from: directoryURL),
            localizedMessages: readMessages(from: directoryURL),
            packageURL: resolvedPackageURL
        ) else { return nil }
        return LegacyPluginRecord(meta: meta, directoryURL: directoryURL, packageURL: resolvedPackageURL)
    }

    private static func readMetaDictionary(_ dict: [String: String]?,
                                           directoryURL: URL,
                                           isNative: Bool,
                                           installManifest: InstallManifest?,
                                           localizedMessages: [String: [String: String]]?,
                                           executableURL: URL? = nil,
                                           packageURL: URL? = nil) -> PluginMeta? {
        guard let rawDict = dict else { return nil }
        let dict = rawDict.compactMapValues(LegacyDescriptor.literalValue)
        let name = dict["name"] ?? ""
        let id = dict["id"] ?? ""
        let filename = dict["filename"] ?? dict["dllname"] ?? ""
        guard !name.isEmpty, !id.isEmpty, !filename.isEmpty else { return nil }
        let moduleURL = directoryURL.appendingPathComponent(filename.replacingOccurrences(of: "\\", with: "/"))
        let otherGhostTalk = parseOtherGhostTalk(dict["otherghosttalk"])
        let messages = localizedMessages ?? [:]
        var meta = PluginMeta(
            name: name,
            id: id,
            filename: filename,
            charset: dict["charset"],
            secondChangeInterval: dict["secondchangeinterval"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) },
            otherGhostTalk: otherGhostTalk.enabled,
            otherGhostTalkTiming: otherGhostTalk.timing,
            craftman: dict["craftman"] ?? dict["craftmanw"],
            craftmanURL: dict["craftmanurl"] ?? dict["homeurl"],
            isNative: isNative,
            installType: installManifest?.type,
            installDirectory: installManifest?.directory,
            localizedMessages: messages,
            menuDefinitions: parseMenuDefinitions(from: dict, localizedMessages: messages, defaultItemID: id),
            compatibilityPath: moduleURL.path,
            executablePath: (executableURL ?? moduleURL).path,
            packagePath: packageURL?.path
        )
        meta.packageIdentity = UkagakaPackageIdentity(descriptor: rawDict)
        meta.otherSurfaceChange = parseOtherGhostTalk(dict["othersurfacechange"]).enabled ?? false
        return meta
    }

    private static func parseOtherGhostTalk(_ raw: String?) -> (enabled: Bool?, timing: PluginOtherGhostTalkTiming?) {
        guard let raw else { return (nil, nil) }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "0", "false", "no", "off":
            return (false, nil)
        case "before":
            return (true, .before)
        case "after", "1", "true", "yes", "on":
            return (true, .after)
        default:
            return (false, nil)
        }
    }

    private static func readInstallManifest(from directoryURL: URL) -> InstallManifest? {
        let url = directoryURL.appendingPathComponent("install.txt")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? InstallTxtParser.parse(data: data)
    }

    /// package directory 内のロード対象。descript.txt の `filename`（元 DLL 名）に対応する
    /// `.plugin` / `.bundle` / `.dylib` があればそれだけを返し、無ければ同梱の bundle 全てを返す。
    private static func nativePluginModules(in directoryURL: URL) -> [URL] {
        let descript = LegacyDescriptor.readDictionary(from: directoryURL.appendingPathComponent("descript.txt"))
        if let filename = descript?["filename"] ?? descript?["dllname"] {
            for candidate in UkagakaModuleABI.nativeModuleCandidates(forDLLName: filename) {
                guard let url = UkagakaModuleABI.resolveCaseInsensitive(candidate, in: directoryURL),
                      !UkagakaModuleABI.isWindowsPortableExecutable(at: url),
                      !isNonExecutableMigrationBundle(at: url) else { continue }
                return [url]
            }
        }
        return allNativePluginBundles(in: directoryURL).filter {
            !isNonExecutableMigrationBundle(at: $0)
        }
    }

    private static func allNativePluginBundles(in directoryURL: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return items
            .filter { $0.pathExtension == "plugin" || $0.pathExtension == "bundle" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 移行記録や旧雛形に残る非実行 manifest を検出する。
    /// `.scaffold` は旧形式を読み込むために残しているが、実行対象にはしない。
    private static func isNonExecutableMigrationDirectory(at directoryURL: URL) -> Bool {
        let manifestURL = directoryURL.appendingPathComponent("ourin.json")
        guard let manifest = OurinManifest.read(from: manifestURL) else { return false }
        switch manifest.mode {
        case .unsupported, .scaffold:
            return true
        default:
            return false
        }
    }

    private static func isNonExecutableMigrationBundle(at bundleURL: URL) -> Bool {
        let candidates = [
            bundleURL.appendingPathComponent("Contents/Resources/ourin.json"),
            bundleURL.appendingPathComponent("ourin.json")
        ]
        for url in candidates {
            guard let manifest = OurinManifest.read(from: url) else { continue }
            switch manifest.mode {
            case .unsupported, .scaffold:
                return true
            default:
                continue
            }
        }
        return false
    }

    private static func readMessages(from directoryURL: URL?) -> [String: [String: String]]? {
        guard let directoryURL,
              let items = try? FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else { return nil }

        var result: [String: [String: String]] = [:]
        for url in items {
            let filename = url.lastPathComponent.lowercased()
            guard filename.hasPrefix("message."), filename.hasSuffix(".txt") else { continue }
            let language = filename
                .dropFirst("message.".count)
                .dropLast(".txt".count)
            guard !language.isEmpty,
                  let messages = LegacyDescriptor.readDictionary(from: url) else { continue }
            result[normalizedMessageLanguage(String(language))] = messages
        }
        return result.isEmpty ? nil : result
    }

    fileprivate static func normalizedMessageLanguage(_ language: String) -> String {
        let lower = language.lowercased()
        if lower.hasPrefix("ja") || lower.contains("japanese") {
            return "japanese"
        }
        if lower.hasPrefix("en") || lower.contains("english") {
            return "english"
        }
        return lower
    }

    private static func parseMenuDefinitions(
        from dict: [String: String],
        localizedMessages: [String: [String: String]],
        defaultItemID: String
    ) -> [PluginMenuDefinition] {
        var definitions: [PluginMenuDefinition] = []
        var seen: Set<String> = []

        func append(_ itemID: String, fallbackTitle: String? = nil) {
            let normalizedID = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedID.isEmpty, seen.insert(normalizedID).inserted else { return }
            definitions.append(
                PluginMenuDefinition(
                    itemID: normalizedID,
                    messageKey: "menu.\(normalizedID)",
                    fallbackTitle: fallbackTitle
                )
            )
        }

        if let rawMenu = dict["menu"] {
            splitMenuList(rawMenu).forEach { append($0) }
        }

        let descriptorMenuKeys = dict.keys
            .filter { $0.hasPrefix("menu.") && $0 != "menu.title" }
            .sorted()
        for key in descriptorMenuKeys {
            append(String(key.dropFirst("menu.".count)), fallbackTitle: dict[key])
        }

        let messageMenuKeys = Set(localizedMessages.values.flatMap { Array($0.keys) })
            .filter { $0.hasPrefix("menu.") && $0 != "menu.title" }
            .sorted()
        for key in messageMenuKeys {
            append(String(key.dropFirst("menu.".count)))
        }

        if definitions.isEmpty,
           dict["menu.title"] != nil || localizedMessages.values.contains(where: { $0["menu.title"] != nil }) {
            append(defaultItemID, fallbackTitle: dict["menu.title"])
        }

        return definitions
    }

    private static func splitMenuList(_ raw: String) -> [String] {
        raw
            .split(whereSeparator: { $0 == "," || $0 == "\u{1}" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
