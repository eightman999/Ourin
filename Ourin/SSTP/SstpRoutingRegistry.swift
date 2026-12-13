import AppKit
import Foundation

struct SstpPackageNames: Sendable {
    let sakura: String
    let kero: String
    let ghost: String
    let shell: String
    let balloon: String
}

protocol SstpRoutingRegistry: Sendable {
    func matches(id: String?, receiverGhostName: String?) -> Bool
    func hasGhosts() -> Bool
    func contains(ghostName: String) -> Bool
    func allGhostNames() -> [String]
    func packageList(prefix: String, field: String, sessionID: String?) -> [String]
    func packageNames(sessionID: String?) -> SstpPackageNames?
    func runningTargets(includeUUID: Bool, includeWindow: Bool) -> [SstpGhostTarget]
}

struct LiveSstpRoutingRegistry: SstpRoutingRegistry {
    static let live = LiveSstpRoutingRegistry()

    func matches(id: String?, receiverGhostName: String?) -> Bool {
        SSTPOwnershipRegistry.shared.matches(id: id, receiverGhostName: receiverGhostName)
    }

    func runningTargets(includeUUID: Bool, includeWindow: Bool) -> [SstpGhostTarget] {
        let snapshot = { () -> [SstpGhostTarget] in
            guard let app = AppDelegate.resolve() else { return [] }
            let records = includeWindow ? app.collectFmoRecords() : []
            return app.allGhostManagers.compactMap { manager in
                guard !manager.didShutdown, let config = manager.ghostConfig else { return nil }
                let directory = manager.ghostURL.appendingPathComponent("ghost/master", isDirectory: true)
                let window = records.first { $0.id == manager.fmoID }?.hwnd
                return SstpGhostTarget(
                    sessionID: manager.sstpUniqueID, fmoID: manager.fmoID,
                    sakura: config.sakuraName, kero: config.keroName, name: config.name,
                    folder: manager.ghostURL.lastPathComponent,
                    uuid: includeUUID ? UkagakaPackageIdentity(directory: directory).uuid : nil,
                    visible: manager.characterWindows.values.contains { $0.isVisible && !$0.isMiniaturized },
                    hwnd: window.flatMap { UInt(exactly: $0) }
                )
            }
        }
        return Thread.isMainThread ? snapshot() : DispatchQueue.main.sync(execute: snapshot)
    }

    func packageList(prefix: String, field: String, sessionID: String?) -> [String] {
        let snapshot = { () -> [String] in
            let property = PropertyManager.shared
            let manager = AppDelegate.resolve()?.allGhostManagers.first {
                !$0.didShutdown && (sessionID == nil || $0.sstpUniqueID == sessionID)
            }
            guard sessionID == nil || manager != nil else { return [] }
            if let manager, prefix == "currentghost.shelllist", field == "name" || field == "uuid" {
                return GhostPropertyProvider.installedShells(for: manager).map {
                    field == "name" ? $0.shell.name : ($0.identity.uuid ?? "")
                }
            }
            func value(_ key: String) -> String {
                if let manager { return property.references(for: [key], from: manager).first ?? "" }
                return property.get(key) ?? ""
            }
            guard let count = Int(value("\(prefix).count")), count > 0 else { return [] }
            return (0..<count).map { value("\(prefix).index(\($0)).\(field)") }
        }
        return Thread.isMainThread ? snapshot() : DispatchQueue.main.sync(execute: snapshot)
    }

    func packageNames(sessionID: String?) -> SstpPackageNames? {
        let snapshot = { () -> SstpPackageNames? in
            guard let manager = AppDelegate.resolve()?.allGhostManagers.first(where: {
                !$0.didShutdown && (sessionID == nil || $0.sstpUniqueID == sessionID)
            }), let config = manager.ghostConfig else { return nil }
            return SstpPackageNames(sakura: config.sakuraName, kero: config.keroName ?? "",
                                    ghost: config.name, shell: manager.currentShellDisplayName,
                                    balloon: manager.balloonConfig?.name ?? "")
        }
        return Thread.isMainThread ? snapshot() : DispatchQueue.main.sync(execute: snapshot)
    }

    func hasGhosts() -> Bool {
        !runningGhosts().isEmpty || GhostRegistry.shared.hasEntries()
    }

    func contains(ghostName: String) -> Bool {
        let isRunning = runningGhosts().contains {
            $0.name.caseInsensitiveCompare(ghostName) == .orderedSame
                || $0.folderName.caseInsensitiveCompare(ghostName) == .orderedSame
        }
        return isRunning || GhostRegistry.shared.contains(name: ghostName)
    }

    func allGhostNames() -> [String] {
        // 起動中ゴースト（プライマリが先頭）→ GhostRegistry の登録分の順。名前の重複は除く。
        var names: [String] = []
        for name in runningGhosts().map({ $0.name }) + GhostRegistry.shared.allNames() {
            if !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                names.append(name)
            }
        }
        return names
    }

    /// 起動中ゴースト（プライマリ＋追加）の名前。`GhostRegistry` に登録する処理は本番コードに無いため、
    /// 宛先ゴーストの解決（`AppDelegate.resolveGhostManager`）と同じ AppDelegate の一覧を参照する。
    /// `ghostManager` / `additionalGhosts` はメインスレッドで更新され、SSTP はバックグラウンドの
    /// キューから呼ばれるため、メインへ同期で戻って読む（既にメインなら直接読む）。
    private func runningGhosts() -> [(name: String, folderName: String)] {
        let read: () -> [(name: String, folderName: String)] = {
            AppDelegate.resolve()?.runningGhostRoutingNames() ?? []
        }
        if Thread.isMainThread {
            return read()
        }
        return DispatchQueue.main.sync(execute: read)
    }
}

/// Immutable snapshot of one running session. A package UUID identifies the
/// content, never the owner of a request or a particular running instance.
struct SstpGhostTarget: Sendable {
    static let sessionHeader = "Ourin-SSTP-Resolved-Session"
    let sessionID: String
    let fmoID: String
    let sakura: String
    let kero: String?
    let name: String
    let folder: String
    let uuid: String?
    let visible: Bool
    let hwnd: UInt?

    func owns(_ raw: String?) -> Bool {
        guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return false }
        return id == sessionID || id == fmoID
    }
}

struct SstpGhostRoute: Sendable {
    var receiver: SstpGhostTarget?
    var primary: SstpGhostTarget?
    private var selectedByUUID: [String: SstpGhostTarget] = [:]

    init() {}

    init?(request: SSTPRequest, registry: SstpRoutingRegistry) {
        let name = request.receiverGhostName.map { $0.removingPercentEncoding ?? $0 }
        let uuid = request.receiverGhostUUID
        let hasWindow = request.headerValue("ReceiverGhostHWnd") != nil
        let uuidName = name.map(UkagakaPackageIdentity.isUUID) == true
        let usesUUID = uuid != nil || uuidName || request.headerEntries.contains {
            $0.key.lowercased() == "ifghost" && UkagakaPackageIdentity.isUUID($0.value.trimmingCharacters(in: .whitespaces))
        }
        guard name != nil || hasWindow || usesUUID else { return }
        let targets = registry.runningTargets(includeUUID: usesUUID, includeWindow: hasWindow)
        primary = targets.first
        for target in targets {
            guard let key = target.uuid else { continue }
            if selectedByUUID[key] == nil || (target.visible && selectedByUUID[key]?.visible == false) {
                selectedByUUID[key] = target
            }
        }
        // UKADOC: HWnd → UUID → Name, stopping at the first successful match.
        if let hwnd = request.receiverGhostHWnd, hwnd != 0 {
            receiver = targets.first { $0.hwnd == hwnd }
        }
        if receiver == nil, let uuid, UkagakaPackageIdentity.isUUID(uuid) {
            receiver = selectedByUUID[uuid]
        }
        if receiver == nil, let name {
            receiver = targets.first { $0.sakura.caseInsensitiveCompare(name) == .orderedSame }
                ?? targets.first { $0.name.caseInsensitiveCompare(name) == .orderedSame ||
                    $0.folder.caseInsensitiveCompare(name) == .orderedSame }
            if receiver == nil, uuidName { receiver = selectedByUUID[name] }
        }
        // Preserve the legacy name-only registry when no live sessions are
        // available (including its 512 status). Never relax a UUID/window.
        if receiver == nil && (hasWindow || uuid != nil || uuidName || (name != nil && !targets.isEmpty)) {
            return nil
        }
    }

    func matches(uuid: String, sessionID: String?) -> Bool {
        guard let sessionID else { return false }
        return selectedByUUID[uuid]?.sessionID == sessionID
    }

    func allows(sessionID: String) -> Bool {
        receiver == nil || receiver?.sessionID == sessionID
    }
}

extension SstpRoutingRegistry {
    func packageNames(sessionID: String?) -> SstpPackageNames? { nil }
    func packageList(prefix: String, field: String, sessionID: String?) -> [String] { [] }
    func runningTargets(includeUUID: Bool, includeWindow: Bool) -> [SstpGhostTarget] { [] }
}
