import CryptoKit
import Foundation

/// SSP 2.9.35, UKADOC list_propertysystem "uuid". This is a lookup key,
/// independent of a plugin's id or the SHA-256 used to approve executable code.
struct UkagakaPackageIdentity: Equatable, Sendable {
    let uuid: String?
    let uuidBase: String?
    let metainfo: String?
    let githubrepo: String?

    enum Field: String {
        case uuid, uuidBase = "uuid_base", metainfo, githubrepo
    }

    func value(for field: Field) -> String? {
        switch field {
        case .uuid: return uuid
        case .uuidBase: return uuidBase
        case .metainfo: return metainfo
        case .githubrepo: return githubrepo
        }
    }

    init(descriptor: [String: String]) {
        func value(_ key: String) -> String? {
            guard let raw = descriptor[key], !raw.isEmpty else { return nil }
            return raw
        }
        metainfo = value("metainfo")
        githubrepo = value("githubrepo")
        let suffix = descriptor["uuid_base"]
        uuidBase = suffix
        // Never resolve redirects, normalize URL suffixes, or ask the running
        // SHIORI for homeurl. The exact descriptor bytes after decoding matter.
        let source = metainfo ?? githubrepo.flatMap(Self.githubMetainfoURL)
            ?? value("homeurl") ?? value("name")
        uuid = source.map { text in
            let bytes = Data((text + (suffix ?? "")).utf8)
            return Data(Insecure.MD5.hash(data: bytes)).base64EncodedString()
        }
    }

    /// Pass the directory containing descript.txt (ghost/master for a ghost).
    init(directory: URL) {
        guard directory.isFileURL, (directory.host ?? "").isEmpty else {
            self.init(descriptor: [:])
            return
        }
        self.init(descriptor: LegacyDescriptor.readDictionary(
            from: directory.appendingPathComponent("descript.txt")
        ) ?? [:])
    }

    static func isUUID(_ value: String) -> Bool {
        let bytes = value.utf8
        return bytes.count == 24 && value.hasSuffix("==") && bytes.prefix(22).allSatisfy {
            switch $0 {
            case 65...90, 97...122, 48...57, 43, 47: return true
            default: return false
            }
        }
    }

    static func matches(_ identifier: String, directory: URL) -> Bool {
        isUUID(identifier) && Self(directory: directory).uuid == identifier
    }

    /// Name lookups are case insensitive in some SSP commands, but Base64 is not.
    static func lookupKey(_ value: String) -> String {
        isUUID(value) ? value : value.lowercased()
    }

    /// FileManager can enumerate /private/var/... even when the package was
    /// installed under /var/.... Compare only known macOS aliases. Never resolve
    /// a path supplied by a script or probe it on the filesystem.
    static func samePath(_ registered: String?, _ identifier: String) -> Bool {
        guard let registered, !registered.isEmpty else { return false }
        if registered == identifier { return true }
        guard registered.hasPrefix("/"), identifier.hasPrefix("/") else { return false }
        func localPath(_ path: String) -> Substring {
            if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
                return path.dropFirst("/private".count)
            }
            return path[...]
        }
        return localPath(registered) == localPath(identifier)
    }

    private static func githubMetainfoURL(_ repo: String) -> String? {
        guard let url = URLComponents(string: repo),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 2 else { return nil }
        let owner = parts[0]
        let project = parts[1].hasSuffix(".git") ? parts[1].dropLast(4) : parts[1]
        guard !project.isEmpty, project != ".", project != "..", owner != ".", owner != ".." else { return nil }
        return "https://raw.githubusercontent.com/\(owner)/\(project)/master/.ukagaka/"
    }
}
