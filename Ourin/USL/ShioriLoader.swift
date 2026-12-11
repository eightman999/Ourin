import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@objc public protocol OurinShioriXPC {
    func load(_ bundlePath: String, loadDirectory: String, shiori2Compatibility: Bool, withReply reply: @escaping (Bool, String?) -> Void)
    func ping(withReply reply: @escaping () -> Void)
    func load(_ bundlePath: String, withReply reply: @escaping (Bool, String?) -> Void)
    func execute(_ request: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func unload(withReply reply: @escaping () -> Void)
    /// 接続元が選択したモジュールと互換モードだけを操作するスコープ付きAPI。
    /// MAKOTOはSHIORI/2.x互換変換を通せないため、同じXPCサービス内でraw backendを分離する。
    func load(_ bundlePath: String, shiori2Compatibility: Bool, withReply reply: @escaping (Bool, String?) -> Void)
    func execute(_ request: Data, bundlePath: String, shiori2Compatibility: Bool, withReply reply: @escaping (Data?, String?) -> Void)
    func unload(_ bundlePath: String, shiori2Compatibility: Bool, withReply reply: @escaping () -> Void)
    /// 旧テストおよび外部サービスとの移行互換。新規clientは接続単位loadを使う。
    func execute(_ request: Data, bundlePath: String, withReply reply: @escaping (Data?, String?) -> Void)
}

public enum ShioriLoaderError: Error, CustomStringConvertible {
    case openFailed(String)
    case missingRequiredSymbol(String)
    case xpcUnavailable(String)
    case requestTimeout
    case requestFailed(String)

    public var description: String {
        switch self {
        case .openFailed(let detail):
            return "Failed to open SHIORI module: \(detail)"
        case .missingRequiredSymbol(let name):
            return "Required SHIORI symbol missing: \(name)"
        case .xpcUnavailable(let detail):
            return "SHIORI XPC backend unavailable: \(detail)"
        case .requestTimeout:
            return "SHIORI XPC request timed out."
        case .requestFailed(let detail):
            return "SHIORI request failed: \(detail)"
        }
    }
}

// MARK: - Backend Protocol
/// Common interface for different SHIORI backends.
protocol ShioriBackend {
    func request(_ text: String) -> String?
    func unload()
}

// MARK: - YAYA Backend
/// Backend for YAYA ghosts, communicating with a helper process.
final class YayaBackend: ShioriBackend {
    private let yayaAdapter: YayaAdapter

    init?(ghostURL: URL) {
        let ghostMasterURL = ghostURL.appendingPathComponent("ghost/master")
        let yayaTxtURL = ghostMasterURL.appendingPathComponent("yaya.txt")

        // yaya.txtはUTF-8 BOM付きの可能性があるため、BOMを許容するString.init(contentsOf:)を使用する
        guard let yayaTxtContents = try? String(contentsOf: yayaTxtURL) else {
            //NSLog("[Ourin.YayaBackend] Failed to read yaya.txt")
            return nil
        }

        // Recursively parse config files to collect all dic entries (+ charset 指定)
        var collector = DicCollector()
        collectDicEntries(content: yayaTxtContents, baseURL: ghostMasterURL, sourceName: "yaya.txt",
                          collector: &collector, visited: [])

        NSLog("[YayaBackend] Collected \(collector.entries.count) dic entries from yaya.txt and includes (charset: \(collector.globalCharset ?? "auto"))")

        if collector.entries.isEmpty {
            //NSLog("[Ourin.YayaBackend] No dic files found in yaya.txt")
            return nil
        }

        guard let adapter = YayaAdapter() else {
            NSLog("[YayaBackend] Failed to initialize YayaAdapter (is yaya_core missing?)")
            return nil
        }

        let ok = adapter.load(ghostRoot: ghostMasterURL, dicEntries: collector.entries,
                              encoding: collector.globalCharset ?? "auto",
                              persistenceConfig: .init(file: yayaTxtURL, ghost: ghostURL, moduleBasename: "yaya"))
        if !ok {
            //NSLog("[Ourin.YayaBackend] YayaAdapter.load failed")
            return nil
        }

        self.yayaAdapter = adapter
        //NSLog("[Ourin.YayaBackend] YAYA backend initialized successfully for \(ghostURL.lastPathComponent)")
    }

    func request(_ text: String) -> String? {
        guard let parsed = YayaBackend.parseRequest(text) else {
            return "SHIORI/3.0 400 Bad Request\r\n\r\n"
        }

        guard let yayaResponse = yayaAdapter.request(method: parsed.method, id: parsed.id, headers: parsed.headers, refs: parsed.refs, timeout: 5.0) else {
            return "\(parsed.protocolVersion) 500 Internal Server Error\r\n\r\n"
        }

        return YayaBackend.buildResponse(
            from: yayaResponse,
            requestVersion: parsed.protocolVersion,
            requestMethod: parsed.originalMethod
        )
    }

    func unload() {
        yayaAdapter.unload()
    }
}

// MARK: - YAYA Config Parsing Helpers

/// Structured dictionary load entry produced by the YAYA config parser.
/// Carries enough metadata to honor per-dic encoding and to report provenance.
struct DicEntry: Equatable {
    /// Path relative to ghost/master (as written in the config file).
    let path: String
    /// Per-dic encoding hint (e.g. "UTF-8", "Shift_JIS"). nil = inherit global charset.
    var encoding: String?
    /// Config file this entry originated from (for diagnostics).
    let sourceConfig: String
    /// 1-based line number within sourceConfig.
    let sourceLine: Int

    /// Identity for duplicate suppression (first-occurrence wins).
    static func == (lhs: DicEntry, rhs: DicEntry) -> Bool {
        // Compare normalized relative path only; same file from two configs is a duplicate.
        lhs.path.caseInsensitiveCompare(rhs.path) == .orderedSame
    }
    func hash(into hasher: inout Hasher) { hasher.combine(path.lowercased()) }
}

/// Mutable collector state shared across recursive config parsing.
final class DicCollector {
    var entries: [DicEntry] = []
    var globalCharset: String? = nil
    /// YAYA の `fncdepth`（関数の呼び出しの深さの上限。0 は無制限）。最初の指定を使う。
    var functionDepth: Int? = nil
    var runtimeDirectory: URL?
    let ghostBoundary: URL?
    private let containedPaths: Bool
    /// Already-visited absolute config paths (include cycle prevention).
    private var visited: Set<String> = []

    init(ghostBoundary: URL? = nil, containedPaths: Bool = false) {
        self.ghostBoundary = ghostBoundary
        self.containedPaths = containedPaths
    }

    // Preserve the existing shared dicdir convention for ordinary YAYA configs.
    var pathBoundary: URL? { containedPaths || runtimeDirectory != nil ? ghostBoundary : nil }

    func wasVisited(_ absolutePath: String) -> Bool { visited.contains(absolutePath) }
    func markVisited(_ absolutePath: String) { visited.insert(absolutePath) }

    /// Add an entry unless an identical relative path was already added (first-occurrence wins).
    @discardableResult
    func addEntry(path: String, encoding: String?, source: String, line: Int) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        let candidate = DicEntry(path: trimmed, encoding: encoding, sourceConfig: source, sourceLine: line)
        if entries.contains(where: { $0 == candidate }) {
            NSLog("[YayaBackend] Skipping duplicate dic entry: \(trimmed)")
            return false
        }
        entries.append(candidate)
        return true
    }
}

private func isYayaPath(_ url: URL, inside root: URL) -> Bool {
    let lexicalRoot = root.standardizedFileURL
    var ancestor = url.standardizedFileURL
    guard ancestor.pathComponents.starts(with: lexicalRoot.pathComponents) else { return false }
    let fm = FileManager.default
    // Foundation cannot resolve a symlink followed by a missing leaf. Resolve
    // the nearest existing ancestor and reject dangling links along the way.
    while ancestor.path != lexicalRoot.path, !fm.fileExists(atPath: ancestor.path) {
        guard (try? fm.destinationOfSymbolicLink(atPath: ancestor.path)) == nil else { return false }
        ancestor.deleteLastPathComponent()
    }
    let physicalRoot = lexicalRoot.resolvingSymlinksInPath().pathComponents
    return ancestor.resolvingSymlinksInPath().pathComponents.starts(with: physicalRoot)
}

private func yayaPath(_ path: String, relativeTo directory: URL, within root: URL?) -> URL? {
    let path = path.replacingOccurrences(of: "\\", with: "/")
    guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(":"), !path.contains("\0") else { return nil }
    let url = directory.appendingPathComponent(path)
    guard root.map({ isYayaPath(url, inside: $0) }) ?? true else { return nil }
    let resolved = UkagakaModuleABI.resolveCaseInsensitive(path, in: directory) ?? url
    guard root.map({ isYayaPath(resolved, inside: $0) }) ?? true else { return nil }
    return resolved.standardizedFileURL
}

private func yayaRelativePath(from base: URL, to target: URL) -> String {
    let baseParts = base.standardizedFileURL.pathComponents
    let targetParts = target.standardizedFileURL.pathComponents
    let common = zip(baseParts, targetParts).prefix(while: { $0.0 == $0.1 }).count
    return (Array(repeating: "..", count: baseParts.count - common) + targetParts[common...]).joined(separator: "/")
}

/// Resolve the dictionary configuration without changing the descriptor or native plug-in lookup root.
func prepareYayaDictionaries(_ context: ShioriRuntimeLoadContext) -> ShioriRuntimeLoadContext {
    let kind = ShioriRuntimeFactory.kind(for: context.moduleName)
    guard kind == .yaya || kind == .native else { return context }
    let module = context.moduleName.replacingOccurrences(of: "\\", with: "/") as NSString
    guard kind == .yaya || module.pathExtension.lowercased() == "dll" else { return context }

    let moduleBasename = (module.lastPathComponent as NSString).deletingPathExtension
    let configName = moduleBasename + ".txt"
    let moduleDirectory = ShioriEnginePlugins.dictionaryDirectory(for: context)
    let config = moduleDirectory.flatMap { yayaPath(configName, relativeTo: $0, within: context.ghostURL) }
    let configText = config.flatMap { try? Data(contentsOf: $0) }.flatMap(LegacyDescriptor.decode)
    if kind == .native {
        guard let configText else { return context }
        let settings = LegacyDescriptor.parseDictionary(configText)
        guard ["dic", "dicdir", "include"].contains(where: { key in
            settings[key].map { !$0.isEmpty && !$0.hasPrefix("//") } ?? false
        }) else { return context }
    }

    let preferredConfig = configText == nil ? nil : config
    let directory = preferredConfig?.deletingLastPathComponent() ?? context.ghostRoot
    let configURL = preferredConfig ?? context.ghostRoot.appendingPathComponent("yaya.txt")
    let text = configText ?? (try? Data(contentsOf: configURL)).flatMap(LegacyDescriptor.decode)
    let strict = kind == .native || directory.standardizedFileURL.path != context.ghostRoot.standardizedFileURL.path
    var collector = DicCollector(ghostBoundary: context.ghostURL, containedPaths: strict)
    if let text {
        let configKey = configURL.resolvingSymlinksInPath().standardizedFileURL.path
        collectDicEntries(content: text, baseURL: directory, sourceName: configURL.lastPathComponent,
                          collector: &collector, visited: [configKey])
    } else {
        let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension.lowercased() == "dic" {
            collector.addEntry(path: file.lastPathComponent, encoding: nil, source: "(fallback)", line: 0)
        }
    }

    let runtimeDirectory = collector.runtimeDirectory ?? directory
    let dictionaryConfig = text.map { _ in
        ShioriRuntimeLoadContext.DictionaryConfiguration(
            file: configURL, moduleBasename: preferredConfig == nil ? "yaya" : moduleBasename)
    }
    let entries = collector.entries.map { entry in
        let file = directory.appendingPathComponent(entry.path)
        return DicEntry(path: yayaRelativePath(from: runtimeDirectory, to: file), encoding: entry.encoding,
                        sourceConfig: entry.sourceConfig, sourceLine: entry.sourceLine)
    }
    return ShioriRuntimeLoadContext(ghostURL: context.ghostURL, ghostRoot: context.ghostRoot,
                                    moduleName: context.moduleName, nativeModuleOverride: context.nativeModuleOverride,
                                    dictionaryBase: runtimeDirectory, dictionaryConfig: dictionaryConfig,
                                    dictionaryEntries: entries, dictionaryEncoding: collector.globalCharset ?? "auto",
                                    functionDepthLimit: collector.functionDepth,
                                    communication: context.communication)
}

/// Resolve a YAYA config file encoding token (e.g. "UTF-8", "Shift_JIS", "sjis") to a
/// canonical name understood by yaya_core. Returns nil for empty/auto.
private func canonicalCharset(_ raw: String) -> String? {
    let t = raw.trimmingCharacters(in: .whitespaces)
    guard !t.isEmpty else { return nil }
    let lower = t.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "").replacingOccurrences(of: " ", with: "")
    switch lower {
    case "utf8": return "UTF-8"
    case "shiftjis", "sjis", "cp932", "windows31j", "ms932", "ms_kanji": return "CP932"
    case "auto", "default": return nil
    default: return t
    }
}

/// Recursively parse YAYA config files (yaya.txt, system_config.txt, etc.) to collect dic entries
/// @param content The content of the config file
/// @param baseURL The base directory (ghost/master)
/// @param dicFiles In-out array to collect dic file paths
/// @param visited Set of already-visited file paths to prevent infinite recursion
func parseYayaConfigFile(content: String, baseURL: URL, dicFiles: inout [String], visited: Set<String>) {
    var collector = DicCollector()
    collectDicEntries(content: content, baseURL: baseURL, sourceName: "yaya.txt", collector: &collector, visited: visited)
    dicFiles.append(contentsOf: collector.entries.map { $0.path })
}

/// charset 指定（"charset,Shift_JIS" 等）も収集するバージョン。
/// 収集した charset は yaya_core の辞書デコードのヒントとして渡す。
func parseYayaConfigFile(content: String, baseURL: URL, dicFiles: inout [String], charset: inout String?, visited: Set<String>) {
    var collector = DicCollector()
    collectDicEntries(content: content, baseURL: baseURL, sourceName: "yaya.txt", collector: &collector, visited: visited)
    dicFiles.append(contentsOf: collector.entries.map { $0.path })
    if charset == nil { charset = collector.globalCharset }
}

/// Primary structured parser. Produces `DicEntry` list and a global dic charset.
/// Supports: `charset`/`charset.*` directives, `dic, path[, enc]`, `dicdir, dir`, `include, file`,
/// `_loading_order.txt`, duplicate suppression (first-occurrence), and include cycle prevention.
func collectDicEntries(content: String, baseURL: URL, sourceName: String,
                       collector: inout DicCollector, visited: Set<String>) {
    let lines = content.components(separatedBy: .newlines)

    for (idx, rawLine) in lines.enumerated() {
        let lineNumber = idx + 1
        let trimmedLine = rawLine.trimmingCharacters(in: .whitespaces)

        // Skip comments and empty lines
        if trimmedLine.isEmpty || trimmedLine.hasPrefix("//") {
            continue
        }

        // Remove inline comments
        let lineWithoutComment: String
        if let commentIndex = trimmedLine.range(of: "//") {
            lineWithoutComment = String(trimmedLine[..<commentIndex.lowerBound]).trimmingCharacters(in: .whitespaces)
        } else {
            lineWithoutComment = trimmedLine
        }
        guard !lineWithoutComment.isEmpty else { continue }

        let lower = lineWithoutComment.lowercased()

        // "fncdepth, N": 関数の呼び出しの深さの上限（yaya_core へ渡す）。
        if lower.hasPrefix("fncdepth,") {
            let value = String(lineWithoutComment.dropFirst("fncdepth,".count)).trimmingCharacters(in: .whitespaces)
            if collector.functionDepth == nil, let depth = Int(value) {
                collector.functionDepth = depth
            }
            continue
        }

        if lower.hasPrefix("basepath,"), let boundary = collector.ghostBoundary {
            let value = lineWithoutComment.dropFirst("basepath,".count).trimmingCharacters(in: .whitespaces)
            let current = collector.runtimeDirectory ?? baseURL
            if let directory = yayaPath(value, relativeTo: current, within: boundary),
               (try? directory.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                collector.runtimeDirectory = directory
            }
            continue
        }

        // Parse charset directives: "charset, X" and "charset.<scope>, X"
        // Relevant scope for dictionaries is "dic" (e.g. charset.dic, UTF-8).
        if lower.hasPrefix("charset") {
            // Split off the value after the first comma
            guard let commaRange = lineWithoutComment.range(of: ",") else { continue }
            let keyPart = String(lineWithoutComment[..<commaRange.lowerBound]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(lineWithoutComment[commaRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            // keyPart is "charset" or "charset.dic" / "charset.output" / ...
            if keyPart == "charset" || keyPart == "charset.dic" {
                if collector.globalCharset == nil, let canon = canonicalCharset(value) {
                    collector.globalCharset = canon
                }
            }
            // Other charset scopes (output/file/save/extension) are noted but not needed for loading.
            continue
        }

        // Parse "dic, filename" or "dic, path/filename, encoding"
        if lower.hasPrefix("dic,") {
            let remainder = String(lineWithoutComment.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            let parts = remainder.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let written = parts.first,
                  let file = yayaPath(written, relativeTo: collector.runtimeDirectory ?? baseURL,
                                      within: collector.pathBoundary) else { continue }
            let dicPath = yayaRelativePath(from: baseURL, to: file)
            // parts[1], if present, is the per-dic encoding
            var perDicEnc: String? = nil
            if parts.count >= 2 {
                perDicEnc = canonicalCharset(parts[1])
            }
            NSLog("[YayaBackend] Adding dic file: \(dicPath)\(perDicEnc.map { " (\($0))" } ?? "")")
            collector.addEntry(path: dicPath, encoding: perDicEnc, source: sourceName, line: lineNumber)
            continue
        }

        // Parse "dicdir, path" — load a directory of .dic files in declared order.
        if lower.hasPrefix("dicdir,") {
            let dirRel = String(lineWithoutComment.dropFirst("dicdir,".count)).trimmingCharacters(in: .whitespaces)
            let configured = yayaPath(dirRel, relativeTo: baseURL, within: collector.pathBoundary)
            let scan = yayaPath(dirRel, relativeTo: collector.runtimeDirectory ?? baseURL, within: collector.pathBoundary)
            let order = configured.flatMap { yayaLoadingOrder(in: $0, within: collector.pathBoundary) }
            guard let dirURL = order == nil ? scan : configured else { continue }
            NSLog("[YayaBackend] Processing dicdir: \(dirRel)")
            let dirEntries = expandDicDir(dirURL: dirURL, baseURL: baseURL, globalCharset: collector.globalCharset,
                                          source: sourceName, line: lineNumber, ghostBoundary: collector.pathBoundary)
            for e in dirEntries {
                collector.addEntry(path: e.path, encoding: e.encoding, source: sourceName, line: lineNumber)
            }
            continue
        }

        // Parse "include, filename"
        if lower.hasPrefix("include,") {
            let includePath = String(lineWithoutComment.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            guard let includeURL = yayaPath(includePath, relativeTo: baseURL, within: collector.pathBoundary) else { continue }
            let absolutePath = includeURL.resolvingSymlinksInPath().standardizedFileURL.path

            NSLog("[YayaBackend] Processing include: \(includePath)")

            // Prevent infinite recursion
            if collector.wasVisited(absolutePath) || visited.contains(absolutePath) {
                NSLog("[YayaBackend] Skipping already visited: \(includePath)")
                continue
            }
            collector.markVisited(absolutePath)

            if let bytes = try? Data(contentsOf: includeURL), let includeContent = LegacyDescriptor.decode(bytes) {
                NSLog("[YayaBackend] Successfully read include file: \(includePath)")
                var nested = visited
                nested.insert(absolutePath)
                collectDicEntries(content: includeContent, baseURL: baseURL, sourceName: includePath,
                                  collector: &collector, visited: nested)
            } else {
                NSLog("[YayaBackend] Failed to read include file: \(includePath)")
            }
            continue
        }

        // Unknown directives (ignoreiolog, log, etc.) are intentionally skipped.
    }
}

private func yayaLoadingOrder(in directory: URL, within root: URL?) -> URL? {
    for name in ["_loading_order_override.txt", "_loading_order.txt"] {
        if let candidate = yayaPath(name, relativeTo: directory, within: root),
           (try? candidate.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            return candidate
        }
    }
    return nil
}

/// Expand a `dicdir` directory into ordered dic entries.
/// If `_loading_order.txt` exists, honor its enable/disable + ordering; otherwise load `.dic`
/// files in deterministic lexical order. Paths are returned relative to baseURL (ghost/master).
private func expandDicDir(dirURL: URL, baseURL: URL, globalCharset: String?, source: String, line: Int,
                          ancestors: Set<String> = [], permittedRoot: String? = nil,
                          ghostBoundary: URL? = nil) -> [DicEntry] {
    let fm = FileManager.default
    let physicalDirectory = dirURL.resolvingSymlinksInPath().standardizedFileURL.path
    func isWithin(_ root: String) -> Bool {
        physicalDirectory == root || physicalDirectory.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
    let physicalBase = baseURL.resolvingSymlinksInPath().standardizedFileURL.path
    // The original top-level dicdir can name an existing shared directory via a symlink.
    // Limit newly recursive lookups to the original base or that shared directory's root.
    let expansionRoot = permittedRoot ?? (isWithin(physicalBase) ? physicalBase : physicalDirectory)
    guard isWithin(expansionRoot), !ancestors.contains(physicalDirectory),
          ghostBoundary.map({ isYayaPath(dirURL, inside: $0) }) ?? true else { return [] }
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        NSLog("[YayaBackend] dicdir not found: \(dirURL.path)")
        return []
    }
    let descendants = ancestors.union([physicalDirectory])

    // Helper: build a DicEntry relative to baseURL from a filename inside dirURL.
    func entry(forFile filename: String, encoding: String?) -> DicEntry? {
        guard let file = yayaPath(filename, relativeTo: dirURL, within: ghostBoundary) else { return nil }
        return DicEntry(path: yayaRelativePath(from: baseURL, to: file), encoding: encoding ?? globalCharset,
                        sourceConfig: source, sourceLine: line)
    }

    func expandSubdirectory(_ child: URL) -> [DicEntry] {
        expandDicDir(dirURL: child, baseURL: baseURL, globalCharset: globalCharset, source: source,
                     line: line, ancestors: descendants, permittedRoot: expansionRoot, ghostBoundary: ghostBoundary)
    }

    // 1) Honor _loading_order.txt if present.
    //    The real yaya-dic format uses the SAME directives as yaya.txt:
    //      dic, filename, encoding     -> load (error if missing)
    //      dicif, filename, encoding   -> load if exists (skip silently if missing)
    //      dicdir, subdirectory        -> expand its order at this position
    //    Bare filenames are also tolerated as a convenience.
    if let orderURL = yayaLoadingOrder(in: dirURL, within: ghostBoundary),
       let bytes = try? Data(contentsOf: orderURL), let orderContent = LegacyDescriptor.decode(bytes) {
        NSLog("[YayaBackend] dicdir: using \(orderURL.lastPathComponent) in \(dirURL.lastPathComponent)")
        var result: [DicEntry] = []
        for rawLine in orderContent.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("#") { continue }
            // Strip inline comments
            var entryToken = trimmed
            if let c = trimmed.range(of: "//") { entryToken = String(trimmed[..<c.lowerBound]).trimmingCharacters(in: .whitespaces) }
            guard !entryToken.isEmpty else { continue }

            let lower = entryToken.lowercased()
            if lower.hasPrefix("dicdir,") {
                let name = entryToken.dropFirst("dicdir,".count).trimmingCharacters(in: .whitespaces)
                guard let child = yayaPath(name, relativeTo: dirURL, within: ghostBoundary) else { continue }
                result.append(contentsOf: expandSubdirectory(child))
                continue
            }
            // Parse "dic, filename[, encoding]" and "dicif, filename[, encoding]"
            if lower.hasPrefix("dic,") || lower.hasPrefix("dicif,") {
                let isDicif = lower.hasPrefix("dicif,")
                let prefixLen = isDicif ? "dicif,".count : "dic,".count
                let remainder = String(entryToken.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
                let parts = remainder.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard let filename = parts.first, !filename.isEmpty else { continue }
                let enc: String? = (parts.count >= 2) ? canonicalCharset(parts[1]) : nil
                // dicif: skip silently if the file does not exist
                if isDicif {
                    if let fileURL = yayaPath(filename, relativeTo: dirURL, within: ghostBoundary),
                       !fm.fileExists(atPath: fileURL.path) {
                        NSLog("[YayaBackend] dicif: skipping missing \(filename) in \(dirURL.lastPathComponent)")
                        continue
                    }
                }
                if let file = entry(forFile: filename, encoding: enc) { result.append(file) }
                continue
            }

            // Tolerate legacy "flag,filepath" / bare "filepath" forms.
            let parts = entryToken.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = parts.first, !first.isEmpty else { continue }
            if parts.count >= 2, let flag = Int(first) {
                // 0,filepath (disabled) -> skip; 1,filepath (enabled) -> load
                if flag == 0 { continue }
                if let file = entry(forFile: parts[1], encoding: nil) { result.append(file) }
            } else if parts.count == 1, let file = entry(forFile: first, encoding: nil) {
                result.append(file)
            }
        }
        if !result.isEmpty { return result }
        // Fall through to lexical enumeration if order file was empty.
    }

    // 2) Lexical fallback: enumerate .dic files and descend into subdirectories.
    NSLog("[YayaBackend] dicdir: no usable _loading_order.txt, loading .dic files lexically from \(dirURL.lastPathComponent)")
    guard let contents = try? fm.contentsOfDirectory(atPath: dirURL.path) else { return [] }
    var result: [DicEntry] = []
    for name in contents.sorted() where !name.hasPrefix(".") {
        let child = dirURL.appendingPathComponent(name)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: child.path, isDirectory: &isDirectory) else { continue }
        if isDirectory.boolValue {
            result.append(contentsOf: expandSubdirectory(child))
        } else if child.pathExtension.lowercased() == "dic", let file = entry(forFile: name, encoding: nil) {
            result.append(file)
        }
    }
    return result
}

// MARK: - YayaBackend Helpers
extension YayaBackend {
    struct ParsedRequest {
        let method: String
        let originalMethod: String
        let protocolVersion: String
        let id: String
        let headers: [String: String]
        let refs: [String]
    }

    static func parseDescript(url: URL) -> [String: String] {
        guard let contents = (try? String(contentsOf: url, encoding: .shiftJIS)) ?? (try? String(contentsOf: url, encoding: .utf8)) else {
            return [:]
        }
        var dict: [String: String] = [:]
        let lines = contents.components(separatedBy: .newlines)
        for line in lines {
            if line.starts(with: "//") || line.trimmingCharacters(in: .whitespaces).isEmpty {
                continue
            }
            if let separatorIndex = line.firstIndex(of: ",") {
                let key = String(line[..<separatorIndex]).trimmingCharacters(in: .whitespaces)
                let value = String(line[separatorIndex...]).dropFirst().trimmingCharacters(in: .whitespaces)
                dict[key] = value
            }
        }
        return dict
    }

    static func parseRequest(_ text: String) -> ParsedRequest? {
        let lines = text.components(separatedBy: "\r\n")
        guard lines.count >= 2, let firstLine = lines.first else { return nil }
        let parts = firstLine.components(separatedBy: .whitespaces)
        guard parts.count >= 2 else { return nil }
        let originalMethod = parts[0].uppercased()
        let protocolVersion = parts[1].uppercased()
        var headers: [String: String] = [:]
        var lowercasedHeaders: [String: String] = [:]
        var refs: [String] = []
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let separatorIndex = line.firstIndex(of: ":") {
                let key = String(line[..<separatorIndex])
                let value = String(line[separatorIndex...]).dropFirst().trimmingCharacters(in: .whitespaces)
                headers[key] = value
                lowercasedHeaders[key.lowercased()] = value
            }
        }

        let id = lowercasedHeaders["id"]
            ?? lowercasedHeaders["event"]
            ?? (originalMethod == "TEACH" ? "OnTeach" : nil)
        guard let resolvedID = id, !resolvedID.isEmpty else { return nil }

        var i = 0
        while let ref = headers["Reference\(i)"] ?? lowercasedHeaders["reference\(i)"] {
            refs.append(ref)
            i += 1
        }

        if originalMethod == "TEACH", refs.isEmpty, let sentence = lowercasedHeaders["sentence"], !sentence.isEmpty {
            refs.append(sentence)
        }

        let method: String
        if originalMethod == "TEACH" {
            method = "NOTIFY"
        } else {
            method = originalMethod
        }
        return ParsedRequest(
            method: method,
            originalMethod: originalMethod,
            protocolVersion: protocolVersion.hasPrefix("SHIORI/2.") ? protocolVersion : "SHIORI/3.0",
            id: resolvedID,
            headers: headers,
            refs: refs
        )
    }

    static func buildResponse(from yayaResponse: YayaResponse, requestVersion: String, requestMethod: String) -> String {
        var status = yayaResponse.status
        // SHIORI/2.x TEACH legacy mapping: a "no content" (204) response to a TEACH
        // request is reported as 312 (input not trusted). Its reason phrase must be
        // "No Content (Not Trusted)", distinct from a genuine 311/312 OnTeach value.
        var teachMappedTo312 = false
        if requestVersion.hasPrefix("SHIORI/2."), requestMethod == "TEACH", status == 204 {
            status = 312
            teachMappedTo312 = true
        }
        var statusText = "OK"
        if teachMappedTo312 {
            statusText = "No Content (Not Trusted)"
        } else {
            switch status {
            case 204: statusText = "No Content"
            case 311: statusText = "Not Enough"
            case 312: statusText = "Not Trusted"
            case 400: statusText = "Bad Request"
            case 500: statusText = "Internal Server Error"
            default: break
            }
        }
        var responseString = "\(requestVersion) \(status) \(statusText)\r\n"
        if let headers = yayaResponse.headers {
            for (key, value) in headers {
                responseString += "\(key): \(value)\r\n"
            }
        }
        if let value = yayaResponse.value {
            responseString += "Value: \(value)\r\n"
        }
        responseString += "\r\n"
        return responseString
    }
}

// MARK: - XPC Backend
/// Backend that executes SHIORI requests in an external XPC service.
final class XpcBackend: ShioriBackend {
    private let connection: NSXPCConnection
    private let moduleURL: URL
    private let loadDirectory: URL
    private let timeout: TimeInterval
    private let communication: ShioriCommunicationOptions
    private let shiori2Compatibility: Bool

    init(serviceName: String, moduleURL: URL, loadDirectory: URL? = nil, timeout: TimeInterval = 5.0,
         communication: ShioriCommunicationOptions = .init(),
         shiori2Compatibility: Bool = true) throws {
        guard !serviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShioriLoaderError.xpcUnavailable("Empty service name")
        }
        self.connection = NSXPCConnection(serviceName: serviceName)
        self.connection.remoteObjectInterface = NSXPCInterface(with: OurinShioriXPC.self)
        self.connection.resume()
        self.moduleURL = moduleURL
        self.loadDirectory = loadDirectory ?? moduleURL.deletingLastPathComponent()
        self.timeout = timeout
        self.communication = communication
        self.shiori2Compatibility = shiori2Compatibility
        try pingAndLoad()
    }

    private func pingAndLoad() throws {
        let ping = DispatchSemaphore(value: 0)
        guard let pingProxy = connection.remoteObjectProxyWithErrorHandler({ _ in ping.signal() }) as? OurinShioriXPC else {
            throw ShioriLoaderError.xpcUnavailable("Remote proxy unavailable")
        }
        pingProxy.ping { ping.signal() }
        // Launching a fresh XPC service can exceed two seconds under load.
        // Use the same configured deadline as module initialization.
        guard ping.wait(timeout: .now() + timeout) == .success else {
            connection.invalidate()
            throw ShioriLoaderError.xpcUnavailable("Service handshake timed out")
        }

        let loaded = DispatchSemaphore(value: 0)
        var loadOK = false
        var loadError: String?
        guard let loadProxy = connection.remoteObjectProxyWithErrorHandler({ error in
            loadError = error.localizedDescription
            loaded.signal()
        }) as? OurinShioriXPC else {
            connection.invalidate()
            throw ShioriLoaderError.xpcUnavailable("Remote proxy unavailable after handshake")
        }
        loadProxy.load(moduleURL.path, loadDirectory: loadDirectory.path, shiori2Compatibility: shiori2Compatibility) { ok, error in
            loadOK = ok
            loadError = error
            loaded.signal()
        }
        guard loaded.wait(timeout: .now() + timeout) == .success, loadOK else {
            connection.invalidate()
            throw ShioriLoaderError.xpcUnavailable(loadError ?? "Module load timed out")
        }
    }

    func request(_ text: String) -> String? {
        let reqCharset = communication.forceEncoding ?? communication.encoding
            ?? EncodingAdapter.detectCharset(in: Data(text.utf8))
        let requestData = EncodingAdapter.encode(text, charset: reqCharset, escapeUnknown: communication.escapeUnknown)
        let sem = DispatchSemaphore(value: 0)
        var responseData: Data?
        var responseError: String?
        var connectionError: Error?

        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
            connectionError = error
            sem.signal()
        }) as? OurinShioriXPC else {
            NSLog("[XpcBackend] Failed to create remote proxy")
            return nil
        }

        proxy.execute(requestData, bundlePath: moduleURL.path, shiori2Compatibility: shiori2Compatibility) { data, errorText in
            responseData = data
            responseError = errorText
            sem.signal()
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            NSLog("[XpcBackend] Request timeout")
            connection.invalidate()
            return nil
        }

        if let connectionError {
            NSLog("[XpcBackend] Connection error: \(connectionError.localizedDescription)")
            return nil
        }
        if let responseError {
            NSLog("[XpcBackend] Remote error: \(responseError)")
            return nil
        }
        guard let responseData else {
            return nil
        }
        let respCharset = communication.forceEncoding
            ?? EncodingAdapter.detectCharset(in: responseData, default: reqCharset)
        let decoded = EncodingAdapter.decode(responseData, charset: respCharset)
            ?? EncodingAdapter.decode(responseData, charset: reqCharset)
            ?? String(data: responseData, encoding: .utf8)
        return decoded.map { communication.escapeUnknown ? EncodingAdapter.restoreEscapedUnicode(in: $0) : $0 }
    }

    func unload() {
        let semaphore = DispatchSemaphore(value: 0)
        if let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in semaphore.signal() }) as? OurinShioriXPC {
            proxy.unload(moduleURL.path, shiori2Compatibility: shiori2Compatibility) { semaphore.signal() }
            _ = semaphore.wait(timeout: .now() + min(timeout, 2.0))
        }
        connection.invalidate()
    }
}

// Both in-process formats use the same ABI implementation as the XPC service.
class DylibBackend: ShioriBackend {
    private let module: NativeShioriModule
    private let communication: ShioriCommunicationOptions
    var moduleURL: URL { module.moduleURL }

    init(url: URL, communication: ShioriCommunicationOptions = .init(), loadDirectory: URL? = nil) throws {
        self.communication = communication
        module = try NativeShioriModule(url: url, loadDirectory: loadDirectory)
    }
    func request(_ text: String) -> String? {
        let reqCharset = communication.forceEncoding ?? communication.encoding
            ?? EncodingAdapter.detectCharset(in: Data(text.utf8))
        let input = EncodingAdapter.encode(text, charset: reqCharset, escapeUnknown: communication.escapeUnknown)
        guard let data = module.request(input) else { return nil }
        let respCharset = communication.forceEncoding ?? EncodingAdapter.detectCharset(in: data, default: reqCharset)
        let decoded = EncodingAdapter.decode(data, charset: respCharset) ?? String(data: data, encoding: .utf8)
        return decoded.map { communication.escapeUnknown ? EncodingAdapter.restoreEscapedUnicode(in: $0) : $0 }
    }
    func unload() { module.unload() }
}
final class BundleBackend: DylibBackend {}

/// Dynamic loader for SHIORI modules following USL spec
public final class ShioriLoader {
    private let backend: ShioriBackend

    /// Path of loaded module, if available.
    public var moduleURL: URL? {
        if let dylib = backend as? DylibBackend {
            return dylib.moduleURL
        }
        return nil
    }

    private init(backend: ShioriBackend) {
        self.backend = backend
    }

    deinit { unload() }

    /// Initialize SHIORI backend from an explicit module path.
    public convenience init?(moduleURL: URL, xpcServiceName: String? = ShioriLoader.resolvedXpcServiceName(),
                             communication: ShioriCommunicationOptions = .init(),
                             shiori2Compatibility: Bool = true, loadDirectory: URL? = nil) {
        do {
            let backend = try ShioriLoader.makeBackend(
                moduleURL: moduleURL,
                xpcServiceName: xpcServiceName,
                communication: communication,
                shiori2Compatibility: shiori2Compatibility,
                loadDirectory: loadDirectory
            )
            self.init(backend: backend)
        } catch {
            NSLog("[ShioriLoader] Failed to initialize backend for \(moduleURL.lastPathComponent): \(error)")
            return nil
        }
    }

    /// Attempt to load module by name searching typical USL paths
    public convenience init?(module name: String, base: URL, communication: ShioriCommunicationOptions = .init(),
                             shiori2Compatibility: Bool = true, loadDirectory: URL? = nil) {
        let shioriName = (name as NSString).lastPathComponent.lowercased()
        let backend: ShioriBackend
        
        if shioriName == "yaya.dll" {
            // It's YAYA. Instantiate YayaBackend.
            guard let yaya = YayaBackend(ghostURL: base) else {
                return nil
            }
            backend = yaya
        } else {
            // Search for the module file
            let paths = ShioriLoader.searchPaths(base: base)
            guard let url = ShioriLoader.find(name: name, in: paths) else {
                // Module not found
                return nil
            }
            do {
                backend = try ShioriLoader.makeBackend(
                    moduleURL: url,
                    xpcServiceName: ShioriLoader.resolvedXpcServiceName(),
                    communication: communication,
                    shiori2Compatibility: shiori2Compatibility,
                    loadDirectory: loadDirectory
                )
            } catch {
                NSLog("[ShioriLoader] Failed to create backend for \(url.lastPathComponent): \(error)")
                return nil
            }
        }

        self.init(backend: backend)
    }

    /// Send SHIORI request and return raw response string
    public func request(_ text: String) -> String? {
        return backend.request(text)
    }

    /// Unload module if loaded
    public func unload() {
        backend.unload()
    }
}

// MARK: - Search path & name normalization helpers
extension ShioriLoader {
    public static func resolvedXpcServiceName(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let explicit = environment["SHIORI_XPC_SERVICE_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if let explicit = environment["OURIN_SHIORI_XPC_SERVICE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        let mode = environment["OURIN_SHIORI_ISOLATION_MODE"]?.lowercased()
        return mode == "inprocess" ? nil : "jp.ourin.shiori"
    }

    private static func makeBackend(moduleURL: URL, xpcServiceName: String?,
                                    communication: ShioriCommunicationOptions = .init(),
                                    shiori2Compatibility: Bool = true, loadDirectory: URL? = nil) throws -> ShioriBackend {
        if let xpcServiceName {
            NSLog("[ShioriLoader] Trying XPC backend (\(xpcServiceName)) for \(moduleURL.lastPathComponent)")
            let backend = try XpcBackend(
                serviceName: xpcServiceName,
                moduleURL: moduleURL,
                loadDirectory: loadDirectory,
                communication: communication,
                shiori2Compatibility: shiori2Compatibility
            )
            return shiori2Compatibility
                ? Shiori2CompatBackend(wrapping: backend, detectedVersion: communication.version)
                : backend
        }
        let ext = moduleURL.pathExtension.lowercased()
        if ext == "bundle" || ext == "plugin" {
            let backend = try BundleBackend(url: moduleURL, communication: communication, loadDirectory: loadDirectory)
            return shiori2Compatibility
                ? Shiori2CompatBackend(wrapping: backend, detectedVersion: communication.version)
                : backend
        }
        let backend = try DylibBackend(url: moduleURL, communication: communication, loadDirectory: loadDirectory)
        return shiori2Compatibility
            ? Shiori2CompatBackend(wrapping: backend, detectedVersion: communication.version)
            : backend
    }

    /// Default search paths defined by USL spec
    static func searchPaths(base: URL) -> [URL] {
        var arr: [URL] = []
        arr.append(base.appendingPathComponent("ghost/master"))
        arr.append(base.appendingPathComponent("ghost/master/modules"))
        if let bundle = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent() {
            arr.append(bundle.appendingPathComponent("Frameworks"))
        }
        return arr
    }

    /// Try to locate module in given search paths
    static func find(name: String, in paths: [URL]) -> URL? {
        let variants = normalizedNames(for: name)
        let fm = FileManager.default
        for dir in paths {
            for v in variants {
                #if os(macOS)
                // Windows DLLが同梱されていても、隣接するmacOS用bundle/dylibを探索し続ける。
                // `.dll`を先に返すとdlopen失敗後に代替候補へ到達できない。
                if URL(fileURLWithPath: v).pathExtension.lowercased() == "dll" { continue }
                #endif
                if let url = UkagakaModuleABI.resolveCaseInsensitive(v, in: dir, fileManager: fm) { return url }
            }
        }
        return nil
    }

    /// Generate possible file names according to USL name normalization
    static func normalizedNames(for name: String) -> [String] {
        let normalized = name.replacingOccurrences(of: "\\", with: "/")
        let directory = (normalized as NSString).deletingLastPathComponent
        let base = (normalized as NSString).lastPathComponent
        var stem = base
        var list: [String] = [base]
        if base.hasSuffix(".dll") {
            stem = String(base.dropLast(4))
        } else if let dot = base.lastIndex(of: ".") {
            stem = String(base[..<dot])
        }
        list.append("\(stem).dylib")
        list.append("lib\(stem).dylib")
        list.append("\(stem).bundle")
        list.append("\(stem).plugin")
        list.append("\(stem).so")
        list.append("lib\(stem).so")
        return (Array(NSOrderedSet(array: list)) as! [String]).map { directory.isEmpty ? $0 : (directory as NSString).appendingPathComponent($0) }
    }
}

// MARK: - SHIORI XPC Service Host
public protocol ShioriRequesting {
    func request(_ text: String) -> String?
    func unload()
}

extension ShioriLoader: ShioriRequesting {}

/// Listener-side service implementation for `OurinShioriXPC`.
public final class ShioriXPCServiceHost: NSObject, NSXPCListenerDelegate, OurinShioriXPC {
    private let listener: NSXPCListener
    private let loaderFactory: (URL) -> ShioriRequesting?
    private let rawLoaderFactory: (URL) -> ShioriRequesting?
    private let lock = NSLock()
    private var loaders: [String: ShioriRequesting] = [:]

    public init(
        listener: NSXPCListener = .service(),
        loaderFactory: @escaping (URL) -> ShioriRequesting? = { url in
            ShioriLoader(moduleURL: url, xpcServiceName: nil)
        },
        rawLoaderFactory: @escaping (URL) -> ShioriRequesting? = { url in
            ShioriLoader(moduleURL: url, xpcServiceName: nil, shiori2Compatibility: false)
        }
    ) {
        self.listener = listener
        self.loaderFactory = loaderFactory
        self.rawLoaderFactory = rawLoaderFactory
        super.init()
        self.listener.delegate = self
    }

    public func resume() {
        listener.resume()
    }

    public func ping(withReply reply: @escaping () -> Void) {
        reply()
    }

    public func load(_ bundlePath: String, loadDirectory: String, shiori2Compatibility: Bool, withReply reply: @escaping (Bool, String?) -> Void) {
        let url = URL(fileURLWithPath: bundlePath)
        let key = loaderKey(moduleURL: url, shiori2Compatibility: shiori2Compatibility)
        lock.lock()
        let old = loaders.removeValue(forKey: key)
        lock.unlock()
        old?.unload()
        guard let loader = ShioriLoader(moduleURL: url, xpcServiceName: nil,
            shiori2Compatibility: shiori2Compatibility, loadDirectory: URL(fileURLWithPath: loadDirectory)) else {
            reply(false, "Failed to load native SHIORI"); return
        }
        lock.lock()
        loaders[key] = loader
        lock.unlock()
        reply(true, nil)
    }

    public func load(_ bundlePath: String, withReply reply: @escaping (Bool, String?) -> Void) {
        load(bundlePath, shiori2Compatibility: true, withReply: reply)
    }

    public func load(_ bundlePath: String, shiori2Compatibility: Bool, withReply reply: @escaping (Bool, String?) -> Void) {
        let path = bundlePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { reply(false, "Empty SHIORI module path"); return }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            reply(false, "SHIORI module not found: \(url.path)")
            return
        }
        guard resolveLoader(moduleURL: url, shiori2Compatibility: shiori2Compatibility) != nil else {
            reply(false, "Failed to load SHIORI module: \(url.lastPathComponent)")
            return
        }
        reply(true, nil)
    }

    public func execute(_ request: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        lock.lock()
        let loader = loaders.values.first
        lock.unlock()
        execute(request, loader: loader, reply: reply)
    }

    public func unload(withReply reply: @escaping () -> Void) {
        invalidateAllLoaders()
        reply()
    }

    public func unload(_ bundlePath: String, shiori2Compatibility: Bool, withReply reply: @escaping () -> Void) {
        let key = loaderKey(moduleURL: URL(fileURLWithPath: bundlePath), shiori2Compatibility: shiori2Compatibility)
        lock.lock()
        let loader = loaders.removeValue(forKey: key)
        lock.unlock()
        loader?.unload()
        reply()
    }

    public func invalidateAllLoaders() {
        lock.lock()
        let current = loaders.values
        loaders.removeAll()
        lock.unlock()
        current.forEach { $0.unload() }
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: OurinShioriXPC.self)
        newConnection.exportedObject = self
        newConnection.resume()
        return true
    }

    public func execute(_ request: Data, bundlePath: String, withReply reply: @escaping (Data?, String?) -> Void) {
        execute(request, bundlePath: bundlePath, shiori2Compatibility: true, withReply: reply)
    }

    public func execute(_ request: Data, bundlePath: String, shiori2Compatibility: Bool, withReply reply: @escaping (Data?, String?) -> Void) {
        let requestCharset = EncodingAdapter.detectCharset(in: request, default: "UTF-8")
        guard let requestText = EncodingAdapter.decode(request, charset: requestCharset), !requestText.isEmpty else {
            reply(nil, "Invalid SHIORI request payload")
            return
        }

        let trimmedPath = bundlePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            reply(nil, "Empty SHIORI module path")
            return
        }

        let moduleURL = URL(fileURLWithPath: trimmedPath)
        guard FileManager.default.fileExists(atPath: moduleURL.path) else {
            reply(nil, "SHIORI module not found: \(moduleURL.path)")
            return
        }

        guard let loader = resolveLoader(moduleURL: moduleURL, shiori2Compatibility: shiori2Compatibility) else {
            reply(nil, "Failed to load SHIORI module: \(moduleURL.lastPathComponent)")
            return
        }

        execute(request, loader: loader, reply: reply)
    }

    private func execute(_ request: Data, loader: ShioriRequesting?, reply: @escaping (Data?, String?) -> Void) {
        let requestCharset = EncodingAdapter.detectCharset(in: request, default: "UTF-8")
        guard let requestText = EncodingAdapter.decode(request, charset: requestCharset), !requestText.isEmpty else {
            reply(nil, "Invalid SHIORI request payload")
            return
        }
        guard let loader else {
            reply(nil, "SHIORI module is not loaded")
            return
        }
        guard let response = loader.request(requestText) else {
            reply(nil, "SHIORI request failed.")
            return
        }
        let responseCharset = EncodingAdapter.detectCharset(in: Data(response.utf8), default: requestCharset)
        reply(EncodingAdapter.encode(response, charset: responseCharset), nil)
    }

    private func loaderKey(moduleURL: URL, shiori2Compatibility: Bool) -> String {
        "\(shiori2Compatibility ? "compat" : "raw"):\(moduleURL.standardizedFileURL.path)"
    }

    private func resolveLoader(moduleURL: URL, shiori2Compatibility: Bool = true) -> ShioriRequesting? {
        let key = loaderKey(moduleURL: moduleURL, shiori2Compatibility: shiori2Compatibility)

        lock.lock()
        if let cached = loaders[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let factory = shiori2Compatibility ? loaderFactory : rawLoaderFactory
        guard let created = factory(moduleURL) else {
            return nil
        }

        lock.lock()
        if let existing = loaders[key] {
            lock.unlock()
            created.unload()
            return existing
        }
        loaders[key] = created
        lock.unlock()
        return created
    }
}
