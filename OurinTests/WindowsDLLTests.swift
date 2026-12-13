import AppKit
import CryptoKit
import Testing
@testable import Ourin

struct WindowsDLLPolicyTests {
    @Test func emulatorNeverInheritsAWineHost() throws {
        let decoder = JSONDecoder()
        let raw = Data(#"{"modules":[],"backend":"emulator"}"#.utf8)
        let config = try decoder.decode(WindowsDLLConfiguration.self, from: raw)
        #expect(config.backend == .emulator)
        #expect(config.wine == nil && config.prefix == nil && config.helpers == nil)
        let previous = Data(#"{"modules":[],"wine":"/a","prefix":"/b","helpers":"/c"}"#.utf8)
        #expect(try decoder.decode(WindowsDLLConfiguration.self, from: previous).backend == .wine)
        for malformed in [
            #"{"modules":[]}"#,
            #"{"modules":[],"backend":"wine","wine":"/w"}"#,
            #"{"modules":[],"backend":"emulator","helpers":"/other"}"#,
            #"{"modules":[],"backend":"emulator","wine":"/other"}"#,
            #"{"modules":[],"backend":"emulator","prefix":"/other"}"#,
            #"{"modules":[],"backend":"unknown"}"#
        ] {
            #expect(throws: DecodingError.self) {
                _ = try decoder.decode(WindowsDLLConfiguration.self, from: Data(malformed.utf8))
            }
        }
    }

    @Test func localPathRoleAndHashAreAllRequired() throws {
        let root = try TestGhostFixture.makeRoot("ourin-dll-policy").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("sample.dll")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CORE_SAMPLES/yaya-shiori-500/OriginalAya/aya5.dll")
        let data = try Data(contentsOf: source)
        try data.write(to: url)
        try Data().write(to: root.appendingPathComponent("ourin-dll32.exe"))
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let canonical = try #require(UkagakaModuleABI.physicalPath(for: url))
        let config = WindowsDLLConfiguration(wine: "/invalid", prefix: root.path, helpers: root.path,
                                             modules: [.init(role: .shiori, path: canonical, sha256: digest)])
        #expect(config.resolve("nested\\sample.dll", in: root, role: .shiori)?.url.path == canonical)
        #expect(config.resolve("nested/sample.dll", in: root, role: .shiori, onlyIfPreferred: true) == nil)
        #expect(config.resolve("nested/sample.dll", in: root, role: .plugin) == nil)
        #expect(config.resolve("nested/sample.dll", in: root, role: .saori) == nil)
        #expect(config.resolve(url.path, in: root, role: .shiori) == nil)
        #expect(config.resolve("../nested/sample.dll", in: folder, role: .shiori) == nil)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: folder)
        #expect(config.resolve("alias/sample.dll", in: root, role: .shiori) == nil)
        try (data + Data([0])).write(to: url)
        #expect(config.resolve("nested/sample.dll", in: root, role: .shiori) == nil)
        let pe = data[0x3c..<0x40].reversed().reduce(0) { $0 << 8 | Int($1) }
        var notDLL = data
        notDLL[pe + 23] &= ~0x20
        #expect(try #require(PEImageInfo.parse(notDLL)).supportsWindowsHost == false)
        var arm64 = data
        arm64[pe + 4] = 0x64
        arm64[pe + 5] = 0xaa
        #expect(try #require(PEImageInfo.parse(arm64)).supportsWindowsHost == false)
    }
}

/// Run with the disposable tree created by engines/windows-dll/fixtures.sh.
/// Nothing in this suite selects a DLL from the user's installed ghosts.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_DLL_TEST_ROOT"] != nil))
@MainActor
struct WindowsDLLIntegrationTests {
    private func fixture() throws -> URL {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_DLL_TEST_ROOT"])
        try #require(path.hasPrefix("/private/tmp/ourin-dll-test."))
        try #require(WindowsDLLConfiguration.current != nil)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    @Test func onlyExplicitPreferenceOverridesTheBuiltInEngine() throws {
        let root = try fixture().appendingPathComponent("ghost/sample")
        let master = root.appendingPathComponent("ghost/master")
        let normal = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: "yaya.dll",
                                              dictionaryBase: master)
        #expect(ShioriRuntimeFactory.makeRuntime(context: normal)?.kind == .yaya)
        let preferred = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: "preferred/yaya.dll",
                                                 dictionaryBase: master)
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: preferred))
        #expect(runtime.kind == .windowsDLL)
        try #require(runtime.load(context: preferred))
        defer { runtime.unload() }
        #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 3)?.value == "あ")
        let native = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: preferred.moduleName,
                                             nativeModuleOverride: true)
        #expect(ShioriRuntimeFactory.makeRuntime(context: native)?.kind == .native)
    }

    @Test func hostRejectsAChangeAfterResolution() throws {
        let root = try fixture()
        let config = try #require(WindowsDLLConfiguration.current)
        let file = root.appendingPathComponent(UUID().uuidString + ".dll")
        try FileManager.default.copyItem(at: root.appendingPathComponent("helpers/test64.dll"), to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try Data(contentsOf: file)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let local = WindowsDLLConfiguration(wine: config.wine, prefix: config.prefix, helpers: config.helpers,
                                            modules: [.init(role: .shiori, path: file.path, sha256: digest)],
                                            backend: config.backend)
        let module = try #require(local.resolve(file.lastPathComponent, in: root, role: .shiori))
        // The Windows loader accepts a trailing byte. Only the second digest check can reject it here.
        try (data + Data([0])).write(to: file, options: .atomic)
        #expect(!module.load())
        #expect(!module.isLoaded)
    }

    @Test func shioriBothArchitecturesAndLegacyConversion() throws {
        let root = try fixture().appendingPathComponent("ghost/sample")
        let master = root.appendingPathComponent("ghost/master")
        for name in ["栞\\CUSTOM.dll", "Modern.dll", "multi.dll", "stateless.dll"] {
            let context = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: name)
            let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
            #expect(runtime.kind == .windowsDLL)
            try #require(runtime.load(context: context))
            #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 3)?.value == "あ")
            #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 3)?.value == "second")
            runtime.unload()
            #expect(!runtime.isLoaded)
            #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 1) == nil)
        }
        let legacy = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: "Modern.dll",
                                              communication: .init(version: "SHIORI/2.2"))
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: legacy))
        try #require(runtime.load(context: legacy))
        defer { runtime.unload() }
        #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 3)?.value == "legacy")
    }

    @Test func bootMovesThenRespondsToKeyboardInGhostWindow() async throws {
        let root = try fixture().appendingPathComponent("ghost/sample")
        let shell = try TestGhostFixture.makeShell(in: root)
        try TestGhostFixture.writeGreenKeyedPNG(to: shell.appendingPathComponent("surface0.png"))
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        var boot: GhostBootResult?
        manager.start(bootRequest: nil) { _, result in boot = result }
        try await waitUntil { boot != nil }
        try #require(boot?.succeeded == true)
        #expect(manager.shioriRuntime?.kind == .windowsDLL)
        #expect(manager.getBalloonVM(for: 0).text.contains("ready"))
        #expect(manager.keyboardGamepad.connected)
        let window = try #require(manager.characterWindows[0])
        #expect(window.isVisible)
        #expect(EventBridge.shared.routeGamepadKey(87, down: true, window: window))
        try await waitUntil(timeoutNanoseconds: 3_000_000_000) {
            manager.getBalloonVM(for: 0).text.contains("pressed")
        }
        #expect(manager.getBalloonVM(for: 0).text.contains("pressed"))
        _ = EventBridge.shared.routeGamepadKey(87, down: false, window: window)
    }

    @Test func registryDispatchesMenuAndSAORIHandshakesOnce() async throws {
        let root = try fixture()
        let registry = PluginRegistry()
        do {
            let previous = OurinPaths.testBaseOverride
            OurinPaths.testBaseOverride = root
            defer { OurinPaths.testBaseOverride = previous }
            registry.discoverAndLoad()
        }
        defer { registry.unloadAll() }
        let entry = try #require(registry.compatibilityEntries.first { $0.id == "ourin-win-echo" })
        #expect(entry.executionState == .windowsDLL)
        #expect(!entry.native && entry.canDispatchRequests)
        #expect(entry.compatibilityPath.hasSuffix("/bin/Echo.dll"))
        let plugin = try #require(registry.plugins.first { $0.windowsDLL != nil })
        #expect(try plugin.version() == "fixture")
        let boot = try plugin.get(id: "OnGhostBoot")
        #expect(boot.value == "fixture")
        #expect(OurinPluginEventBridge.transportAction(from: boot, notifyOnly: false) == nil)
        let dispatcher = PluginEventDispatcher(registry: registry)
        defer { dispatcher.stop() }
        let ghost = GhostManager(ghostURL: root.appendingPathComponent("ghost/sample"))
        let token = EventBridge.shared.register(runtime: nil, ghostManager: ghost)
        defer {
            EventBridge.shared.unregister(token)
            _ = ghost.shutdown()
        }
        dispatcher.onMenuExec(menuItemID: "echo", targetPluginID: entry.id, windows: [], ghostName: "test",
                              shellName: "master", ghostID: "1", path: root.path, callerGhost: ghost)
        try await waitUntil(timeoutNanoseconds: 3_000_000_000) {
            ghost.getBalloonVM(for: 0).text.contains("menu")
        }
        #expect(ghost.getBalloonVM(for: 0).text == "menu")

        let modules = SaoriRegistry(searchPaths: [root.appendingPathComponent("saori")])
        let manager = SaoriManager(registry: modules)
        defer { manager.unloadAll() }
        for name in ["Addon", "Addon.dll"] {
            let response = try manager.execute(moduleName: name, arguments: ["test"])
            #expect(response.headerValue("Result") == "echoed")
        }
        #expect(modules.loadedModule(named: "Addon.dll") != nil)
        #expect(throws: SaoriLoaderError.self) {
            _ = try manager.request(moduleName: "Addon.dll", requestText: "ID: OnExit\r\n")
        }
        #expect(modules.loadedModule(named: "Addon") == nil)
        #expect(try manager.execute(moduleName: "Addon", arguments: ["test"]).headerValue("Result") == "echoed")
        manager.unloadModule(named: "Addon.dll")
        #expect(modules.loadedModule(named: "Addon.dll") == nil)
    }

    @Test func obsoleteMigrationRecordDoesNotHideApprovedOriginalDLL() throws {
        let root = try fixture()
        let package = root.appendingPathComponent("plugin/echo")
        let install = package.appendingPathComponent("install.txt")
        try Data("type,plugin\ndirectory,echo\n".utf8).write(to: install, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: install) }
        let bundle = package.appendingPathComponent("\(UUID().uuidString).plugin")
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let record = OurinManifest(
            source: .init(filename: "Echo.dll", kind: "pe32-dll", sspPluginId: "ourin-win-echo"),
            mode: .scaffold
        )
        try record.write(to: resources.appendingPathComponent("ourin.json"))
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer { OurinPaths.testBaseOverride = previous }
        let registry = PluginRegistry()
        registry.discoverAndLoad()
        defer { registry.unloadAll() }
        let entry = try #require(registry.compatibilityEntries.first { $0.id == "ourin-win-echo" })
        #expect(entry.executionState == .windowsDLL)
        #expect(entry.executablePath.hasSuffix("/bin/Echo.dll"))
        #expect(registry.plugins.allSatisfy { $0.url != bundle })
    }

    @Test func sharedValueBootstrapAndProcessDeath() throws {
        let root = try fixture().appendingPathComponent("retry")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer { OurinPaths.testBaseOverride = previous }
        let registry = PluginRegistry()
        registry.discoverAndLoad()
        defer { registry.unloadAll() }
        let plugin = try #require(registry.plugins.first { $0.windowsDLL != nil })
        #expect(registry.compatibilityEntries.first?.executionState == .windowsDLL)
        let original = root.appendingPathComponent("plugin/firstload/values.dat")
        let state: URL
        if plugin.windowsDLL?.backend == .emulator {
            state = try #require(plugin.windowsDLL?.emulatorStateURL)
            #expect(!FileManager.default.fileExists(atPath: original.path))
            #expect(state.path.hasPrefix(root.path + "/Ourin-WindowsDLL-Data/"))
        } else {
            state = original
        }
        #expect(try Data(contentsOf: state) == Data("init".utf8))
        #expect(try plugin.version() == "fixture")
        #expect(plugin.send(Data("ID: OnExit\r\n".utf8)) == nil)
        #expect(registry.compatibilityEntries.first?.executionState == .metadataOnly)
        #expect(registry.compatibilityEntries.first?.canDispatchRequests == false)
        #expect(try Data(contentsOf: state) == Data("init".utf8))
    }

    @Test func unsupportedLibrariesFailWithoutLaunchingWindows() throws {
        guard let config = WindowsDLLConfiguration.current, config.backend == .emulator else { return }
        let root = try fixture().appendingPathComponent("ghost/sample/ghost/master")
        for name in ["unsupported32.dll", "unsupported64.dll"] {
            let dll = try #require(config.resolve(name, in: root, role: .shiori))
            #expect(dll.backend == .emulator)
            #expect(!dll.load())
            #expect(!dll.isLoaded)
        }
    }

    @Test func dictionariesAreExplicitAndRecheckedByBothArchitectures() throws {
        guard let config = WindowsDLLConfiguration.current, config.backend == .emulator else { return }
        let master = try fixture().appendingPathComponent("ghost/sample/ghost/master")
        for name in ["resource32.dll", "resource64.dll"] {
            let dll = try #require(config.resolve(name, in: master, role: .shiori))
            defer { dll.unload() }
            try #require(dll.load())
            let request = Data("GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n".utf8)
            #expect(dll.request(request)?.starts(with: "SHIORI/3.0 200".utf8) == true)
            dll.unload()
            let original = try #require(config.modules.first { $0.path == dll.url.path })
            for resources in [nil, [WindowsDLLConfiguration.Resource(
                path: "辞書/input.dic", sha256: String(repeating: "0", count: 64)
            )]] {
                var expired = original
                expired.resources = resources
                let alternate = WindowsDLLConfiguration(modules: [expired], backend: .emulator)
                let blocked = try #require(alternate.resolve(name, in: master, role: .shiori))
                #expect(!blocked.load())
                #expect(!blocked.isLoaded)
            }
        }
    }

    @Test func yayaFunctionExReachesTheWindowsSaori() throws {
        let root = try fixture()
        let source = root.appendingPathComponent("call.dic")
        try "OnCall { FUNCTIONEX('./saori/Addon', 'test') }\n".write(to: source, atomically: true, encoding: .utf8)
        let context = ShioriRuntimeLoadContext(
            ghostURL: root, ghostRoot: root, moduleName: "yaya.dll",
            dictionaryEntries: [DicEntry(path: "call.dic", encoding: "UTF-8", sourceConfig: "yaya.txt", sourceLine: 1)]
        )
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        #expect(runtime.kind == .yaya)
        try #require(runtime.load(context: context))
        defer { runtime.unload() }
        #expect(runtime.request(method: "GET", id: "OnCall", timeout: 10)?.value == "echoed")
    }

    @Test func binaryAndFailureBoundaries() throws {
        let root = try fixture().appendingPathComponent("ghost/sample/ghost/master")
        let module = try #require(WindowsDLLConfiguration.current?.resolve("Modern.dll", in: root, role: .shiori))
        try #require(module.load())
        defer { module.unload() }
        let packet = Data(repeating: 0x00, count: 131_072) + Data([0xff, 0x00, 0x02])
        #expect(module.request(packet) == packet)
        let start = ProcessInfo.processInfo.systemUptime
        #expect(module.request(Data("ID: OnTimeout\r\n".utf8), timeout: 0.1) == nil)
        #expect(ProcessInfo.processInfo.systemUptime - start < 3)
        #expect(!module.isLoaded)
        #expect(module.request(packet) == nil)
        try #require(module.load())
        #expect(module.request(Data("ID: OnBadLength\r\n".utf8)) == nil)
        #expect(!module.isLoaded)
    }

}
