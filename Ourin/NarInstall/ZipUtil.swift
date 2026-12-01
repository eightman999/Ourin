// Ourin/NarInstall/ZipUtil.swift
import Foundation

enum ZipUtil {
    /// Files and directories to ignore when creating NAR archives or extracting DAU files
    /// Per SSP/ukagaka specifications: https://ssp.shillest.net/ukadoc/manual/
    static let ignoredFiles: Set<String> = [
        "desktop.ini",     // Windows folder settings
        "thumbs.db",       // Windows thumbnail cache
        "folder.htt",      // Windows folder customization
        "mscreate.dir",    // Windows Media Player cache
        ".DS_Store",       // macOS folder metadata
        "_CATALOG.VIX"     // Windows catalog index
    ]

    static let ignoredDirectories: Set<String> = [
        "profile",         // SSP profile data (user-specific, should not be archived)
        "var",             // SSP variable data (runtime state)
        "__MACOSX",        // macOS resource fork metadata
        "XtraStuf.mac"     // Stuffit Expander metadata
    ]

    /// Check if a file should be ignored during NAR/DAU operations
    static func shouldIgnore(fileName: String) -> Bool {
        return ignoredFiles.contains(fileName)
    }

    /// Check if a directory should be ignored during NAR/DAU operations
    static func shouldIgnore(directoryName: String) -> Bool {
        return ignoredDirectories.contains(directoryName)
    }

    /// Check if a path contains any ignored directory components
    static func pathContainsIgnoredDirectory(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        return components.contains { ignoredDirectories.contains($0) }
    }
    /// 解凍先は空ディレクトリであること。/usr/bin/ditto を利用（10.15+ 標準で利用可）
    static func extractZip(_ zipURL: URL, to dst: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        task.arguments = ["-x", "-k", zipURL.path, dst.path]
        let pipe = Pipe()
        task.standardError = pipe
        try task.run()
        task.waitUntilExit()
        if task.terminationStatus != 0 {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let err = String(data: data, encoding: .utf8) ?? "unknown"
            throw NarInstaller.Error.unzipFailed(err)
        }

        // Windows形式のパス区切り文字（バックスラッシュ）を含むファイルを正規化
        try normalizeWindowsPaths(at: dst)
    }

    /// Windows形式のパス（バックスラッシュ区切り）を含むファイルを、正しいディレクトリ構造に変換
    private static func normalizeWindowsPaths(at root: URL) throws {
        let fm = FileManager.default
        let rootPath = root.resolvingSymlinksInPath().path
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]

        func merge(_ source: URL, into target: URL) throws {
            let sourceValues = try source.resourceValues(forKeys: keys)
            guard !((sourceValues.isSymbolicLink) ?? false),
                  isWithinRoot(target.resolvingSymlinksInPath().path, root: rootPath),
                  target.resolvingSymlinksInPath().path != rootPath else {
                throw NarInstaller.Error.zipSlipDetected(target.path)
            }
            if fm.fileExists(atPath: target.path) {
                let targetValues = try target.resourceValues(forKeys: keys)
                guard sourceValues.isDirectory == true, targetValues.isDirectory == true,
                      targetValues.isSymbolicLink != true else {
                    throw NarInstaller.Error.unzipFailed("Conflicting Windows archive paths: \(target.lastPathComponent)")
                }
                for child in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                    try merge(child, into: target.appendingPathComponent(child.lastPathComponent))
                }
                try fm.removeItem(at: source) // the merged source directory is now empty
            } else {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: source, to: target)
            }
        }

        func walk(_ directory: URL) throws {
            let entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
                .sorted { $0.lastPathComponent.count < $1.lastPathComponent.count }
            for source in entries where source.lastPathComponent.contains("\\") {
                let normalized = source.lastPathComponent.replacingOccurrences(of: "\\", with: "/")
                let parts = normalized.split(separator: "/").filter { $0 != "." }
                // Some Windows NARs include a single, empty root-directory marker.
                if parts.isEmpty {
                    let values = try source.resourceValues(forKeys: keys)
                    let emptyDirectory: Bool
                    if values.isDirectory == true { emptyDirectory = try fm.contentsOfDirectory(atPath: source.path).isEmpty }
                    else { emptyDirectory = false }
                    // ditto represents some DOS directory markers as empty regular files.
                    let emptyFile = values.isRegularFile == true && values.fileSize == 0
                    guard values.isSymbolicLink != true, emptyDirectory || emptyFile else {
                        throw NarInstaller.Error.zipSlipDetected(source.path)
                    }
                    try fm.removeItem(at: source)
                    continue
                }
                guard !normalized.hasPrefix("/"), !parts.contains(".."),
                      !parts.first!.contains(":"), !normalized.contains("\0") else {
                    throw NarInstaller.Error.zipSlipDetected(source.path)
                }
                let target = directory.appendingPathComponent(parts.joined(separator: "/"))
                if normalized.hasSuffix("/") {
                    let values = try source.resourceValues(forKeys: keys)
                    if values.isDirectory != true {
                        guard values.isSymbolicLink != true, values.isRegularFile == true, values.fileSize == 0 else {
                            throw NarInstaller.Error.unzipFailed("Invalid Windows directory marker")
                        }
                        // DOS directory attributes can be lost by ditto for backslash names.
                        try fm.removeItem(at: source)
                        try fm.createDirectory(at: source, withIntermediateDirectories: false)
                    }
                }
                try merge(source, into: target)
            }
            for child in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                let values = try child.resourceValues(forKeys: keys)
                if values.isDirectory == true, values.isSymbolicLink != true {
                    guard isWithinRoot(child.resolvingSymlinksInPath().path, root: rootPath) else {
                        throw NarInstaller.Error.zipSlipDetected(child.path)
                    }
                    try walk(child)
                }
            }
        }
        try walk(root)
    }

    /// Zip Slip 対策：dst 内へのコピー時に、正規化した最終パスが必ずターゲット配下であることを確認
    static func secureCopyTree(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)
        guard let enumerator = fm.enumerator(at: src, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles], errorHandler: nil) else { return }

        // enumerator の返す URL は /var → /private/var のように実体パスへ解決されることがあり、
        // 文字列置換による相対パス計算が壊れる（結果が <dst>/private/... へずれる）。
        // 基準側・列挙側の双方を resolvingSymlinksInPath で正規化してから比較する。
        let srcBase = src.resolvingSymlinksInPath().path
        let resolvedDestination = dst.resolvingSymlinksInPath()
        let dstBase = resolvedDestination.path

        for case let fileURL as URL in enumerator {
            let fileName = fileURL.lastPathComponent
            let resolvedFilePath = fileURL.resolvingSymlinksInPath().path
            guard isWithinRoot(resolvedFilePath, root: srcBase) else { continue }
            let relative = String(resolvedFilePath.dropFirst(srcBase.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))

            // Skip ignored files
            if shouldIgnore(fileName: fileName) {
                continue
            }

            // Skip ignored directories and paths containing them
            if shouldIgnore(directoryName: fileName) || pathContainsIgnoredDirectory(relative) {
                continue
            }

            // シンボリックリンクは無視
            let vals = try fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if vals.isSymbolicLink == true { continue }

            // Foundation may keep a filesystem alias on a path whose leaf does not exist.
            // Resolve the deepest existing ancestor before appending new components.
            let target = resolvedDestination.appendingPathComponent(relative, isDirectory: vals.isDirectory == true)
            let resolved = try resolveCopyDestination(target, within: resolvedDestination, using: fm)
            guard isWithinRoot(resolved.path, root: dstBase) else {
                throw NarInstaller.Error.zipSlipDetected(target.path)
            }
            if vals.isDirectory == true {
                try fm.createDirectory(at: resolved, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: resolved.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: resolved.path) { try fm.removeItem(at: resolved) }
                try fm.copyItem(at: fileURL, to: resolved)
            }
        }
    }

    private static func resolveCopyDestination(_ target: URL, within root: URL, using fm: FileManager) throws -> URL {
        var ancestor = target
        var newComponents: [String] = []
        while ancestor.path != root.path &&
            (try? fm.attributesOfItem(atPath: ancestor.path)) == nil {
            newComponents.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        let resolved = ancestor.resolvingSymlinksInPath()
        guard isWithinRoot(resolved.path, root: root.path) else {
            throw NarInstaller.Error.zipSlipDetected(target.path)
        }
        if (try? fm.attributesOfItem(atPath: resolved.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw NarInstaller.Error.zipSlipDetected(target.path)
        }
        return newComponents.reversed().reduce(resolved) { $0.appendingPathComponent($1) }
    }

    private static func isWithinRoot(_ candidate: String, root: String) -> Bool {
        let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        return candidate == normalizedRoot || candidate.hasPrefix(normalizedRoot + "/")
    }
}
