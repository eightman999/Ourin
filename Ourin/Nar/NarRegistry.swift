import Foundation

/// A structure to represent a found NAR package component.
struct NarPackageItem: Identifiable, Hashable {
    let id = UUID()
    let type: String
    let name: String
    let path: URL
}

/// Discovers installed NAR packages (ghosts, balloons, etc.) from the file system.
class NarRegistry {
    /// A shared singleton instance for easy access.
    static let shared = NarRegistry()

    private let fileManager = FileManager.default
    private let installLock = NSLock()
    private var recentInstallations: [String: URL] = [:]

    /// SSP's lastinstalled is process-local. Store the actual destinations so
    /// that a shell for another ghost cannot select a namesake in this one.
    func recordInstallation(_ objects: [NarInstalledObject]) {
        installLock.withLock {
            for object in objects where ["ghost", "balloon", "shell", "plugin"].contains(object.identifier) {
                recentInstallations[object.identifier] = URL(fileURLWithPath: object.path, isDirectory: true)
            }
        }
    }

    func lastInstalled(_ type: String) -> URL? {
        installLock.withLock { recentInstallations[type] }
    }

    /// Look up directory names first, then display names and finally UUID.
    /// Resolve everything against the inventory, never as a user-supplied path.
    func ghost(matching name: String) -> NarPackageItem? {
        let identifier = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else { return nil }
        let items = installedItems(ofType: "ghost").sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if identifier.caseInsensitiveCompare("lastinstalled") == .orderedSame {
            guard let latest = lastInstalled("ghost") else { return nil }
            return items.first { UkagakaPackageIdentity.samePath($0.path.path, latest.path) }
        }
        if let exact = items.first(where: { $0.name == identifier }) { return exact }
        if let folder = items.first(where: { $0.name.caseInsensitiveCompare(identifier) == .orderedSame }) {
            return folder
        }
        let checkUUID = UkagakaPackageIdentity.isUUID(identifier)
        var uuidMatch: NarPackageItem?
        for item in items {
            let url = item.path.appendingPathComponent("ghost/master/descript.txt")
            guard let descriptor = LegacyDescriptor.readDictionary(from: url) else { continue }
            if ["name", "sakura.name"].contains(where: {
                descriptor[$0]?.caseInsensitiveCompare(identifier) == .orderedSame
            }) { return item }
            if checkUUID, uuidMatch == nil, UkagakaPackageIdentity(descriptor: descriptor).uuid == identifier {
                uuidMatch = item
            }
        }
        return uuidMatch
    }

    /// Returns the base directory where NAR packages are installed.
    /// - Throws: An error if the base directory cannot be determined.
    /// - Returns: The URL of the base directory.
    func baseDirectory() throws -> URL {
        return try OurinPaths.baseDirectory()
    }

    /// Fetches all installed items of a specific type (e.g., "ghost", "balloon").
    /// - Parameter type: The category of package to look for.
    /// - Returns: An array of `NarPackageItem` for the given type.
    func installedItems(ofType type: String) -> [NarPackageItem] {
        guard let base = try? baseDirectory() else {
            return []
        }

        let directory = base.appendingPathComponent(type, isDirectory: true)
        guard let children = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }

        var items: [NarPackageItem] = []
        for childURL in children {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: childURL.path, isDirectory: &isDirectory), isDirectory.boolValue {
                items.append(NarPackageItem(type: type, name: childURL.lastPathComponent, path: childURL))
            }
        }
        return items
    }

    /// A convenience method to get the names of all installed ghosts.
    /// - Returns: An array of strings containing the names of the ghosts.
    func installedGhosts() -> [String] {
        return installedItems(ofType: "ghost").map { $0.name }
    }

    /// Returns the next installed ghost in the stable, user-visible order.
    /// `\_+` and `change,ghost,sequential` use this rule rather than the random
    /// boot path.  Keeping the rule pure makes the ordering independently testable.
    static func sequentialGhostName(items: [NarPackageItem], currentName: String?) -> String? {
        let sorted = items.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        guard !sorted.isEmpty else { return nil }

        guard let currentName,
              let currentIndex = sorted.firstIndex(where: {
                  $0.name.caseInsensitiveCompare(currentName) == .orderedSame
              }) else {
            return sorted.first?.name
        }

        guard sorted.count > 1 else { return nil }
        return sorted[(currentIndex + 1) % sorted.count].name
    }

    /// A convenience method to get the names of all installed shells for a given ghost.
    /// - Parameter ghostName: The name of the ghost to look for shells in.
    /// - Returns: An array of strings containing the names of the shells.
    func installedShells(for ghostName: String) -> [String] {
        if let ghost = installedItems(ofType: "ghost").first(where: { $0.name == ghostName }) {
            let shellRoot = ghost.path.appendingPathComponent("shell", isDirectory: true)
            if let entries = try? fileManager.contentsOfDirectory(
                at: shellRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                let names = entries.compactMap { url -> String? in
                    guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
                          values.isDirectory == true else { return nil }
                    return url.lastPathComponent
                }
                if !names.isEmpty {
                    return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                }
            }
        }

        // 外部インストールされたグローバル shell は従来どおり利用する。
        return installedItems(ofType: "shell")
            .map { $0.name }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// A convenience method to get the names of all installed balloons.
    /// - Returns: An array of strings containing the names of the balloons.
    func installedBalloons() -> [String] {
        return installedItems(ofType: "balloon").map { $0.name }
    }
}
