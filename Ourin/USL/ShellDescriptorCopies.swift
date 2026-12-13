import Foundation

/// Some SAORI dictionaries adjust a shell's balloon offsets after a balloon
/// change and then ask for the same shell to be loaded again. Give FOPEN a
/// private file for that session. The installed shell is never overwritten.
final class ShellDescriptorCopies {
    private let root: URL
    private let lock = NSLock()
    private var directory: URL?
    private var copies = [String: String]()

    init(master: URL) {
        root = master.standardizedFileURL.resolvingSymlinksInPath()
    }

    deinit {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// Called only when a YAYA SAORI actually loads.
    func prepare() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        if directory != nil { return copies }
        let ghost = root.deletingLastPathComponent()
        guard ghost.lastPathComponent.lowercased() == "ghost" else { return [:] }
        let shell = ghost.deletingLastPathComponent().appendingPathComponent("shell", isDirectory: true)
        let fm = FileManager.default
        guard let shellPath = UkagakaModuleABI.physicalPath(for: shell),
              let package = UkagakaModuleABI.physicalPath(for: ghost.deletingLastPathComponent()),
              shellPath == package + "/shell",
              let folders = try? fm.contentsOfDirectory(at: shell, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        else { return [:] }
        let scratch = fm.temporaryDirectory.appendingPathComponent("Ourin-shell-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return [:] }
        directory = scratch
        var budget = 8 * 1024 * 1024
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if copies.count == 64 { break }
            let source = folder.appendingPathComponent("descript.txt")
            guard let path = UkagakaModuleABI.physicalPath(for: source),
                  path == shellPath + "/" + folder.lastPathComponent + "/descript.txt",
                  let info = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size <= min(1_048_576, budget) else { continue }
            let copy = scratch.appendingPathComponent("\(copies.count).txt")
            do {
                let data = try Data(contentsOf: source)
                guard data.count == size else { continue }
                try data.write(to: copy, options: .withoutOverwriting)
                guard let destination = UkagakaModuleABI.physicalPath(for: copy) else { continue }
                copies[path] = destination
                budget -= size
            } catch { continue }
        }
        return copies
    }

    func balloonSettings(for descriptor: URL) -> [String: String]? {
        guard let path = UkagakaModuleABI.physicalPath(for: descriptor) else { return nil }
        lock.lock()
        let copy = copies[path]
        lock.unlock()
        guard let copy else { return nil }
        let url = URL(fileURLWithPath: copy)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
              let fields = LegacyDescriptor.readDictionary(from: url) else { return nil }
        return fields.filter { $0.key.lowercased().contains(".balloon.") }
    }
}
