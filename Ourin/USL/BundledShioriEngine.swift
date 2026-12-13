import Foundation

/// Named Windows SHIORI modules with a pinned macOS implementation bundled by Ourin.
enum BundledShioriEngine: String, CaseIterable {
    case kagari
    case kawari
    case akari
    case eseShiori = "ese-shiori"
    case niseShiori = "niseshiori"
    case shino
    case hisui
    case yuhna
    case misaka

    static func recognize(moduleName: String, ghostRoot: URL) -> Self? {
        let normalized = moduleName.replacingOccurrences(of: "\\", with: "/")
        let stem = URL(fileURLWithPath: normalized).deletingPathExtension().lastPathComponent.lowercased()
        let name = stem.hasPrefix("lib") ? String(stem.dropFirst(3)) : stem
        if name == "kawari" || name == "kosui" || name == "shiori" {
            guard #available(macOS 13.0, *),
                  !normalized.contains(":"),
                  (try? ShioriEnginePlugins.containedURL(normalized, in: ghostRoot)) != nil else { return nil }
            let context = ShioriRuntimeLoadContext(ghostURL: ghostRoot, ghostRoot: ghostRoot, moduleName: normalized)
            guard let directory = ShioriEnginePlugins.dictionaryDirectory(for: context),
                  directory.resolvingSymlinksInPath().pathComponents.starts(with: ghostRoot.resolvingSymlinksInPath().pathComponents)
            else { return nil }
            // Preserve the existing renamed-YAYA route when the DLL has its own dictionary config.
            if let config = UkagakaModuleABI.resolveCaseInsensitive(stem + ".txt", in: directory),
               let text = configurationPrefix(config, in: directory) {
                let settings = LegacyDescriptor.parseDictionary(text)
                if ["dic", "dicdir", "include"].contains(where: {
                    settings[$0].map { !$0.isEmpty && !$0.hasPrefix("//") } ?? false
                }) { return nil }
            }
            if name != "shiori" { return .kawari }
            // shiori.dll is also the descriptor default. Check the actual startup script.
            guard (normalized as NSString).lastPathComponent.lowercased() == "shiori.dll",
                  let script = UkagakaModuleABI.resolveCaseInsensitive("kawarirc.kis", in: directory),
                  let text = configurationPrefix(script, in: directory) else { return nil }
            let lines = text.lowercased().split(whereSeparator: { $0.isNewline }).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            return (lines.contains("=kis") && lines.contains("=end"))
                || lines.contains(where: { $0.hasPrefix("system.callback.") && $0.contains(":") }) ? .kawari : nil
        }
        return Self(rawValue: name == "nise-shiori" ? "niseshiori" : name)
    }

    private static func configurationPrefix(_ file: URL, in directory: URL) -> String? {
        let resolved = file.resolvingSymlinksInPath()
        guard resolved.pathComponents.starts(with: directory.resolvingSymlinksInPath().pathComponents),
              (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: resolved) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: 65536) else { return nil }
        // Only ASCII directives are relevant, including in a partial Shift-JIS prefix.
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A ghost-local macOS module takes precedence over the bundled engine.
    static func resolveModuleURL(moduleName: String, ghostURL: URL, ghostRoot: URL) -> URL? {
        if let local = ShioriLoader.find(name: moduleName, in: ShioriLoader.searchPaths(base: ghostURL)) { return local }
        guard let engine = recognize(moduleName: moduleName, ghostRoot: ghostRoot) else { return nil }
        return bundledURL(for: engine)
    }

    static func bundledURL(for engine: Self) -> URL? {
        if engine == .kagari, let override = ProcessInfo.processInfo.environment["OURIN_KAGARI_ENGINE"], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        var directories: [URL] = []
        if let frameworks = Bundle.main.privateFrameworksURL { directories.append(frameworks) }
        if let executable = Bundle.main.executableURL {
            directories.append(executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Frameworks"))
        }
        if let resources = Bundle.main.resourceURL { directories.append(resources.appendingPathComponent("Engines")) }
        let names: [String]
        switch engine {
        case .kagari: names = ["libkagari.dylib", "kagari.dylib", "libkagari.so"]
        case .kawari:
            guard #available(macOS 13.0, *) else { return nil }
            names = ["libkawari_shiori.dylib"]
        default: names = ["lib\(engine.rawValue).dylib"]
        }
        for directory in directories {
            for name in names {
                if let url = UkagakaModuleABI.resolveCaseInsensitive(name, in: directory) { return url }
            }
        }
        return nil
    }
}
