import AppKit

/// Represents a ghost entry used for property values.
public struct Ghost {
    public let name: String
    public let sakuraname: String
    public let keroname: String
    public let craftmanw: String
    public let craftmanurl: String
    public let path: String
    public let icon: String
    public let homeurl: String
    public var username: String?
    public var configuration: GhostConfiguration?
    // PROPERTY/1.0M §4.12 汎用プロパティ名（未設定時は空 → nil 相当）
    public var thumbnail: String
    public var updateResult: String
    public var updateTime: String
    /// `shiori.<変数名>` で参照する SHIORI 由来の値（必要に応じて外部から設定）
    public var shioriVars: [String: String]

    public init(name: String, sakuraname: String = "", keroname: String = "",
                craftmanw: String = "", craftmanurl: String = "",
                path: String, icon: String = "", homeurl: String = "", username: String? = nil,
                configuration: GhostConfiguration? = nil,
                thumbnail: String = "", updateResult: String = "", updateTime: String = "",
                shioriVars: [String: String] = [:]) {
        self.name = name
        self.sakuraname = sakuraname.isEmpty ? name : sakuraname
        self.keroname = keroname
        self.craftmanw = craftmanw
        self.craftmanurl = craftmanurl
        self.path = path
        self.icon = icon
        self.homeurl = homeurl
        self.username = username
        self.configuration = configuration
        self.thumbnail = thumbnail
        self.updateResult = updateResult
        self.updateTime = updateTime
        self.shioriVars = shioriVars
    }

    var packageIdentity: UkagakaPackageIdentity? { PropertyAccess.identity(at: path, ghost: true) }

    /// Initialize from a GhostConfiguration.
    public init(from config: GhostConfiguration, path: String, username: String? = nil) {
        self.name = config.name
        self.sakuraname = config.sakuraName
        self.keroname = config.keroName ?? ""
        self.craftmanw = config.craftmanw ?? ""
        self.craftmanurl = config.craftmanurl ?? ""
        self.path = path
        self.icon = config.icon ?? ""
        self.homeurl = config.homeurl ?? ""
        self.username = username
        self.configuration = config
        self.thumbnail = ""
        self.updateResult = ""
        self.updateTime = ""
        self.shioriVars = [:]
    }
}

/// Represents a shell entry.
public struct Shell {
    public let name: String
    public let path: String
    public let homeurl: String
    public var menu: String // "hidden" or ""

    public init(name: String, path: String, menu: String = "", homeurl: String = "") {
        self.name = name
        self.path = path
        self.menu = menu
        self.homeurl = homeurl
    }
}

/// Provides ghost related properties such as `ghostlist.*`,
/// `activeghostlist.*` and `currentghost.*`.
final class GhostPropertyProvider: PropertyProvider {
    enum Mode {
        case ghostlist
        case activeghostlist
        case currentghost
    }

    private let mode: Mode
    private let inventoryLock = NSLock()
    private var ghosts: [Ghost]
    private var activeIndices: [Int]
    private var shells: [Shell]
    private var currentShellIndex: Int

    // Scope-related runtime data (for currentghost mode)
    private var scopeData: [Int: ScopeData]
    /// 実行中 GhostManager の scope プロパティ。nil の場合は scopeData の静的値へフォールバックする。
    private var liveScopePropertyProvider: ((Int, String) -> String?)?
    private var liveScopePropertySetter: ((Int, String, String) -> Bool)?
    private var mouseCursor: [String: String]
    private var balloonMouseCursor: [String: String]
    // SERIKO カーソルは scope → リスト種別(mouseup/down/hover/wheel) → 名前 → パス
    private var serikoCursor: [Int: [String: [String: String]]]
    private var serikoTooltips: [Int: [String: String]]

    /// PROPERTY/1.0M の `mouse????list` 4種（当たり判定リスト）
    private static let cursorListKinds = ["mouseuplist", "mousedownlist", "mousehoverlist", "mousewheellist"]
    private var serikoSurfaceListAll: String
    private var serikoSurfaceListDefined: String
    /// `(sakura|kero|char*).bind.menu` のメニュー表示状態（currentghost の runtime 状態、SET 可）
    private var bindMenus: [String: String] = [:]

    struct ScopeData {
        var surfaceNum: Int
        var surfaceX: Int
        var surfaceY: Int
        var x: Int
        var y: Int
        var rect: String  // "left,top,right,bottom"
        var name: String
        var defaultSurface: Int
        var animationNum: String? = nil
        var scaling: String? = nil
    }

    /// 稼働中ゴーストのルートを active にする（一覧に無ければ何もしない）。
    /// 起動時は「インストール済みの先頭」を仮の active にしているため、実際に起動したゴーストで置き換える。
    /// - Returns: 一覧に見つかって更新したか
    @discardableResult
    func setActiveGhost(path: String) -> Bool {
        inventoryLock.lock()
        defer { inventoryLock.unlock() }
        let normalize = { (p: String) in URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath().path }
        let target = normalize(path)
        guard let index = ghosts.firstIndex(where: { normalize($0.path) == target }) else { return false }
        activeIndices = [index]
        return true
    }

    func updateRunningGhosts(paths: [String], installed: [Ghost]?) {
        inventoryLock.withLock {
            if let installed { ghosts = installed }
            var seen = Set<Int>()
            activeIndices = paths.compactMap { path in
                let target = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
                guard let index = ghosts.firstIndex(where: {
                    UkagakaPackageIdentity.samePath(URL(fileURLWithPath: $0.path, isDirectory: true).standardizedFileURL.path, target)
                }), seen.insert(index).inserted else { return nil }
                return index
            }
        }
    }

    init(mode: Mode, ghosts: [Ghost], activeIndices: [Int],
         shells: [Shell] = [], currentShellIndex: Int = 0,
         scopeData: [Int: ScopeData] = [:],
         scopePropertyProvider: ((Int, String) -> String?)? = nil,
         scopePropertySetter: ((Int, String, String) -> Bool)? = nil,
         mouseCursor: [String: String] = [:],
         balloonMouseCursor: [String: String] = [:],
         serikoCursor: [Int: [String: [String: String]]] = [:],
         serikoTooltips: [Int: [String: String]] = [:],
         serikoSurfaceListAll: String = "",
         serikoSurfaceListDefined: String = "") {
        self.mode = mode
        self.ghosts = ghosts
        self.activeIndices = activeIndices
        self.shells = shells
        self.currentShellIndex = currentShellIndex
        self.scopeData = scopeData
        self.liveScopePropertyProvider = scopePropertyProvider
        self.liveScopePropertySetter = scopePropertySetter
        self.mouseCursor = mouseCursor
        self.balloonMouseCursor = balloonMouseCursor
        self.serikoCursor = serikoCursor
        self.serikoTooltips = serikoTooltips
        self.serikoSurfaceListAll = serikoSurfaceListAll
        self.serikoSurfaceListDefined = serikoSurfaceListDefined
    }

    /// 実行中の GhostManager と scope プロパティを接続する。
    /// 既存のカーソル・ツールチップ等の runtime 状態を保持したまま更新するため、
    /// PropertyManager がプロバイダを再生成する必要はない。
    func setScopePropertyProvider(
        get: @escaping (Int, String) -> String?,
        set: @escaping (Int, String, String) -> Bool
    ) {
        liveScopePropertyProvider = get
        liveScopePropertySetter = set
    }

    func get(key: String) -> String? {
        switch mode {
        case .ghostlist:
            return inventoryLock.withLock { ghostlist(key: key) }
        case .activeghostlist:
            return inventoryLock.withLock { activeghostlist(key: key) }
        case .currentghost:
            return currentghost(key: key)
        }
    }

    func set(key: String, value: String) -> Bool {
        guard mode == .currentghost else { return false }

        if let (scopeID, property) = PropertyAccess.indexed(key, prefix: "scope"),
           let liveScopePropertySetter {
            return liveScopePropertySetter(scopeID, property, value)
        }

        // Handle currentghost.shelllist(name).menu
        if let (shellName, prop) = PropertyAccess.named(key, prefix: "shelllist"),
           prop == "menu", let idx = shells.firstIndex(where: { $0.name == shellName }) {
            shells[idx].menu = value
            return true
        }

        if key.hasPrefix("mousecursor.") {
            let subKey = String(key.dropFirst("mousecursor.".count))
            mouseCursor[subKey] = value
            return true
        }

        if key.hasPrefix("balloon.mousecursor.") {
            let subKey = String(key.dropFirst("balloon.mousecursor.".count))
            balloonMouseCursor[subKey] = value
            return true
        }

        if key.hasPrefix("seriko.tooltip.scope(") {
            return setSerikoTooltip(key: key, value: value)
        }

        if key.hasPrefix("seriko.cursor.scope(") {
            return setSerikoCursor(key: key, value: value)
        }

        // (sakura|kero|char*).bind.menu の表示状態（SET 有効：PROPERTY/1.0M §5）
        if key.hasSuffix(".bind.menu") {
            let scope = String(key.dropLast(".bind.menu".count))
            if scope == "sakura" || scope == "kero" || scope.hasPrefix("char") {
                bindMenus[scope] = value
                return true
            }
        }

        return false
    }

    func writableProperties() -> [String] {
        guard mode == .currentghost else { return [] }
        var props: [String] = []
        for shell in shells {
            props.append("shelllist(\(shell.name)).menu")
        }
        props.append(contentsOf: [
            "mousecursor.text",
            "mousecursor.wait",
            "mousecursor.hand",
            "mousecursor.grip",
            "mousecursor.arrow",
            "balloon.mousecursor.text",
            "balloon.mousecursor.wait",
            "balloon.mousecursor.arrow",
            "sakura.bind.menu",
            "kero.bind.menu"
        ])
        return props
    }

    // MARK: - ghostlist
    private func ghostlist(key: String) -> String? {
        if key == "count" {
            return String(ghosts.count)
        }

        if key.hasPrefix("current."), let index = activeIndices.first, ghosts.indices.contains(index) {
            return getGhostProperty(ghosts[index], prop: String(key.dropFirst("current.".count)), index: index)
        }

        // ghostlist(name/sakuraname/path).property
        if let (identifier, prop) = PropertyAccess.named(key) {
            if let g = findGhost(by: identifier) {
                let idx = ghosts.firstIndex { $0.name == g.name && $0.path == g.path }
                return getGhostProperty(g, prop: prop, index: idx)
            }
        }

        // ghostlist.index(n).property
        if let (index, prop) = PropertyAccess.indexed(key) {
            guard ghosts.indices.contains(index) else { return nil }
            return getGhostProperty(ghosts[index], prop: prop, index: index)
        }

        return nil
    }

    // MARK: - activeghostlist
    private func activeghostlist(key: String) -> String? {
        if key == "count" {
            return String(activeIndices.count)
        }

        if key.hasPrefix("current."), let index = activeIndices.first, ghosts.indices.contains(index) {
            return getGhostProperty(ghosts[index], prop: String(key.dropFirst("current.".count)), index: 0)
        }

        // activeghostlist(name/sakuraname/path).property
        if let (identifier, prop) = PropertyAccess.named(key) {
            if let g = findGhost(by: identifier, activeOnly: true) {
                let idx = activeIndices.firstIndex { ghosts.indices.contains($0) && ghosts[$0].name == g.name && ghosts[$0].path == g.path }
                return getGhostProperty(g, prop: prop, index: idx)
            }
        }

        // activeghostlist.index(n).property
        if let (index, prop) = PropertyAccess.indexed(key) {
            guard activeIndices.indices.contains(index), ghosts.indices.contains(activeIndices[index]) else { return nil }
            return getGhostProperty(ghosts[activeIndices[index]], prop: prop, index: index)
        }

        return nil
    }

    // MARK: - currentghost
    private func currentghost(key: String) -> String? {
        if key == "status" {
            return ShioriStatusStore.shared.currentStatus
        }

        // Live scope providers can call back to AppKit. Release the catalogue
        // lock before accessing them.
        let current: (Int, Ghost)? = inventoryLock.withLock {
            guard let idx = activeIndices.first, ghosts.indices.contains(idx) else { return nil }
            return (idx, ghosts[idx])
        }
        guard let (idx, g) = current else { return nil }

        // Simple properties（汎用名・index・shiori.<var>・*.bind.menu を含む）
        if let value = getGhostProperty(g, prop: key, index: idx) {
            return value
        }

        // shelllist properties
        if key.hasPrefix("shelllist") {
            return handleShelllist(key: key, shells: shells, currentShellIndex: currentShellIndex)
        }

        // scope properties
        if key.hasPrefix("scope") {
            return handleScope(key: key)
        }

        if key.hasPrefix("mousecursor.") {
            let subKey = String(key.dropFirst("mousecursor.".count))
            return mouseCursor[subKey]
        }

        if key.hasPrefix("balloon.mousecursor.") {
            let subKey = String(key.dropFirst("balloon.mousecursor.".count))
            return balloonMouseCursor[subKey]
        }

        if key == "seriko.surfacelist.all" {
            return serikoSurfaceListAll.isEmpty ? nil : serikoSurfaceListAll
        }

        if key == "seriko.surfacelist.defined" {
            return serikoSurfaceListDefined.isEmpty ? nil : serikoSurfaceListDefined
        }

        if key.hasPrefix("seriko.tooltip.scope(") {
            return getSerikoTooltip(key: key)
        }

        if key.hasPrefix("seriko.cursor.scope(") {
            return getSerikoCursor(key: key)
        }

        return nil
    }

    // MARK: - Shell handling
    /// Use one directory snapshot for a complete SSTP list. Looking up each
    /// index separately rescans every descriptor for every shell on the main thread.
    static func installedShells(for manager: GhostManager) -> [(directory: URL, shell: Shell, identity: UkagakaPackageIdentity)] {
        let root = manager.ghostURL.appendingPathComponent("shell", isDirectory: true)
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        let available = directories.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return available.map { directory in
            let descriptor = LegacyDescriptor.readDictionary(from: directory.appendingPathComponent("descript.txt")) ?? [:]
            let shell = Shell(name: descriptor["name"] ?? directory.lastPathComponent,
                              path: directory.path + "/", menu: descriptor["menu"] ?? "",
                              homeurl: descriptor["homeurl"] ?? "")
            return (directory, shell, UkagakaPackageIdentity(descriptor: descriptor))
        }
    }

    func shellValue(_ key: String, for manager: GhostManager) -> String? {
        let installed = Self.installedShells(for: manager)
        let current = installed.firstIndex { $0.directory.lastPathComponent == manager.activeShellName } ?? -1
        return handleShelllist(key: key, shells: installed.map(\.shell), currentShellIndex: current)
    }

    private func handleShelllist(key: String, shells: [Shell], currentShellIndex: Int) -> String? {
        if key == "shelllist.count" {
            return String(shells.count)
        }

        if key.hasPrefix("shelllist.current.") {
            guard shells.indices.contains(currentShellIndex) else { return nil }
            let prop = String(key.dropFirst("shelllist.current.".count))
            if prop == "menu" { return shells[currentShellIndex].menu }
            return getShellProperty(shells[currentShellIndex], prop: prop)
        }

        // shelllist(name/path).property
        if let (identifier, prop) = PropertyAccess.named(key, prefix: "shelllist"),
           let shell = shells.first(where: { $0.name == identifier || $0.path == identifier ||
               $0.path.split(separator: "/").last.map(String.init) == identifier }) {
            return getShellProperty(shell, prop: prop)
        }

        // shelllist.index(n).property
        if let (index, prop) = PropertyAccess.indexed(key, prefix: "shelllist.index") {
            guard shells.indices.contains(index) else { return nil }
            return getShellProperty(shells[index], prop: prop)
        }

        return nil
    }

    // MARK: - Scope handling
    func scopeValue(_ scope: Int, property: String, for manager: GhostManager) -> String? {
        if property == "x" || property == "y" {
            guard let frame = manager.characterWindows[scope]?.frame else { return nil }
            // SSP positions the surface by its bottom centre in screen space.
            let height = NSScreen.screens.first?.frame.height ?? frame.maxY
            let value = property == "x" ? frame.midX : height - frame.minY
            return Int(exactly: value.rounded()).map(String.init)
        }
        if let value = manager.propertyScopeValue(for: scope, property: property) { return value }
        return scopeData[scope].flatMap { getScopeProperty($0, prop: property) }
    }

    private func handleScope(key: String) -> String? {
        if key == "scope.count" {
            return String(scopeData.count)
        }

        // scope(n).property
        guard let (scopeId, prop) = PropertyAccess.indexed(key, prefix: "scope") else { return nil }
        if let liveScopePropertyProvider, let value = liveScopePropertyProvider(scopeId, prop) {
            return value
        }
        guard let data = scopeData[scopeId] else { return nil }
        return getScopeProperty(data, prop: prop)
    }

    // MARK: - Helpers

    /// 汎用プロパティ名を解決する（PROPERTY/1.0M §4.12）。
    /// - Parameter index: `index` プロパティ用のリスト内順位（不明なら nil）。
    private func getGhostProperty(_ ghost: Ghost, prop: String, index: Int? = nil) -> String? {
        if let field = UkagakaPackageIdentity.Field(rawValue: prop) {
            return ghost.packageIdentity?.value(for: field)
        }
        switch prop {
        case "name":
            return ghost.name
        case "sakuraname", "selfname":
            return ghost.sakuraname
        case "keroname":
            return ghost.keroname
        case "craftmanw":
            return ghost.craftmanw
        case "craftmanurl":
            return ghost.craftmanurl
        case "path":
            return ghost.path
        case "icon":
            return ghost.icon
        case "homeurl":
            return ghost.homeurl
        case "username":
            return ghost.username
        case "thumbnail":
            return ghost.thumbnail.isEmpty ? nil : ghost.thumbnail
        case "update_result":
            return ghost.updateResult.isEmpty ? nil : ghost.updateResult
        case "update_time":
            return ghost.updateTime.isEmpty ? nil : ghost.updateTime
        case "index":
            return index.map(String.init)
        default:
            // shiori.<変数名>
            if prop.hasPrefix("shiori.") {
                let varName = String(prop.dropFirst("shiori.".count))
                return ghost.shioriVars[varName]
            }
            // (sakura|kero|char*).bind.menu : currentghost の runtime 状態（bindMenus）から解決
            if prop.hasSuffix(".bind.menu") {
                let scope = String(prop.dropLast(".bind.menu".count))
                return bindMenus[scope]
            }
            return nil
        }
    }

    private func getShellProperty(_ shell: Shell, prop: String) -> String? {
        if let field = UkagakaPackageIdentity.Field(rawValue: prop) {
            return PropertyAccess.identity(at: shell.path)?.value(for: field)
        }
        switch prop {
        case "name":
            return shell.name
        case "path":
            return shell.path
        case "homeurl":
            return shell.homeurl
        case "menu":
            return shell.menu.isEmpty ? nil : shell.menu
        default:
            return nil
        }
    }

    private func getScopeProperty(_ scope: ScopeData, prop: String) -> String? {
        switch prop {
        case "surface.num":
            return String(scope.surfaceNum)
        case "seriko.defaultsurface":
            return String(scope.defaultSurface)
        case "surface.x":
            return String(scope.surfaceX)
        case "surface.y":
            return String(scope.surfaceY)
        case "x":
            return String(scope.x)
        case "y":
            return String(scope.y)
        case "rect":
            return scope.rect
        case "name":
            return scope.name
        case "animation.num":
            return scope.animationNum
        case "scaling":
            return scope.scaling
        default:
            return nil
        }
    }

    private func findGhost(by identifier: String, activeOnly: Bool = false) -> Ghost? {
        let candidates = activeOnly ? activeIndices.compactMap {
            ghosts.indices.contains($0) ? ghosts[$0] : nil
        } : ghosts
        if let named = candidates.first(where: {
            $0.name == identifier || $0.sakuraname == identifier || $0.path == identifier
        }) { return named }
        guard UkagakaPackageIdentity.isUUID(identifier) else { return nil }
        return candidates.first { $0.packageIdentity?.uuid == identifier }
    }

    // The legacy tooltip accessor consumes the width of "textlist" for named entries.
    private func tooltipEntry(_ key: String) -> (String, String)? {
        PropertyAccess.named(String(key.dropFirst("textlist".count)))
    }

    private func getSerikoTooltip(key: String) -> String? {
        // seriko.tooltip.scope(ID).textlist(...)
        guard let (scopeID, scopeTail) = PropertyAccess.indexed(key, prefix: "seriko.tooltip.scope") else {
            return nil
        }
        let list = serikoTooltips[scopeID] ?? [:]
        if scopeTail == "textlist.count" {
            return String(list.count)
        }

        if let (name, prop) = tooltipEntry(scopeTail) {
            switch prop {
            case "text":
                return list[name]
            case "name":
                return name
            default:
                return nil
            }
        }

        if let (idx, prop) = PropertyAccess.indexed(scopeTail, prefix: "textlist.index") {
            let names = list.keys.sorted()
            guard names.indices.contains(idx) else { return nil }
            let name = names[idx]
            if prop == "name" { return name }
            if prop == "text" { return list[name] }
        }
        return nil
    }

    private func getSerikoCursor(key: String) -> String? {
        // seriko.cursor.scope(ID).mouse????list(...)  (???? = up / down / hover / wheel)
        guard let (scopeID, scopeTail) = PropertyAccess.indexed(key, prefix: "seriko.cursor.scope") else {
            return nil
        }
        guard let listName = Self.cursorListKinds.first(where: {
            scopeTail == "\($0).count" || scopeTail.hasPrefix("\($0)(") || scopeTail.hasPrefix("\($0).index(")
        }) else {
            return nil
        }
        let list = serikoCursor[scopeID]?[listName] ?? [:]
        if scopeTail == "\(listName).count" {
            return String(list.count)
        }

        if let (name, prop) = PropertyAccess.named(scopeTail, prefix: listName) {
            switch prop {
            case "path":
                return list[name]
            case "name":
                return name
            default:
                return nil
            }
        }

        if let (idx, prop) = PropertyAccess.indexed(scopeTail, prefix: "\(listName).index") {
            let names = list.keys.sorted()
            guard names.indices.contains(idx) else { return nil }
            let name = names[idx]
            if prop == "name" { return name }
            if prop == "path" { return list[name] }
        }
        return nil
    }

    private func setSerikoTooltip(key: String, value: String) -> Bool {
        guard let (scopeID, scopeTail) = PropertyAccess.indexed(key, prefix: "seriko.tooltip.scope") else {
            return false
        }
        guard let (name, prop) = tooltipEntry(scopeTail), prop == "text" else {
            return false
        }
        var tooltips = serikoTooltips[scopeID] ?? [:]
        if value.isEmpty {
            tooltips.removeValue(forKey: name)
        } else {
            tooltips[name] = value
        }
        serikoTooltips[scopeID] = tooltips
        return true
    }

    private func setSerikoCursor(key: String, value: String) -> Bool {
        guard let (scopeID, scopeTail) = PropertyAccess.indexed(key, prefix: "seriko.cursor.scope") else {
            return false
        }
        guard let listName = Self.cursorListKinds.first(where: { scopeTail.hasPrefix("\($0)(") }) else {
            return false
        }
        guard let (name, prop) = PropertyAccess.named(scopeTail, prefix: listName), prop == "path" else {
            return false
        }
        var byKind = serikoCursor[scopeID] ?? [:]
        var cursors = byKind[listName] ?? [:]
        if value.isEmpty {
            cursors.removeValue(forKey: name)
        } else {
            cursors[name] = value
        }
        // 空になった種別は削除し、scope ごと空なら除去（PROPERTY/1.0M: 空文字で定義削除）
        if cursors.isEmpty {
            byKind.removeValue(forKey: listName)
        } else {
            byKind[listName] = cursors
        }
        serikoCursor[scopeID] = byKind.isEmpty ? nil : byKind
        return true
    }
}
