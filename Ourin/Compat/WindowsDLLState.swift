import CryptoKit
import Darwin
import Foundation

/// No filename, path or handle from the guest is ever used as a host path.
/// Keep Shared Value, SHIORI and plugin database stores in separate domains.
final class WindowsDLLState {
    static let limit = 4 * 1024 * 1024
    private enum Problem: Error { case unsafeFile, conflict, storage }
    static func databaseName(_ input: String) -> String? {
        let bytes = input.utf8
        guard (4...67).contains(bytes.count), bytes.allSatisfy({ $0 < 128 }),
              input.lowercased().hasSuffix(".db") else { return nil }
        func alphanumeric(_ c: UInt8) -> Bool {
            (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
        }
        guard let first = bytes.first, alphanumeric(first),
              bytes.dropLast(3).allSatisfy({ alphanumeric($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return input.lowercased()
    }

    enum Kind: Equatable {
        case sharedValue, yaya, satori
        case pluginDatabase(String)

        var wireFlag: UInt8 {
            switch self {
            case .sharedValue: return 1
            case .yaya, .satori: return 4
            case .pluginDatabase: return 64
            }
        }

        var databaseName: String? {
            guard case .pluginDatabase(let value) = self else { return nil }
            return WindowsDLLState.databaseName(value)
        }

        func storageName(module: URL, digest: Data) throws -> String {
            let scope: Data
            switch self {
            case .sharedValue: scope = Data()
            case .yaya, .satori: scope = Data("SHIORI\0".utf8)
            case .pluginDatabase:
                guard let databaseName else { throw Problem.storage }
                scope = Data("PLUGIN-DB\0\(databaseName)\0".utf8)
            }
            let key = SHA256.hash(data: scope + Data(module.path.utf8) + digest)
            return key.map { String(format: "%02x", $0) }.joined() + ".dat"
        }

        var reservedNames: Set<String> {
            switch self {
            case .sharedValue: return ["values.dat"]
            case .pluginDatabase:
                guard let databaseName else { return [] }
                return [databaseName, databaseName + "-journal", databaseName + "-shm", databaseName + "-wal"]
            case .yaya:
                return ["yaya_variable.cfg", "yaya_variable.cfg.ays", "aya_variable.cfg", "aya_variable.cfg.ays",
                        "aya5_variable.cfg", "aya5_variable.cfg.ays"]
            case .satori:
                return ["satori_savedata.txt", "satori_savedata.sat", "satori_savedata.tmp",
                        "satori_savebackup.txt", "satori_savebackup.sat"]
            }
        }

        /// OSV1 carries numeric slots only, ascending with no duplicates.
        /// Check both the framing and digest before replacing a previously good save.
        func accepts(_ bytes: Data) -> Bool {
            guard !bytes.isEmpty, bytes.count <= WindowsDLLState.limit else { return false }
            guard self != .sharedValue else { return true }
            if case .pluginDatabase = self {
                guard databaseName != nil, bytes.count >= 4 + 512 + 32,
                      bytes.starts(with: "ODB1".utf8) else { return false }
                let body = bytes.dropLast(32)
                let db = body.dropFirst(4)
                let start = db.startIndex
                guard db.starts(with: "SQLite format 3\0".utf8),
                      db[start + 18] == 1, db[start + 19] == 1 else { return false }
                let size = Int(db[start + 16]) << 8 | Int(db[start + 17])
                let page = size == 1 ? 65_536 : size
                let count = db[(start + 28)..<(start + 32)].reduce(0) { ($0 << 8) | Int($1) }
                return (512...65_536).contains(page) && page.nonzeroBitCount == 1
                    && db.count.isMultiple(of: page) && count == db.count / page
                    && SHA256.hash(data: body).elementsEqual(bytes.suffix(32))
            }
            guard bytes.count > 4 + 5 + 32, bytes.starts(with: "OSV1".utf8) else { return false }
            let body = bytes.dropLast(32)
            guard SHA256.hash(data: body).elementsEqual(bytes.suffix(32)) else { return false }
            let slots = self == .yaya ? 1...6 : 7...10
            var offset = body.startIndex + 4
            var previous = 0
            var hasPrimary = false
            while offset < body.endIndex {
                guard body.endIndex - offset >= 5 else { return false }
                let slot = Int(body[offset])
                guard slots.contains(slot), slot > previous else { return false }
                let size = body[(offset + 1)..<(offset + 5)].reversed().reduce(0) { ($0 << 8) | Int($1) }
                offset += 5
                guard size > 0, size <= body.endIndex - offset else { return false }
                offset += size
                if slot <= 8 { hasPrimary = true }
                previous = slot
            }
            return hasPrimary
        }
    }

    let kind: Kind
    let url: URL
    private let directory: Int32
    private let name: String
    private(set) var saved: Data?

    init(module: URL, digest: Data, kind: Kind = .sharedValue) throws {
        self.kind = kind
        name = try kind.storageName(module: module, digest: digest)
        let base: URL
        if GhostManager.isRunningUnderTests || ProcessInfo.processInfo.environment["OURIN_TEST_BASE_DIR"] != nil {
            base = try OurinPaths.baseDirectory()
        } else {
            base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        }
        guard let path = UkagakaModuleABI.physicalPath(for: base) else { throw Problem.storage }
        let root = Darwin.open(path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard root >= 0 else { throw Problem.storage }
        defer { Darwin.close(root) }
        let folder = "Ourin-WindowsDLL-Data"
        guard mkdirat(root, folder, 0o700) == 0 || errno == EEXIST else { throw Problem.storage }
        let fd = openat(root, folder, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Problem.storage }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            Darwin.close(fd)
            throw Problem.unsafeFile
        }
        directory = fd
        url = URL(fileURLWithPath: path).appendingPathComponent(folder).appendingPathComponent(name)
        saved = try read()
    }

    deinit { Darwin.close(directory) }

    private func read() throws -> Data? {
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Problem.storage }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid(),
              info.st_size > 0, info.st_size <= Self.limit,
              let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                  .read(upToCount: Int(info.st_size) + 1),
              bytes.count == info.st_size, kind.accepts(bytes) else { throw Problem.unsafeFile }
        return bytes
    }

    func save(_ bytes: Data) throws {
        guard kind.accepts(bytes) else { throw Problem.storage }
        if bytes == saved { return }
        // Check the prior bytes under an advisory directory lock so two
        // independent Ourin instances cannot silently replace a newer save.
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Problem.conflict }
        defer { flock(directory, LOCK_UN) }
        guard try read() == saved else { throw Problem.conflict }
        let temp = UUID().uuidString + ".tmp"
        let fd = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem.storage }
        defer { Darwin.close(fd); unlinkat(directory, temp, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: bytes)
        guard fsync(fd) == 0, renameatx_np(directory, temp, directory, name, saved == nil ? UInt32(RENAME_EXCL) : 0) == 0
        else { throw Problem.storage }
        saved = bytes
    }
}
