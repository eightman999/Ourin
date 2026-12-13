import Foundation

/// Invoked by main.swift before OurinApp.main(). Do not initialize a live
/// GhostManager here: it binds the global runtime and loads user preferences.
final class OfflineSurfaceDump {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = "--offline-dump: " + message }
    }
    private let ghost: URL
    private var surfaceOptions: OfflineSurfaceDumpOptions
    private let options: [String: String]
    let scope: Int
    private let output: URL
    private let prefix: String
    private let logURL: URL?
    private var ids = Set<Int>()
    private var singles = Set<Int>()
    private var name = ""
    private var status: Int32 = 0
    private var rows: [String] = []
    private var written = 0
    private var remainingPixels = 128_000_000

    init(arguments: [String], cwd: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)) throws {
        guard let folder = arguments.first, !folder.isEmpty, !folder.hasPrefix("--") else {
            throw Failure("expected a ghost folder")
        }
        var args = arguments.dropFirst().makeIterator()
        var values: [String: String] = [:]
        let allowed = ["shell", "scope", "surface-list", "output-dir", "output-prefix", "error-log", "animation", "bind", "surface-option"]
        while let arg = args.next() {
            let pair = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0].dropFirst(7))
            guard arg.hasPrefix("--dump-"), allowed.contains(key), values[key] == nil,
                  let value = pair.count == 2 ? String(pair[1]) : args.next(),
                  !value.hasPrefix("--"), !value.isEmpty || key == "output-prefix" else {
                throw Failure("unsupported, incomplete or duplicate option: \(arg)")
            }
            values[key] = value
        }
        func path(_ value: String, directory: Bool) -> URL {
            URL(fileURLWithPath: value, isDirectory: directory, relativeTo: cwd).standardizedFileURL
        }
        ghost = path(folder, directory: true).resolvingSymlinksInPath()
        output = path(values["output-dir"] ?? ".", directory: true)
        logURL = values["error-log"].map { path($0, directory: false) }
        prefix = values["output-prefix"] ?? "surface"
        guard prefix.utf8.count <= 200, !prefix.hasPrefix("."),
              prefix.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil,
              let scope = Int(values["scope"] ?? "0"), (0...Int(Int32.max)).contains(scope) else {
            throw Failure("invalid output prefix or scope")
        }
        self.scope = scope
        surfaceOptions = try OfflineSurfaceDumpOptions(values["surface-option"])
        options = values
        if let list = values["surface-list"] {
            var excluded = Set<Int>()
            var remaining = 10_000
            for field in list.components(separatedBy: ",") {
                var token = field.trimmingCharacters(in: .whitespaces).lowercased()
                let exclude = token.hasPrefix("!")
                if exclude { token.removeFirst() }
                if token.hasPrefix("surface") { token.removeFirst(7) }
                let endpoints = token.components(separatedBy: "-").compactMap {
                    Int32($0.trimmingCharacters(in: .whitespaces)).map(Int.init)
                }
                guard (1...2).contains(endpoints.count), endpoints.count == token.components(separatedBy: "-").count,
                      let first = endpoints.first, let last = endpoints.last,
                      min(first, last) >= 0, abs(last - first) < remaining else {
                    throw Failure("invalid or excessive surface list (maximum 10000 IDs)")
                }
                remaining -= abs(last - first) + 1
                let range = min(first, last)...max(first, last)
                if exclude { excluded.formUnion(range) }
                else {
                    ids.formUnion(range)
                    if endpoints.count == 1 { singles.insert(first) }
                }
            }
            ids.subtract(excluded)
        }
    }

    private func report(_ level: Int32, _ message: String) {
        status = max(status, level)
        guard rows.count < 10_000 else { return }
        let severity = level == 1 ? "Warning" : level == 2 ? "Error" : "Critical"
        let now = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
        let time = String(format: "%02d:%02d:%02d", now.hour ?? 0, now.minute ?? 0, now.second ?? 0)
        rows.append([time, name, severity, message].map {
            "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: ",") + "\r\n")
        if logURL == nil { FileHandle.standardError.write(Data("\(severity): \(message)\n".utf8)) }
    }

    func run() -> Int32 {
        do {
            let file = try Self.child("ghost/master/descript.txt", of: ghost)
            guard try Self.fileSize(file) != nil, let descriptor = LegacyDescriptor.readDictionary(from: file) else {
                return 0 // SSP's documented no-log exit when the ghost descriptor cannot be read.
            }
            name = String((descriptor["name"] ?? ghost.lastPathComponent).prefix(256))
            let requested = options["shell"] ?? descriptor["seriko.defaultsurfacedirectoryname"] ?? "master"
            let shell = try findShell(requested)
            let text = try Self.descriptor(shell)
            let settings = LegacyDescriptor.parseDictionary(text)
            let content = try definitions(shell)
            let binds = try bindings(text)
            try surfaceOptions.parse(content) { report(1, $0) }
            let renderer = OfflineSurfaceDumpRenderer(shell: shell, scope: scope, settings: settings,
                content: content, bindings: binds, options: surfaceOptions, warning: { [unowned self] in self.report(1, $0) })
            for id in ids.sorted() {
                try autoreleasepool {
                    let found = try renderer.render(id: id, animation: options["animation"]) { frame, image in
                        let suffix = frame.map { String(format: "_%04d", $0) } ?? ""
                        let url = output.appendingPathComponent("\(prefix)\(id)\(suffix).png")
                        guard url.path.lowercased() != logURL?.path.lowercased() else {
                            throw Failure("PNG and error log paths collide")
                        }
                        remainingPixels -= image.width * image.height
                        guard remainingPixels >= 0, written < 20_000 else { throw Failure("output budget exceeded") }
                        if written == 0 { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
                        try Self.write(OfflineSurfaceDumpRenderer.png(image), to: url)
                        written += 1
                    }
                    if !found && singles.contains(id) { report(1, "Missing surface \(id)") }
                }
            }
        } catch { report(2, error.localizedDescription) }
        if let logURL, !rows.isEmpty {
            do { try Self.write(Data(("\u{FEFF}" + rows.joined()).utf8), to: logURL) }
            catch {
                FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
                return max(2, status)
            }
        }
        return status
    }

    private static func write(_ data: Data, to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw Failure("output already exists: \(url.path)") }
        try data.write(to: url, options: .withoutOverwriting)
    }

    /// Shell-relative references cannot traverse links, including intermediate directories.
    static func child(_ raw: String, of root: URL) throws -> URL {
        var result = root
        for part in raw.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/") {
            guard !part.isEmpty, !part.hasPrefix("."), !part.contains(":"), !part.contains("\0") else {
                throw Failure("invalid shell-relative path")
            }
            result.appendPathComponent(part)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: result.path)) != nil {
                throw Failure("symbolic links are not allowed in shell paths")
            }
        }
        return result
    }

    static func fileSize(_ url: URL, limit: Int = 2_097_152) throws -> Int? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              size <= limit else { throw Failure("invalid or oversized input: \(url.lastPathComponent)") }
        return size
    }

    private static func descriptor(_ shell: URL) throws -> String {
        let file = try child("descript.txt", of: shell)
        guard try fileSize(file) != nil else { return "" }
        return try LegacyDescriptor.decode(Data(contentsOf: file)) ?? ""
    }

    private func findShell(_ requested: String) throws -> URL {
        let root = try Self.child("shell", of: ghost)
        let direct = try Self.child(requested, of: root)
        if (try? direct.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return direct }
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        for item in entries.sorted(by: { $0.path < $1.path }) {
            guard let folder = try? Self.child(item.lastPathComponent, of: root),
                  let text = try? Self.descriptor(folder), LegacyDescriptor.parseDictionary(text)["name"] == requested else { continue }
            return folder
        }
        throw Failure("shell not found: \(requested)")
    }

    private func definitions(_ shell: URL) throws -> String {
        var files = SurfaceDefinitionLoader.surfaceDefinitionFiles(in: shell)
        let alias = try Self.child("alias.txt", of: shell)
        if FileManager.default.fileExists(atPath: alias.path) { files.append(alias) }
        var chunks: [String] = []
        var remaining = 16 * 1024 * 1024
        var work = 2_000_000
        var rangeSize = 1
        var expansion = 2_000_000
        for url in files {
            let file = try Self.child(url.lastPathComponent, of: shell)
            guard let size = try Self.fileSize(file, limit: remaining),
                  let text = try LegacyDescriptor.decode(Data(contentsOf: file)) else { throw Failure("unreadable definition") }
            remaining -= size
            var opened: Int?
            for (index, raw) in text.components(separatedBy: "\n").enumerated() {
                let line = SerikoParser.stripComment(from: raw).trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                let location = "[SERIKO] shell\\\(shell.lastPathComponent)\\\(file.lastPathComponent):Line=\(index + 1)"
                if line.hasPrefix("surface") {
                    guard line.utf8.count < 4096 else { throw Failure("surface header too long") }
                    // Bound the input ranges before the shared parser expands sets.
                    let header = line.dropFirst(line.hasPrefix("surface.append") ? 14 : 7)
                    for part in header.split(separator: ",") {
                        let fields = part.trimmingCharacters(in: CharacterSet(charactersIn: "!{ \t"))
                            .components(separatedBy: "-")
                        if fields.count == 2,
                           let start = Int32(fields[0].trimmingCharacters(in: .whitespaces)),
                           let end = Int32(fields[1].trimmingCharacters(in: .whitespaces)) {
                            expansion -= abs(Int(start) - Int(end)) + 1
                        } else { expansion -= 1 }
                        guard expansion >= 0 else { throw Failure("surface header expansion limit exceeded") }
                    }
                    rangeSize = SerikoParser.parseSurfaceIDs(from: line).count
                    if rangeSize == 0 { report(2, location + " invalid surface ID") }
                }
                work -= max(1, rangeSize)
                guard work >= 0 else { throw Failure("surface expansion limit exceeded") }
                if line.hasSuffix("{") {
                    if opened != nil { report(2, location + " unexpected opening brace") }
                    opened = index + 1
                } else if line == "}" {
                    if opened == nil { report(2, location + " unexpected closing brace") }
                    opened = nil
                    rangeSize = 1
                }
            }
            if let opened { report(2, "[SERIKO] shell\\\(shell.lastPathComponent)\\\(file.lastPathComponent):Line=\(opened) unclosed block") }
            chunks.append(text)
        }
        return chunks.joined(separator: "\n")
    }

    private func bindings(_ text: String) throws -> Set<Int> {
        let metadata = GhostManager.parseDressupMetadata(content: text)
        let parts = metadata.bindGroupNameByScope[scope] ?? [:]
        let defaults = metadata.bindGroupDefaultByScope[scope] ?? [:]
        let additional = metadata.bindGroupAddIDsByScope[scope] ?? [:]
        var enabled = Set(defaults.keys.filter { defaults[$0] == true })
        for item in options["bind"]?.components(separatedBy: ";") ?? [] {
            let fields = item.components(separatedBy: ",")
            guard (2...3).contains(fields.count) else { throw Failure("invalid bind selection") }
            let value = fields.count == 3 ? fields[2].lowercased() : "1"
            guard ["1", "true", "0", "false"].contains(value) else { throw Failure("invalid bind state") }
            let group = parts.keys.filter { parts[$0]?.category == fields[0] }
            let selected = group.filter { fields[1].isEmpty || fields[1] == "__ALL__" || parts[$0]?.part == fields[1] }
            if selected.isEmpty { report(1, "unknown bind: \(item)"); continue }
            let rules = metadata.bindOptionsByScope[scope]?[fields[0]]
            if value == "1" || value == "true" {
                if rules?.allowsMultiple != true { enabled.subtract(group) }
                enabled.formUnion(selected)
            } else {
                let next = enabled.subtracting(selected)
                if rules?.mustSelect != true || !next.isDisjoint(with: group) { enabled = next }
            }
        }
        return enabled.union(enabled.flatMap { additional[$0] ?? [] })
    }
}
