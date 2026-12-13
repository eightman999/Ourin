import Foundation
import Darwin
import Testing
@testable import Ourin

@Suite(.serialized)
struct KawariEngineTests {
    private static var module: URL {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return ProcessInfo.processInfo.environment["OURIN_KAWARI_ENGINE"]
            .map { URL(fileURLWithPath: $0) }
            ?? repository.appendingPathComponent("build/engines/kawari/libkawari_shiori.dylib")
    }

    private var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engines/kawari/example/kawarirc.kis")
    }

    @Test
    func recognizesOnlyScopedKawariConfigurations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func recognize(_ name: String) -> BundledShioriEngine? {
            BundledShioriEngine.recognize(moduleName: name, ghostRoot: root)
        }
        guard #available(macOS 13.0, *) else {
            #expect(recognize("kawari.dll") == nil)
            #expect(BundledShioriEngine.bundledURL(for: .kawari) == nil)
            return
        }
        #expect(recognize("kawari.dll") == .kawari)
        #expect(recognize("KOSUI.DLL") == .kawari)
        let generic = "Scripts\\SHIORI.DLL"
        let script = directory.appendingPathComponent("kawarirc.kis")
        try Data("# =kis\n# =end".utf8).write(to: script)
        #expect(recognize(generic) == nil)
        try Data(contentsOf: fixture).write(to: script)
        #expect(recognize(generic) == .kawari)
        #expect(recognize("shiori.dll") == nil)
        #expect(recognize("scripts/other.dll") == nil)
        #expect(recognize("scripts/../scripts/shiori.dll") == nil)
        try Data("dic,hello.dic".utf8).write(to: directory.appendingPathComponent("shiori.txt"))
        #expect(recognize(generic) == nil)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("kawarirc.kis"), withDestinationURL: fixture)
        #expect(recognize("shiori.dll") == nil)
    }

    @Test
    @available(macOS 13.0, *)
    func bundledEngineLoadsGenericShiori() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let master = root.appendingPathComponent("ghost/master")
        try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.copyItem(at: fixture, to: master.appendingPathComponent("kawarirc.kis"))
        let context = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: "shiori.dll")
        #expect(ShioriEnginePlugins.matching(context: context) == nil)
        let library = try #require(BundledShioriEngine.bundledURL(for: .kawari))
        #expect(library.lastPathComponent == "libkawari_shiori.dylib")
        #expect(BundledShioriEngine.resolveModuleURL(moduleName: context.moduleName,
            ghostURL: root, ghostRoot: master) == library)
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        defer { runtime.unload() }
        #expect(runtime.kind == .native)
        try #require(runtime.load(context: context))
        #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 5)?.value == #"\0桜鈴・華和梨起動\e"#)
        #expect(runtime.request(method: "GET", id: "OnEcho", refs: ["同梱😀"], timeout: 5)?.value == "同梱😀")
    }

    @Test
    @available(macOS 13.0, *)
    func bundledEngineReadsWindowsJapaneseAcrossConversionBuffers() throws {
        let directory = try TestGhostFixture.makeRoot("kawari-cp932")
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = String(repeating: "表ソ・華和梨と日本語", count: 150)
        let script = "System.Callback.OnGET: " + text + "\r\n"
        let bytes = try #require(script.data(using: .shiftJIS))
        try bytes.write(to: directory.appendingPathComponent("kawarirc.kis"))
        let module = try #require(BundledShioriEngine.bundledURL(for: .kawari))
        let loader = try NativeShioriModule(url: module, loadDirectory: directory)
        defer { loader.unload() }
        let request = Data("GET SHIORI/3.0\r\nID: OnFirstBoot\r\nCharset: UTF-8\r\n\r\n".utf8)
        let answer = try #require(loader.request(request))
        let wire = try #require(String(data: answer, encoding: .utf8))
        let exact = ShioriWireCodec.parseResponse(wire)?.value == text
        #expect(exact)
        #expect(try Data(contentsOf: directory.appendingPathComponent("kawarirc.kis")) == bytes)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: module.path),
                   "Build the real KAWARI engine: bash engines/kawari/build.sh"), arguments: [false, true])
    func realEngineLifecycleAndPersistence(isolated: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Ourin-華和梨-\(UUID().uuidString)")
        let dictionary = root.appendingPathComponent("ghost/master/辞書")
        try FileManager.default.createDirectory(at: dictionary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: fixture, to: dictionary.appendingPathComponent("kawarirc.kis"))
        let module = Self.module
        for pass in 0..<2 {
            let loader = try #require(ShioriLoader(moduleURL: module,
                xpcServiceName: isolated ? "jp.ourin.shiori" : nil, loadDirectory: dictionary))
            defer { loader.unload() }
            func request(_ id: String, ref: String? = nil, method: String = "GET") throws -> ShioriRuntimeResponse {
                let wire = ShioriWireCodec.makeRequest(method: method, id: id,
                    headers: ["SecurityLevel": "local"], refs: ref.map { [$0] } ?? [])
                let answer = try #require(loader.request(wire))
                return try #require(ShioriWireCodec.parseResponse(answer))
            }
            #expect(try request("OnBoot").value == #"\0桜鈴・華和梨起動\e"#)
            #expect(try request("OnEcho", ref: "表ソ・日本語😀").value == "表ソ・日本語😀")
            #expect(try request("OnUnknown", method: "NOTIFY").status == 204)
            if pass == 0 {
                #expect(try request("OnSet", ref: "保存値・桜鈴😀").value == "saved")
            } else {
                #expect(try request("OnRead").value == "保存値・桜鈴😀")
            }
            #expect(try request("OnClose").value == #"\0華和梨終了\-"#)
            loader.unload()
            #expect(loader.request("GET SHIORI/3.0\r\n\r\n") == nil)
            #expect(FileManager.default.fileExists(atPath: dictionary.appendingPathComponent("state.kis").path))
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: module.path),
                   "Build the real KAWARI engine: bash engines/kawari/build.sh"))
    func productionFactoryUsesGhostLocalPortAndNestedDictionary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Ourin-Kawari-Factory-\(UUID().uuidString)")
        let master = root.appendingPathComponent("ghost/master")
        let dictionary = master.appendingPathComponent("辞書")
        try FileManager.default.createDirectory(at: dictionary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: fixture, to: dictionary.appendingPathComponent("kawarirc.kis"))
        let localModule = dictionary.appendingPathComponent("libkawari.dylib")
        try FileManager.default.copyItem(at: Self.module, to: localModule)
        try FileManager.default.copyItem(at: Self.module.appendingPathExtension("plist"),
                                         to: localModule.appendingPathExtension("plist"))
        let moduleName = "辞書\\kawari.dll"
        let context = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: moduleName)
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        defer { runtime.unload() }
        #expect(runtime.kind == .native)
        #expect(runtime.load(context: context))
        #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 5)?.value == #"\0桜鈴・華和梨起動\e"#)
        #expect(runtime.request(method: "GET", id: "OnEcho", refs: ["別processの華和梨😀"], timeout: 5)?.value == "別processの華和梨😀")
        runtime.unload()
        #expect(!runtime.isLoaded)
    }
}

/// Optional, local-only probe. Copy just the reviewed dictionary files to a fresh
/// workspace, so neither a native sidecar nor state from another run is loaded.
@Suite(.serialized)
struct KawariIsolatedGhostTests {
    private static let variable = "OURIN_KAWARI_TEST_GHOST"

    private func isPhysicalPath(_ path: String) -> Bool {
        guard let resolved = path.withCString({ realpath($0, nil) }) else { return false }
        defer { free(resolved) }
        return String(cString: resolved) == path
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment[variable]?.isEmpty == false,
                   "Requires an isolated ikaga-test/ikaga dictionary copy under /private/tmp."))
    @available(macOS 13.0, *)
    func bundledKawariAnswersBootEvents() throws {
        let environment = ProcessInfo.processInfo.environment
        let source = try #require(environment[Self.variable])
        try #require(source.range(of: #"^/private/tmp/ourin-[A-Za-z0-9.-]+/ikaga-test/ikaga$"#,
                                  options: .regularExpression) != nil)
        try #require(isPhysicalPath(source))
        try #require((environment["OURIN_SHIORI_ENGINE_PLUGINS"] ?? "").isEmpty)
        let workspace = URL(fileURLWithPath: source).deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = workspace.appendingPathComponent("ghost/ikaga")
        let master = root.appendingPathComponent("ghost/master")
        let fm = FileManager.default
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false)
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = workspace
        defer {
            OurinPaths.testBaseOverride = previous
            try? fm.removeItem(at: workspace)
        }
        try fm.createDirectory(at: master.appendingPathComponent("dict"), withIntermediateDirectories: true)
        let dictionaries = ["communicate", "event", "materialize", "menu", "mouse", "resource", "sentence", "time"]
        let files = ["descript.txt", "kawarirc.kis", "dict/word.txt"] + dictionaries.map { "dict/\($0).kis" }
        for file in files {
            let path = source + "/ghost/master/" + file
            try #require(isPhysicalPath(path))
            let url = URL(fileURLWithPath: path)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            try #require(info.isRegularFile == true && (1...1_048_576).contains(info.fileSize ?? 0))
            let data = try Data(contentsOf: url)
            let isText = !data.starts(with: [0x4d, 0x5a]) && !data.contains(0)
            try #require(isText)
            try data.write(to: master.appendingPathComponent(file), options: .withoutOverwriting)
        }

        let config = try #require(GhostConfiguration.load(from: master))
        let module = ShioriRuntimeFactory.moduleName(for: config)
        try #require(module == "shiori.dll")
        let context = prepareYayaDictionaries(ShioriRuntimeLoadContext(
            ghostURL: root, ghostRoot: master, moduleName: module))
        try #require(ShioriEnginePlugins.matching(context: context) == nil)
        try #require(BundledShioriEngine.recognize(moduleName: module, ghostRoot: master) == .kawari)
        let bundled = try #require(BundledShioriEngine.bundledURL(for: .kawari))
        try #require(BundledShioriEngine.resolveModuleURL(moduleName: module, ghostURL: root, ghostRoot: master) == bundled)
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        try #require(runtime.kind == .native)
        defer { runtime.unload() }
        try #require(runtime.load(context: context))
        for (event, reference) in [("OnFirstBoot", "0"), ("OnBoot", "master"), ("OnClose", "user")] {
            let response = runtime.request(method: "GET", id: event, headers: ["SecurityLevel": "local"],
                                           refs: [reference], timeout: 5)
            // Never render the script or include its contents in test diagnostics.
            let status = response?.status
            let script = response?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let readable = script.unicodeScalars.contains { (0x3040...0x30ff).contains($0.value) }
                && !script.contains("\u{fffd}")
            #expect(status == 200, "\(event) SHIORI response")
            #expect(readable, "\(event) returned Japanese text without replacement characters")
        }
        runtime.unload()
        #expect(!runtime.isLoaded)
    }
}
