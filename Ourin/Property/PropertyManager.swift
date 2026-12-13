import Foundation
import AppKit
import CoreGraphics
import IOKit.ps
import Network

public final class PropertyManager {
    private var providers: [String: PropertyProvider] = [:]
    private var valueCache: [String: String] = [:]
    private var missingValueCache: Set<String> = []
    private weak var boundGhost: GhostManager?
    private let history = HistoryPropertyProvider()
    public static let shared = PropertyManager()

    init() {
        registerDefaultProviders()
    }

    private func registerDefaultProviders() {
        register("system", provider: SystemPropertyProvider())
        register("baseware", provider: BasewarePropertyProvider())
        let ghosts = discoverDefaultGhosts()
        let active = ghosts.isEmpty ? [] : [0]
        let calendarSkins = CalendarRegistry.shared.installedSkins()
        let calendarPlugins = CalendarRegistry.shared.installedPlugins()
        register("ghostlist", provider: GhostPropertyProvider(mode: .ghostlist, ghosts: ghosts, activeIndices: active))
        register("activeghostlist", provider: GhostPropertyProvider(mode: .activeghostlist, ghosts: ghosts, activeIndices: active))
        register("currentghost", provider: GhostPropertyProvider(mode: .currentghost, ghosts: ghosts, activeIndices: active))
        register("balloonlist", provider: LazyPropertyProvider { [unowned self] in
            BalloonPropertyProvider(mode: .balloonlist, balloons: self.discoverDefaultBalloons())
        })
        register("currentghost.balloon", provider: BalloonPropertyProvider(mode: .currentBalloon))
        // headlinelist / pluginlist は AppDelegate（メインスレッド専用）の registry を参照する。
        // `shared` の一回初期化中にメインへ同期すると、同時にメインから `shared` へ触れた
        // 呼び出しが dispatch_once 待ちになり相互デッドロックするため、初回参照まで遅延する。
        register("headlinelist", provider: LazyPropertyProvider { [unowned self] in
            HeadlinePropertyProvider(headlines: self.discoverDefaultHeadlines())
        })
        register("pluginlist", provider: LazyPropertyProvider { [unowned self] in
            self.discoverDefaultPluginProvider()
        })
        register("calendarskinlist", provider: CalendarSkinPropertyProvider(skins: calendarSkins))
        register("calendarpluginlist", provider: CalendarPluginPropertyProvider(plugins: calendarPlugins))
        history.installedPlugins = { [weak self] in self?.discoverDefaultPlugins() ?? [] }
        register("history", provider: history)
        register("rateofuselist", provider: RateOfUsePropertyProvider(entriesProvider: {
            RateOfUseStore.shared.entries()
        }, installedGhosts: {
            guard !GhostManager.isRunningUnderTests else { return [] }
            return NarRegistry.shared.installedItems(ofType: "ghost").map {
                Ghost(name: $0.name, path: $0.path.path)
            }
        }))

        // SSP 互換の標準名前空間エイリアス（UKADOC プロパティシステム）。
        // sakura.* / kero.* は scope(0) / scope(1) のショートカット、
        // ghost.* は currentghost.*、shell.* は現在シェルのショートカット。
        register("sakura", provider: AliasPropertyProvider(targetPrefix: "currentghost.scope(0)"))
        register("kero", provider: AliasPropertyProvider(targetPrefix: "currentghost.scope(1)"))
        register("ghost", provider: AliasPropertyProvider(targetPrefix: "currentghost"))
        register("shell", provider: AliasPropertyProvider(targetPrefix: "currentghost.shelllist.current"))
    }

    private func discoverDefaultGhosts() -> [Ghost] {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return [Ghost(name: "DefaultGhost", path: "default")]
        }
        // descript.txt の name/sakura.name 等を使う（SSP の GetName・currentghost.name はフォルダ名ではなくゴースト名）
        let installed = NarRegistry.shared.installedItems(ofType: "ghost")
            .map { item in
                GhostConfiguration.load(from: item.path.appendingPathComponent("ghost/master", isDirectory: true))
                    .map { Ghost(from: $0, path: item.path.path) }
                    ?? Ghost(name: item.name, path: item.path.path)
            }
        if !installed.isEmpty {
            return installed
        }
        return [Ghost(name: "DefaultGhost", path: "default")]
    }

    private func discoverDefaultBalloons() -> [Balloon] {
        NarRegistry.shared.installedItems(ofType: "balloon").map {
            Balloon(directory: $0.path)
        }
    }

    private func discoverDefaultHeadlines() -> [Headline] {
        onMainThread {
            if let app = AppDelegate.resolve(), let registry = app.headlineRegistry {
                let values = registry.metas.values.map {
                    Headline(name: $0.name, path: $0.filename)
                }
                if !values.isEmpty {
                    return values
                }
            }
            return []
        }
    }

    private func discoverDefaultPluginProvider() -> PluginPropertyProvider {
        let plugins = discoverDefaultPlugins()
        let dispatcher = onMainThread { AppDelegate.resolve()?.pluginDispatcher }
        return PluginPropertyProvider(
            plugins: plugins,
            extGet: { plugin, key in
                dispatcher?.propertyGet(pluginID: plugin.id, name: plugin.name, path: plugin.path, key: key)
            },
            extSet: { plugin, key, value in
                dispatcher?.propertySet(pluginID: plugin.id, name: plugin.name, path: plugin.path, key: key, value: value) ?? false
            }
        )
    }

    private static func propertyPlugin(_ entry: PluginCompatibilityEntry) -> PropertyPlugin {
        PropertyPlugin(name: entry.name, path: entry.compatibilityPath, id: entry.id,
                       charset: entry.charset, craftmanw: entry.craftman ?? "",
                       craftmanurl: entry.craftmanURL ?? "", filename: entry.filename,
                       native: entry.native, localizedMessages: entry.localizedMessages,
                       executablePath: entry.executablePath, packagePath: entry.packagePath,
                       executionState: entry.executionState.rawValue, canDispatchRequests: entry.canDispatchRequests,
                       uuid: entry.uuid, uuidBase: entry.uuidBase,
                       metainfo: entry.packageIdentity?.metainfo, githubrepo: entry.packageIdentity?.githubrepo)
    }

    // Only successful user-facing activations enter the session history. Creating
    // a manager or discovering a plugin alone does not mean it was used.
    func recordGhostUse(_ manager: GhostManager) {
        guard !GhostManager.isRunningUnderTests || self !== Self.shared,
              let config = manager.ghostConfig else { return }
        history.record(Ghost(from: config, path: manager.ghostURL.path))
        if let directory = manager.activeBalloonDirectoryURL { recordBalloonUse(directory: directory) }
    }

    func recordBalloonUse(directory: URL) {
        guard !GhostManager.isRunningUnderTests || self !== Self.shared else { return }
        history.record(Balloon(directory: directory))
    }

    func recordPluginUse(_ entry: PluginCompatibilityEntry) {
        guard !GhostManager.isRunningUnderTests || self !== Self.shared else { return }
        history.record(Self.propertyPlugin(entry))
    }

    func invalidatePluginList() {
        (providers["pluginlist"] as? LazyPropertyProvider)?.invalidate()
    }

    /// Keep the identity of the caller separate from the set of launched
    /// ghosts. In particular, launching a second ghost does not replace the
    /// first entry in activeghostlist or change the default SSTP recipient.
    func updateRunningGhosts(paths: [String], installed: [Ghost]? = nil) {
        for prefix in ["ghostlist", "activeghostlist", "currentghost"] {
            (providers[prefix] as? GhostPropertyProvider)?.updateRunningGhosts(paths: paths, installed: installed)
        }
    }

    func refreshInstalledPackages(activePaths: [String]) {
        (providers["balloonlist"] as? LazyPropertyProvider)?.invalidate()
        updateRunningGhosts(paths: activePaths, installed: discoverDefaultGhosts())
    }

    private func discoverDefaultPlugins() -> [PropertyPlugin] {
        return onMainThread {
            if let app = AppDelegate.resolve(), let registry = app.pluginRegistry {
                let values = registry.compatibilityEntries.map(Self.propertyPlugin)
                if !values.isEmpty {
                    return values
                }
            }
            return []
        }
    }

    /// AppKit の NSApplication / AppDelegate はメインスレッドからのみ参照する。
    /// SakuraScriptEngine は外部イベント処理やテストからバックグラウンドで生成されるため、
    /// 初期プロバイダ探索だけを同期的にメインへ戻し、値の構築後は呼び出し元へ返す。
    private func onMainThread<T>(_ body: () -> T) -> T {
        if Thread.isMainThread {
            return body()
        }
        return DispatchQueue.main.sync(execute: body)
    }

    public func expand(_ text: String) -> String {
        return expand(text, resolvingKeys: [], depth: 0)
    }

    /// 登録済みプロバイダのうち、key のドット接頭辞として最長一致するものを解決する。
    /// 例: `currentghost.balloon.scope(0).num` は `currentghost`(短) より
    /// `currentghost.balloon`(長) を優先し、残り `scope(0).num` をプロバイダへ渡す。
    /// （旧実装は最初のドットだけで分割していたため `currentghost.balloon` 登録が
    ///  到達不能な dead code になっていた。）
    private func resolveProvider(_ lowerKey: String) -> (prefix: String, provider: PropertyProvider, rest: String)? {
        // balloonlist(Name).name and ghostlist(Name).name have no dot before
        // the selector. Do not split an identifier containing a dot.
        if let open = lowerKey.firstIndex(of: "(") {
            let prefix = String(lowerKey[..<open])
            if let provider = providers[prefix] {
                return (prefix, provider, String(lowerKey[open...]))
            }
        }
        let parts = lowerKey.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }
        var idx = parts.count - 1
        while idx >= 1 {
            let prefix = parts[0..<idx].joined(separator: ".")
            if let provider = providers[prefix] {
                let rest = parts[idx...].joined(separator: ".")
                return (prefix, provider, rest)
            }
            idx -= 1
        }
        return nil
    }

    /// プロパティキーの構造部分（プロバイダ接頭辞・プロパティ名）は小文字化し、
    /// 括弧内の名前パラメータ（`shelllist(MyShell)` / `textlist(Hoge)` 等）は原文のまま保持する。
    /// プロバイダは構造部で大小区別なく一致させ、名前は case-sensitive で照合する必要があるため
    /// （`GhostPropertyProvider` の `shells.firstIndex { $0.name == shellName }` 等）。
    /// ネストした括弧（`seriko.tooltip.scope(0).textlist(name).text`）にも対応する。
    private static func lowercasePreservingParams(_ key: String) -> String {
        var result = ""
        result.reserveCapacity(key.count)
        var depth = 0
        for ch in key {
            if ch == "(" { depth += 1; result.append(ch); continue }
            if ch == ")" { if depth > 0 { depth -= 1 }; result.append(ch); continue }
            if depth > 0 {
                result.append(ch)
            } else {
                result.append(Character(ch.lowercased()))
            }
        }
        return result
    }

    public func set(_ key: String, value: String) -> Bool {
        let lower = Self.lowercasePreservingParams(key)
        guard let (_, provider, rest) = resolveProvider(lower) else { return false }
        let didSet = provider.set(key: rest, value: value)
        if didSet {
            invalidateCache()
        }
        return didSet
    }

    /// 動的に値が変わる名前空間はキャッシュしない（system.second / system.cursor.pos 等が
    /// 初回取得値で固定されるのを防ぐ）。
    private static let uncachedPrefixes: Set<String> = [
        "system", "pluginlist", "rateofuselist", "currentghost", "history", "ghostlist", "activeghostlist", "balloonlist"
    ]

    public func get(_ key: String) -> String? {
        get(key, for: boundGhost)
    }

    // The shared registry can be bound to a different ghost when a queued
    // command runs. Resolve live values against the caller, without rebinding.
    func references(for keys: [String], from manager: GhostManager) -> [String] {
        keys.map { get($0, for: manager) ?? "" }
    }

    private func get(_ key: String, for manager: GhostManager?) -> String? {
        let lower = Self.lowercasePreservingParams(key)
        guard let (prefix, provider, rest) = resolveProvider(lower) else { return nil }
        if let alias = provider as? AliasPropertyProvider, prefix == "shell" || prefix == "ghost" {
            return get(alias.fullKey(rest), for: manager)
        }
        if let manager {
            if prefix == "currentghost.balloon", let balloon = provider as? BalloonPropertyProvider {
                return balloon.currentValue(rest, for: manager)
            }
            if prefix == "currentghost", let ghost = provider as? GhostPropertyProvider {
                if let field = UkagakaPackageIdentity.Field(rawValue: rest) {
                    let identity = UkagakaPackageIdentity(directory: manager.ghostURL.appendingPathComponent("ghost/master"))
                    return identity.value(for: field)
                }
                if let (scope, property) = PropertyAccess.indexed(rest, prefix: "scope") {
                    if property == "x" || property == "y" || property == "rect" {
                        return onMainThread { ghost.scopeValue(scope, property: property, for: manager) }
                    }
                    return ghost.scopeValue(scope, property: property, for: manager)
                }
                if rest.hasPrefix("shelllist") {
                    return ghost.shellValue(rest, for: manager)
                }
            }
            if prefix == "balloonlist" {
                let resolved = (provider as? LazyPropertyProvider)?.provider ?? provider
                if let list = resolved as? BalloonPropertyProvider {
                    return list.listValue(rest, for: manager)
                }
            }
        }
        let firstSegment = prefix.split(separator: ".", maxSplits: 1).first.map(String.init) ?? prefix
        let cacheable = !Self.uncachedPrefixes.contains(firstSegment)

        if cacheable {
            if let cached = valueCache[lower] {
                return cached
            }
            if missingValueCache.contains(lower) {
                return nil
            }
        }
        let value = provider.get(key: rest)
        if cacheable {
            if let value {
                valueCache[lower] = value
            } else {
                missingValueCache.insert(lower)
            }
        }
        return value
    }

    public func register(_ prefix: String, provider: PropertyProvider) {
        providers[prefix.lowercased()] = provider
        invalidateCache()
    }

    /// 本体ゴーストの起動・切替時に、ghostlist / activeghostlist / currentghost の active を実ゴーストへ合わせる。
    /// （未設定だとインストール済みの先頭が currentghost 扱いになり、EXECUTE GetName 等が別ゴーストを返す）
    func setActiveGhost(path: String) {
        for prefix in ["ghostlist", "activeghostlist", "currentghost"] {
            (providers[prefix] as? GhostPropertyProvider)?.setActiveGhost(path: path)
        }
        invalidateCache()
    }

    /// 実行中 GhostManager の状態を currentghost 系プロパティへ接続する。
    /// プロバイダ自体は再生成せず、SET 済みのカーソル・ツールチップ等を保持したまま
    /// 変化する倍率だけを live getter で読む。currentghost はウィンドウ生成や
    /// アニメーションで変化するため、常にキャッシュ対象外として扱う。
    func bindCurrentGhostRuntime(_ manager: GhostManager) {
        boundGhost = manager
        if let ghostProvider = providers["currentghost"] as? GhostPropertyProvider {
            ghostProvider.setScopePropertyProvider(
                get: { [weak manager] scope, property in
                    manager?.propertyScopeValue(for: scope, property: property)
                },
                set: { [weak manager] scope, property, value in
                    manager?.setPropertyScopeValue(for: scope, property: property, value: value) ?? false
                }
            )
        }
        if let balloonProvider = providers["currentghost.balloon"] as? BalloonPropertyProvider {
            balloonProvider.setScopeScalingProvider { [weak manager] scope in
                manager?.propertyBalloonScopeScaling(for: scope)
            }
        }
        invalidateCache()
    }

    public func getList(_ key: String, separator: Character = ",") -> [String]? {
        guard let raw = get(key) else { return nil }
        let values = raw
            .split(separator: separator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return values.isEmpty ? [] : values
    }

    public func getDictionary(
        _ key: String,
        itemSeparator: Character = ",",
        keyValueSeparator: Character = ":"
    ) -> [String: String]? {
        guard let raw = get(key) else { return nil }
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }

        var result: [String: String] = [:]
        for item in raw.split(separator: itemSeparator) {
            let chunk = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !chunk.isEmpty else { continue }
            guard let separatorIndex = chunk.firstIndex(of: keyValueSeparator) else { return nil }
            let k = String(chunk[..<separatorIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let v = String(chunk[chunk.index(after: separatorIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty else { return nil }
            result[k] = v
        }
        return result
    }

    private func invalidateCache() {
        valueCache.removeAll()
        missingValueCache.removeAll()
    }

    private func expand(_ text: String, resolvingKeys: Set<String>, depth: Int) -> String {
        guard depth < 16 else { return text }
        let pattern = "%property\\[([^\\]]+)\\]"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text
        }

        var result = text
        let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        guard !matches.isEmpty else { return result }

        for match in matches.reversed() {
            guard let keyRange = Range(match.range(at: 1), in: result),
                  let fullRange = Range(match.range(at: 0), in: result) else {
                continue
            }

            let key = String(result[keyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedKey = key.lowercased()
            let replacement: String
            if resolvingKeys.contains(normalizedKey) {
                replacement = ""
            } else {
                let rawValue = get(key) ?? ""
                let nestedKeys = resolvingKeys.union([normalizedKey])
                replacement = expand(rawValue, resolvingKeys: nestedKeys, depth: depth + 1)
            }
            result.replaceSubrange(fullRange, with: replacement)
        }

        if result.contains("%property[") {
            return expand(result, resolvingKeys: resolvingKeys, depth: depth + 1)
        }
        return result
    }

    /// 全てのプロバイダーから書き込み可能なプロパティのリストを取得する。
    public func writableProperties() -> [(prefix: String, keys: [String])] {
        var result: [(prefix: String, keys: [String])] = []
        for (prefix, provider) in providers {
            let keys = provider.writableProperties()
            if !keys.isEmpty {
                result.append((prefix: prefix, keys: keys))
            }
        }
        return result
    }
}

/// 初回参照時に実プロバイダを構築する。
///
/// 構築処理（メインスレッドへの同期を含み得る）はロック外で行い、ロックは結果の
/// 格納だけに使う。構築中にメインスレッドが同じプロバイダへ触れても、ロック待ちと
/// メイン同期待ちが循環しない。競合時は先に格納された実体を共有する。
final class LazyPropertyProvider: PropertyProvider {
    private let make: () -> PropertyProvider
    private let lock = NSLock()
    private var resolved: PropertyProvider?
    private var generation: UInt64 = 0

    init(_ make: @escaping () -> PropertyProvider) {
        self.make = make
    }

    func invalidate() {
        lock.withLock {
            generation &+= 1
            resolved = nil
        }
    }

    fileprivate var provider: PropertyProvider {
        while true {
            let (current, version) = lock.withLock { (resolved, generation) }
            if let current { return current }
            let built = make()
            // A reload could have happened while a background caller was
            // waiting for the main-thread registry. Never install its old view.
            let result: PropertyProvider? = lock.withLock {
                guard generation == version else { return nil }
                if let resolved { return resolved }
                resolved = built
                return built
            }
            if let result { return result }
        }
    }

    func get(key: String) -> String? { provider.get(key: key) }
    func set(key: String, value: String) -> Bool { provider.set(key: key, value: value) }
    func writableProperties() -> [String] { provider.writableProperties() }
}

/// 標準名前空間のエイリアスプロバイダ。
/// `sakura.surface.num` のような互換キーを `currentghost.scope(0).surface.num` へ書き換えて
/// 既存プロバイダへ委譲する。GET/SET ともに委譲先の挙動に従う（UKADOC プロパティシステム）。
final class AliasPropertyProvider: PropertyProvider {
    private let targetPrefix: String

    init(targetPrefix: String) {
        self.targetPrefix = targetPrefix
    }

    fileprivate func fullKey(_ key: String) -> String {
        key.isEmpty ? targetPrefix : "\(targetPrefix).\(key)"
    }

    func get(key: String) -> String? {
        PropertyManager.shared.get(fullKey(key))
    }

    func set(key: String, value: String) -> Bool {
        PropertyManager.shared.set(fullKey(key), value: value)
    }

    func writableProperties() -> [String] { [] }
}

final class SystemPropertyProvider: PropertyProvider {
    private var lastCPULoad: host_cpu_load_info = host_cpu_load_info()
    private var lastLoadTime: Date = Date()

    func get(key: String) -> String? {
        switch key.lowercased() {
        case "year": return String(Calendar.current.component(.year, from: Date()))
        case "month": return String(Calendar.current.component(.month, from: Date()))
        case "day": return String(Calendar.current.component(.day, from: Date()))
        case "hour": return String(Calendar.current.component(.hour, from: Date()))
        case "minute": return String(Calendar.current.component(.minute, from: Date()))
        case "second": return String(Calendar.current.component(.second, from: Date()))
        case "millisecond": return String(Int((Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1)) * 1000))
        case "dayofweek": let n = Calendar.current.component(.weekday, from: Date()); return String(n)
        case "cursor.pos": return cursorPos()
        case "os.type": return "macOS"
        case "os.name":
            let v = ProcessInfo.processInfo.operatingSystemVersion
            return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        case "os.version": return sysctlString("kern.osrelease")
        case "os.parenttype": return isRunningUnderRosetta2() ? "Rosetta 2" : nil
        case "os.parentname":
            if isRunningUnderRosetta2() {
                let v = ProcessInfo.processInfo.operatingSystemVersion
                let suffix = v.patchVersion == 0 ? "" : ".\(v.patchVersion)"
                return "macOS \(v.majorVersion).\(v.minorVersion)\(suffix)"
            }
            return nil
        case "cpu.num": return sysctlInt("hw.ncpu").map { String($0) }
        case "cpu.vendor": return sysctlString("machdep.cpu.vendor") ?? "Apple"
        case "cpu.name": return sysctlString("machdep.cpu.brand_string")
        case "cpu.clock": return sysctlInt("hw.cpufrequency").map { String($0) }
        case "cpu.features": return sysctlString("machdep.cpu.features")
        case "cpu.load": return cpuLoad().map { String(Int($0)) }
        // 仕様(PROPERTY/1.0M)準拠の phyt/phya を正式キーとし、英語別名も互換のため受理
        case "memory.phyt", "memory.physical": return sysctlInt64("hw.memsize").map { String($0 / 1024 / 1024) }
        case "memory.phya", "memory.available": return memoryAvailable().map { String($0) }
        case "memory.load":
            if let total = sysctlInt64("hw.memsize"), let avail = memoryAvailable() {
                let used = Double(total / 1024 / 1024 - Int64(avail))
                let load = used / Double(total / 1024 / 1024) * 100
                return String(Int(load))
            }
            return nil
        case "os.build": return sysctlString("kern.osversion")
        case "os.arch": return sysctlString("hw.machine")
        case "os.locale": return Locale.current.identifier
        case "os.timezone.offset": return String(TimeZone.current.secondsFromGMT() / 60)
        case "os.uptime": return String(Int(ProcessInfo.processInfo.systemUptime))
        case "os.unixtime": return String(Int(Date().timeIntervalSince1970))
        case "os.idletime": return String(Int(systemIdleSeconds()))
        case "os.dst": return TimeZone.current.isDaylightSavingTime() ? "1" : "0"
        case "os.locale.language": return Locale.current.languageCode
        case "os.locale.country": return Locale.current.regionCode
        case "monitor.count": return String(NSScreen.screens.count)
        case "theme.app.mode", "theme.os.mode": return appearanceMode()
        case "dnd.mode": return "0"   // macOS の Focus 状態は公開 API で取得不可
        case "power.source": return powerSource()
        case "power.battery.percent": return batteryPercent().map { String($0) }
        case "power.battery.flag": return powerSource() == "battery" ? "1" : "0"
        case "power.battery.lifetime": return batteryLifetimeSeconds().map { String($0) }
        case "network.status": return primaryIPv4() != nil ? "online" : "offline"
        case "network.ipaddress": return primaryIPv4() ?? ""
        case "network.type": return networkPathSnapshot().type
        case "network.cost": return networkPathSnapshot().isExpensive ? "1" : "0"
        // downlink/downlink.estimate: macOS has no public API for link bandwidth; left undefined
        // rather than fabricating a number (matches SHIORI's "unknown property" convention).
        case "disk.count": return String(mountedVolumes().count)
        case let k where k.hasPrefix("monitor.index("): return monitorProperty(k)
        case let k where k.hasPrefix("disk.index("): return diskProperty(k)
        default: return nil
        }
    }

    func set(key: String, value: String) -> Bool {
        return false
    }

    private func cursorPos() -> String {
        let union = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
        let p = NSEvent.mouseLocation
        let x = Int(p.x - union.minX)
        let y = Int(union.maxY - p.y)
        return "\(x),\(y)"
    }

    private func cpuLoad() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let deltaUser = Double(info.cpu_ticks.0 - lastCPULoad.cpu_ticks.0)
        let deltaSystem = Double(info.cpu_ticks.1 - lastCPULoad.cpu_ticks.1)
        let deltaIdle = Double(info.cpu_ticks.2 - lastCPULoad.cpu_ticks.2)
        let deltaNice = Double(info.cpu_ticks.3 - lastCPULoad.cpu_ticks.3)
        let total = deltaUser + deltaSystem + deltaIdle + deltaNice
        lastCPULoad = info
        guard total > 0 else { return nil }
        // 使用率はアイドルを除いた割合。idle を分子に含めると常に 100% になる
        return (deltaUser + deltaSystem + deltaNice) / total * 100
    }

    private func memoryAvailable() -> Int? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let free = Int(info.free_count + info.inactive_count) * Int(vm_page_size) / (1024 * 1024)
        return free
    }

    private func sysctlString(_ name: String) -> String? {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: size)
        if sysctlbyname(name, &buf, &size, nil, 0) == 0 {
            return String(cString: buf)
        }
        return nil
    }

    private func sysctlInt(_ name: String) -> Int? {
        var value: Int = 0
        var size = MemoryLayout<Int>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }

    private func sysctlInt64(_ name: String) -> Int64? {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }

    private func isRunningUnderRosetta2() -> Bool {
        var flag: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("sysctl.proc_translated", &flag, &size, nil, 0) != 0 {
            return false
        }
        return flag == 1
    }

    // MARK: - 追加: monitor / disk / theme / power / network / os.*

    private func appearanceMode() -> String {
        let name = NSApp?.effectiveAppearance.name.rawValue ?? ""
        return name.lowercased().contains("dark") ? "dark" : "light"
    }

    private func systemIdleSeconds() -> Double {
        let anyType = CGEventType(rawValue: ~UInt32(0)) ?? .null
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyType)
    }

    private func monitorProperty(_ key: String) -> String? {
        guard let lp = key.firstIndex(of: "("), let rp = key.firstIndex(of: ")"),
              let idx = Int(key[key.index(after: lp)..<rp]),
              NSScreen.screens.indices.contains(idx) else { return nil }
        let screen = NSScreen.screens[idx]
        let field = key[key.index(after: rp)...].drop(while: { $0 == "." }).lowercased()
        let f = screen.frame, w = screen.visibleFrame
        switch field {
        case "rect": return "\(Int(f.minX)),\(Int(f.minY)),\(Int(f.maxX)),\(Int(f.maxY))"
        case "work": return "\(Int(w.minX)),\(Int(w.minY)),\(Int(w.maxX)),\(Int(w.maxY))"
        case "dpi": return String(Int(screen.backingScaleFactor * 72))
        case "primary": return idx == 0 ? "1" : "0"
        case "bpp": return String(screen.depth.bitsPerPixel)
        default: return nil
        }
    }

    private func mountedVolumes() -> [URL] {
        return FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                     options: [.skipHiddenVolumes]) ?? []
    }

    private func diskProperty(_ key: String) -> String? {
        guard let lp = key.firstIndex(of: "("), let rp = key.firstIndex(of: ")"),
              let idx = Int(key[key.index(after: lp)..<rp]) else { return nil }
        let vols = mountedVolumes()
        guard vols.indices.contains(idx) else { return nil }
        let url = vols[idx]
        let field = key[key.index(after: rp)...].drop(while: { $0 == "." }).lowercased()
        switch field {
        case "mountpoint": return url.path
        case "total", "free":
            if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
               let n = attrs[field == "total" ? .systemSize : .systemFreeSize] as? NSNumber {
                return String(n.int64Value / 1024 / 1024)
            }
            return nil
        case "type": return volumeType(url)
        default: return nil
        }
    }

    private func volumeType(_ url: URL) -> String {
        let keys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey,
                                          .volumeIsLocalKey, .volumeIsInternalKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return "unknown" }
        if values.volumeIsLocal == false { return "network" }
        if values.volumeIsRemovable == true || values.volumeIsEjectable == true { return "removable" }
        if values.volumeIsInternal == true { return "fixed" }
        return "unknown"
    }

    /// バッテリ残り時間（秒）。IOKit は分単位・不明時は -1 を返すため、その場合は undefined として nil を返す。
    private func batteryLifetimeSeconds() -> Int? {
        guard let d = powerDescription(),
              let minutes = d[kIOPSTimeToEmptyKey as String] as? Int, minutes >= 0 else { return nil }
        return minutes * 60
    }

    private struct NetworkPathSnapshot {
        let type: String?
        let isExpensive: Bool
    }

    /// `NWPathMonitor` の現在状態を同期的に1回だけ取得する（プロパティ取得はポーリング的に稀にしか
    /// 呼ばれないため、都度モニタを起動してすぐキャンセルする単発スナップショット方式で十分）。
    private func networkPathSnapshot() -> NetworkPathSnapshot {
        let monitor = NWPathMonitor()
        let semaphore = DispatchSemaphore(value: 0)
        // A synchronous SHIORI query can run on the UI thread. Deliver the
        // first update at the caller's priority and don't share a mutable
        // result with callbacks that might arrive after the deadline.
        let priority = DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .default
        monitor.pathUpdateHandler = { _ in semaphore.signal() }
        monitor.start(queue: DispatchQueue.global(qos: priority))
        defer { monitor.cancel() }
        guard semaphore.wait(timeout: .now() + 1.0) == .success else {
            return NetworkPathSnapshot(type: nil, isExpensive: false)
        }
        let path = monitor.currentPath
        let type: String
        if path.status != .satisfied { type = "none" }
        else if path.usesInterfaceType(.wifi) { type = "wifi" }
        else if path.usesInterfaceType(.wiredEthernet) { type = "wired" }
        else if path.usesInterfaceType(.cellular) { type = "cellular" }
        else { type = "unknown" }
        return NetworkPathSnapshot(type: type, isExpensive: path.isExpensive)
    }

    private func powerDescription() -> [String: Any]? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              let src = list.first,
              let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any]
        else { return nil }
        return desc
    }

    private func powerSource() -> String {
        guard let d = powerDescription(),
              let state = d[kIOPSPowerSourceStateKey as String] as? String else { return "ac" }
        return state == (kIOPSACPowerValue as String) ? "ac" : "battery"
    }

    private func batteryPercent() -> Int? {
        guard let d = powerDescription(),
              let cur = d[kIOPSCurrentCapacityKey as String] as? Int,
              let mx = d[kIOPSMaxCapacityKey as String] as? Int, mx > 0 else { return nil }
        return Int((Double(cur) / Double(mx)) * 100)
    }

    private func primaryIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr = ifaddr
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(bitPattern: cur.pointee.ifa_flags)
            guard (flags & IFF_LOOPBACK) == 0, (flags & IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: cur.pointee.ifa_name)
            if name == "en0" { return ip }   // 物理/Wi-Fi を優先
            if fallback == nil { fallback = ip }
        }
        return fallback
    }
}
