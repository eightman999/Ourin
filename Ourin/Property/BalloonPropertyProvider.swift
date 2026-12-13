import Foundation

/// Represents a balloon entry.
public struct Balloon {
    public let name: String
    public let path: String
    public let craftmanw: String
    public let craftmanurl: String

    public init(name: String, path: String, craftmanw: String = "", craftmanurl: String = "") {
        self.name = name
        self.path = path
        self.craftmanw = craftmanw
        self.craftmanurl = craftmanurl
    }

    var packageIdentity: UkagakaPackageIdentity? { PropertyAccess.identity(at: path) }

    init(directory: URL) {
        let info = LegacyDescriptor.readDictionary(from: directory.appendingPathComponent("descript.txt"))
        self.init(name: info?["name"] ?? directory.lastPathComponent, path: directory.path + "/",
                  craftmanw: info?["craftmanw"] ?? info?["craftman"] ?? "",
                  craftmanurl: info?["craftmanurl"] ?? "")
    }
}

/// Balloon scope data for current balloon display.
public struct BalloonScopeData {
    public let count: Int
    public let num: Int
    public let validWidth: Int
    public let validWidthInitial: Int
    public let validHeight: Int
    public let validHeightInitial: Int
    public let lines: Int
    public let linesInitial: Int
    public let basePosX: Int
    public let basePosY: Int
    public let charWidth: Int
    public let scaling: String?

    public init(count: Int = 0, num: Int = 0, validWidth: Int = 0, validWidthInitial: Int = 0,
                validHeight: Int = 0, validHeightInitial: Int = 0, lines: Int = 0, linesInitial: Int = 0,
                basePosX: Int = 0, basePosY: Int = 0, charWidth: Int = 0,
                scaling: String? = nil) {
        self.count = count
        self.num = num
        self.validWidth = validWidth
        self.validWidthInitial = validWidthInitial
        self.validHeight = validHeight
        self.validHeightInitial = validHeightInitial
        self.lines = lines
        self.linesInitial = linesInitial
        self.basePosX = basePosX
        self.basePosY = basePosY
        self.charWidth = charWidth
        self.scaling = scaling
    }
}

/// Provides balloon-related properties such as `balloonlist.*` and `currentghost.balloon.*`.
final class BalloonPropertyProvider: PropertyProvider {
    enum Mode {
        case balloonlist
        case currentBalloon
    }

    private let mode: Mode
    private let balloons: [Balloon]
    private var currentBalloonIndex: Int
    private var scopeData: [Int: BalloonScopeData]
    /// 実行中 GhostManager の実効倍率。nil の場合は scopeData の静的値へフォールバックする。
    private var liveScopeScalingProvider: ((Int) -> String?)?

    init(mode: Mode, balloons: [Balloon] = [], currentBalloonIndex: Int = 0,
         scopeData: [Int: BalloonScopeData] = [:],
         scopeScalingProvider: ((Int) -> String?)? = nil) {
        self.mode = mode
        self.balloons = balloons
        self.currentBalloonIndex = currentBalloonIndex
        self.scopeData = scopeData
        self.liveScopeScalingProvider = scopeScalingProvider
    }

    /// 実行中の GhostManager と倍率プロパティを接続する。
    func setScopeScalingProvider(_ provider: @escaping (Int) -> String?) {
        liveScopeScalingProvider = provider
    }

    func get(key: String) -> String? {
        switch mode {
        case .balloonlist:
            return balloonlist(key: key)
        case .currentBalloon:
            return currentBalloon(key: key)
        }
    }

    // MARK: - balloonlist
    func listValue(_ key: String, for manager: GhostManager) -> String? {
        if let value = balloonlist(key: key) { return value }
        // The startup snapshot can predate a NAR install. Resolve display
        // names exactly as change,balloon does, including ghost-local skins.
        guard let (name, prop) = PropertyAccess.named(key, requiresDot: true),
              UkagakaPackageIdentity.isUUID(name) || (!name.contains("/") && !name.contains("\\")),
              let directory = manager.resolveBalloonDirectory(named: name) else { return nil }
        return getBalloonProperty(Balloon(directory: directory), prop: prop)
    }

    private func balloonlist(key: String) -> String? {
        if key == "count" {
            return String(balloons.count)
        }

        // balloonlist(name/path).property
        if let (identifier, prop) = PropertyAccess.named(key) {
            if let balloon = findBalloon(by: identifier) {
                let idx = balloons.firstIndex { $0.name == balloon.name && $0.path == balloon.path }
                return getBalloonProperty(balloon, prop: prop, index: idx)
            }
        }

        // balloonlist.index(n).property
        if let (index, prop) = PropertyAccess.indexed(key) {
            guard balloons.indices.contains(index) else { return nil }
            return getBalloonProperty(balloons[index], prop: prop, index: index)
        }

        return nil
    }

    // MARK: - currentghost.balloon
    func currentValue(_ key: String, for manager: GhostManager) -> String? {
        if let field = UkagakaPackageIdentity.Field(rawValue: key) {
            guard let directory = manager.activeBalloonDirectoryURL else { return nil }
            let identity = UkagakaPackageIdentity(directory: directory)
            return identity.value(for: field)
        }
        switch key {
        case "name": return manager.balloonConfig?.name
        case "path": return manager.activeBalloonDirectoryURL.map { $0.path + "/" }
        default: break
        }
        guard let (scope, prop) = PropertyAccess.indexed(key, prefix: "scope") else { return nil }
        switch prop {
        case "scaling": return manager.propertyBalloonScopeScaling(for: scope)
        case "char_width":
            guard scope == 0 || scope == 1 || manager.characterViewModels[scope] != nil ||
                    manager.balloonViewModels[scope] != nil else { return nil }
            // The balloon may not have painted its first line yet. Use the
            // same default font size as getBalloonVM without creating a window.
            let height = manager.balloonViewModels[scope]?.fontSize ?? CGFloat(manager.balloonConfig?.fontHeight ?? 12)
            guard let width = Int(exactly: (height / 2).rounded()), width > 0 else { return nil }
            return String(width)
        default: return currentBalloon(key: key)
        }
    }

    private func currentBalloon(key: String) -> String? {
        if balloons.indices.contains(currentBalloonIndex), !key.hasPrefix("scope(") {
            return getBalloonProperty(balloons[currentBalloonIndex], prop: key, index: currentBalloonIndex)
        }
        // balloon.scope(n).property
        guard let (scopeId, prop) = PropertyAccess.indexed(key, prefix: "scope") else { return nil }
        if prop == "scaling", let liveScopeScalingProvider {
            return liveScopeScalingProvider(scopeId)
        }
        guard let data = scopeData[scopeId] else { return nil }
        return getScopeProperty(data, prop: prop)
    }

    // MARK: - Helpers

    private func getBalloonProperty(_ balloon: Balloon, prop: String, index: Int? = nil) -> String? {
        if let field = UkagakaPackageIdentity.Field(rawValue: prop) {
            return balloon.packageIdentity?.value(for: field)
        }
        switch prop {
        case "name":
            return balloon.name
        case "path":
            return balloon.path
        case "craftmanw":
            return balloon.craftmanw
        case "craftmanurl":
            return balloon.craftmanurl
        case "index":
            return index.map(String.init)
        default:
            return nil
        }
    }

    private func getScopeProperty(_ scope: BalloonScopeData, prop: String) -> String? {
        switch prop {
        case "count":
            return String(scope.count)
        case "num":
            return String(scope.num)
        case "validwidth":
            return String(scope.validWidth)
        case "validwidth.initial":
            return String(scope.validWidthInitial)
        case "validheight":
            return String(scope.validHeight)
        case "validheight.initial":
            return String(scope.validHeightInitial)
        case "lines":
            return String(scope.lines)
        case "lines.initial":
            return String(scope.linesInitial)
        case "basepos.x":
            return String(scope.basePosX)
        case "basepos.y":
            return String(scope.basePosY)
        case "char_width":
            return String(scope.charWidth)
        case "scaling":
            return scope.scaling
        default:
            return nil
        }
    }

    private func findBalloon(by identifier: String) -> Balloon? {
        if let named = balloons.first(where: { b in
            b.name == identifier || b.path == identifier ||
                b.path.split(separator: "/").last.map(String.init) == identifier
        }) { return named }
        guard UkagakaPackageIdentity.isUUID(identifier) else { return nil }
        return balloons.first { $0.packageIdentity?.uuid == identifier }
    }
}
