import AppKit
import CryptoKit
import Testing
@testable import Ourin

@MainActor
private func visibleGraph(_ title: String) -> HanayuGraphView? {
    NSApplication.shared.windows.compactMap { window in
        window.isVisible ? window.contentView as? HanayuGraphView : nil
    }.first { $0.graph.title == title }
}

@MainActor
private func flushGraphChanges() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}

@MainActor
private func verifyBars(_ view: HanayuGraphView) throws {
    #expect(view.graph.style == .bar && view.graph.maximum == 100)
    #expect(view.graph.samples.map(\.label) == ["A", "B"])
    #expect(view.graph.samples.map(\.value) == [25, 75])
    view.window?.displayIfNeeded()
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    // At 3/8 height the left bar is absent and the right bar is present.
    // The same holds at 5/8 on a vertically flipped backing store.
    func pixel(_ x: CGFloat) throws -> NSColor {
        let px = Int(x * CGFloat(bitmap.pixelsWide) / view.bounds.width)
        return try #require(bitmap.colorAt(x: px, y: bitmap.pixelsHigh * 3 / 8)?.usingColorSpace(.sRGB))
    }
    let plot = view.bounds.insetBy(dx: 44, dy: 42)
    let left = try pixel(plot.minX + plot.width / 4)
    let right = try pixel(plot.minX + plot.width * 3 / 4)
    let diff = abs(left.redComponent - right.redComponent) + abs(left.blueComponent - right.blueComponent)
        + abs(left.greenComponent - right.greenComponent)
    #expect(diff > 0.2)
}

@MainActor
struct HanayuSaoriTests {
    private func call(_ module: HanayuSaori, _ arguments: [String], security: String = "local") throws -> Int {
        var headers = ["SecurityLevel": security]
        for (index, value) in arguments.enumerated() { headers["Argument\(index)"] = value }
        let request = SaoriRequest(method: "EXECUTE", target: nil, version: "SAORI/1.0", headers: headers, body: nil)
        return try SaoriProtocol.parseResponse(module.handle(SaoriProtocol.buildRequest(request))).statusCode
    }

    @Test func requiresGUIAndApprovedConfigurationSnapshots() throws {
        let root = try TestGhostFixture.makeRoot("ourin-hanayu")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = URL(fileURLWithPath: try #require(UkagakaModuleABI.physicalPath(for: root)))
        let dll = directory.appendingPathComponent("hanayu.dll")
        let config = directory.appendingPathComponent("hanayu.txt")
        var bytes = MinimalPE.build(exports: ["request"], imports: ["KERNEL32.dll"])
        bytes[0x80 + 23] = 0x20
        bytes[0x80 + 24 + 92] = 16
        try bytes.write(to: dll)
        try Data("probe\n{\ngraph,line\n}".utf8).write(to: config)
        var entry = try WindowsDLLPermissions.inspect(dll, role: .saori, resourcePaths: ["hanayu.txt"])
        #expect(throws: SaoriLoaderError.self) { _ = try HanayuSaori.make(entry: entry, ghostRoot: root) }
        entry.allowGUI = true
        let missingGhost = try HanayuSaori.make(entry: entry, ghostRoot: nil)
        #expect(try call(missingGhost, ["show", "probe", "A", "12"]) == 400)
        try Data("changed".utf8).write(to: config)
        #expect(throws: WindowsDLLPermissions.Problem.changed) {
            _ = try HanayuSaori.make(entry: entry, ghostRoot: root)
        }
        entry.resources = nil
        let noConfig = try HanayuSaori.make(entry: entry, ghostRoot: root)
        #expect(try call(noConfig, ["show", "probe", "A", "12"]) == 400)
    }

    @Test func graphModesAndGhostScopedLifetime() async throws {
        let token = UUID().uuidString
        let text = """
        points
        {
            title,\(token)
            graph,bar
            max=100
        }
        series {
            graph=line
            title=\(token)
        }
        polygon
        {
            graph,radar
            title,\(token)
        }
        usetime
        {
            title,\(token)
        }
        """
        let root = URL(fileURLWithPath: "/private/tmp/\(token)")
        var module: HanayuSaori? = try HanayuSaori(configuration: Data(text.utf8), ghostRoot: root) { url in
            url == root ? .init(label: "累計（分）", value: 123) : nil
        }
        let show = ["show", "points", "A", "25", "B", "75"]
        #expect(try call(module!, show, security: "external") == 311)
        #expect(try call(module!, ["show", "points", "A"]) == 400)
        #expect(try call(module!, ["show", "points", "A", "NaN"]) == 400)
        #expect(try call(module!, ["not-a-command"]) == 400)
        await flushGraphChanges()
        #expect(visibleGraph(token) == nil)
        #expect(try call(module!, show) == 200)
        await flushGraphChanges()
        try verifyBars(#require(visibleGraph(token)))
        for (section, style) in [("series", HanayuSaori.Style.line), ("polygon", .radar)] {
            #expect(try call(module!, ["show", section, "A", "3", "B", "1", "C", "2"]) == 200)
            await flushGraphChanges()
            let view = try #require(visibleGraph(token))
            view.window?.displayIfNeeded()
            #expect(view.graph.style == style)
        }
        #expect(try call(module!, ["hide"]) == 200)
        await flushGraphChanges()
        #expect(visibleGraph(token) == nil)
        #expect(try call(module!, ["show", "usetime"]) == 200)
        await flushGraphChanges()
        #expect(visibleGraph(token)?.graph.samples.first?.value == 123)
        module = nil
        await flushGraphChanges()
        #expect(visibleGraph(token) == nil)
    }
}

/// The configured path is a disposable copy. The Windows entry point is never
/// invoked; the registry resolves the approved PE and substitutes HanayuSaori.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_PE_HANAYU_DIR"] != nil))
@MainActor
struct HanayuGhostTests {
    @Test func approvedGraphViaYayaAndRegistry() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_PE_HANAYU_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/hanayu$"#, options: .regularExpression) != nil)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try #require(UkagakaModuleABI.physicalPath(for: root) == path)
        let config = try #require(WindowsDLLConfiguration.current)
        try #require(config.backend == .emulator && config.resolve("hanayu.dll", in: root, role: .saori) != nil)
        let host = try #require(config.modules.first { $0.path == path + "/hanayu.dll" && $0.role == .saori })
        try #require(host.allowGUI == true && host.managed != true)
        let registry = SaoriRegistry(searchPaths: [root])
        registry.setGhostRoot(root)
        let manager = SaoriManager(registry: registry)
        defer { manager.unloadAll() }
        let title = "Ourin Hanayu Probe"
        let args = ["show", "test", "A", "25", "B", "75"]
        let response = try manager.execute(moduleName: "hanayu", arguments: args)
        try #require(response.statusCode == 200)
        await flushGraphChanges()
        try verifyBars(#require(visibleGraph(title)))
        manager.unloadModule(named: "hanayu.dll")
        await flushGraphChanges()
        #expect(visibleGraph(title) == nil)

        let file = root.appendingPathComponent("ourin-hanayu-\(UUID().uuidString).dic")
        let script = """
        OnShowProbe { FUNCTIONEX('./hanayu', 'show', 'test', 'A', '25', 'B', '75') }
        OnHideProbe { FUNCTIONEX('./hanayu', 'hide') }

        """
        try Data(script.utf8).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let context = ShioriRuntimeLoadContext(
            ghostURL: root, ghostRoot: root, moduleName: "yaya.dll",
            dictionaryEntries: [DicEntry(path: file.lastPathComponent, encoding: "UTF-8",
                                         sourceConfig: "yaya.txt", sourceLine: 1)]
        )
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        try #require(runtime.kind == .yaya && runtime.load(context: context))
        defer { runtime.unload() }
        _ = runtime.request(method: "GET", id: "OnShowProbe", timeout: 10)
        await flushGraphChanges()
        try verifyBars(#require(visibleGraph(title)))
        _ = runtime.request(method: "GET", id: "OnHideProbe", timeout: 10)
        await flushGraphChanges()
        #expect(visibleGraph(title) == nil)
    }
}
