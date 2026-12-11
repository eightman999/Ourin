import Testing
import Foundation
@testable import Ourin

struct ShioriRuntimeTests {
    private func makeRestartableHelper() throws -> (directory: URL, executable: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Ourin-RuntimeHelper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("helper.zsh")
        let script = #"""
        #!/bin/zsh
        while IFS= read -r line; do
          case "$line" in
            *'"cmd":"load"'*)
              print -r -- "$line" >> "${0:A:h}/load.log"
              print -r -- '{"ok":true,"status":200,"loaded_dics":[]}'
              ;;
            *'"id":"capability"'*)
              print -r -- '{"ok":true,"status":204}'
              ;;
            *'"id":"Hang"'*)
              trap '' TERM
              while true; do :; done
              ;;
            *)
              print -r -- '{"ok":true,"status":200,"value":"restored"}'
              ;;
          esac
        done
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return (directory, executable)
    }

    private final class FakeLoader: ShioriRequesting {
        var response: String?
        var requests: [String] = []
        var unloadCount = 0

        init(response: String?) {
            self.response = response
        }

        func request(_ text: String) -> String? {
            requests.append(text)
            return response
        }

        func unload() {
            unloadCount += 1
        }
    }

    private final class FakeRuntime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var requestedIDs: [String] = []
        var unloadCount = 0

        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func request(
            method: String,
            id: String,
            headers: [String : String],
            refs: [String],
            timeout: TimeInterval
        ) -> ShioriRuntimeResponse? {
            requestedIDs.append(id)
            return ShioriRuntimeResponse(ok: true, status: 204)
        }
        func unload() {
            unloadCount += 1
            isLoaded = false
        }
    }

    @Test
    func makotoWireUsesTranslatorProtocolAndStringHeader() throws {
        let request = MakotoWireCodec.makeRequest("\\0こんにちは\\e")
        #expect(request.hasPrefix("TRANSLATE Sentence MAKOTO/2.0\r\n"))
        #expect(request.contains("Charset: UTF-8\r\n"))
        #expect(request.contains("Sender: Ourin\r\n"))
        #expect(request.contains("String: \\0こんにちは\\e\r\n"))
        #expect(request.hasSuffix("\r\n\r\n"))

        #expect(MakotoWireCodec.parseResponse(
            "MAKOTO/2.0 200 OK\r\nCharset: UTF-8\r\nString: \\0翻訳済み\\e\r\n\r\n"
        ) == "\\0翻訳済み\\e")
        #expect(MakotoWireCodec.parseResponse(
            "MAKOTO/2.0 200 OK\r\nString:   padded  \r\n\r\n"
        ) == "  padded  ")
        #expect(MakotoWireCodec.parseResponse("MAKOTO/2.0 204 No Content\r\n\r\n") == nil)
    }

    @Test
    func makotoTranslatorFailsOpenAtPipelineBoundary() throws {
        let fake = FakeLoader(response: "MAKOTO/2.0 200 OK\r\nString: translated\r\n\r\n")
        let translator = MakotoTranslator(loader: fake)
        #expect(translator.translate("original") == "translated")
        let request = try #require(fake.requests.first)
        #expect(request.contains("String: original\r\n"))
        translator.unload()
        #expect(fake.unloadCount == 1)
    }

    @Test
    func shioriRuntimeCacheReusesMatchingContextAndEvictsWithDestroy() throws {
        let base = URL(fileURLWithPath: "/tmp/cache-fixture")
        let contextA = ShioriRuntimeLoadContext(
            ghostURL: base.appendingPathComponent("a"),
            ghostRoot: base.appendingPathComponent("a/ghost/master"),
            moduleName: "a.dylib",
            communication: .init(cache: true)
        )
        let contextB = ShioriRuntimeLoadContext(
            ghostURL: base.appendingPathComponent("b"),
            ghostRoot: base.appendingPathComponent("b/ghost/master"),
            moduleName: "b.dylib",
            communication: .init(cache: true)
        )
        let first = FakeRuntime()
        let second = FakeRuntime()
        let cache = ShioriRuntimeCache(capacity: 1)

        cache.store(runtime: first, context: contextA)
        #expect(cache.count == 1)
        cache.store(runtime: second, context: contextB)
        #expect(first.requestedIDs == ["OnDestroy"])
        #expect(first.unloadCount == 1)
        #expect(cache.take(context: contextA) == nil)
        #expect(cache.take(context: contextB) === second)
        #expect(second.unloadCount == 0)
    }

    @Test
    func shioriRuntimeCacheRemoveAllDestroysEveryRuntime() {
        let base = URL(fileURLWithPath: "/tmp/cache-remove-all")
        let context = ShioriRuntimeLoadContext(
            ghostURL: base,
            ghostRoot: base.appendingPathComponent("ghost/master"),
            moduleName: "shiori.dylib",
            communication: .init(cache: true)
        )
        let runtime = FakeRuntime()
        let cache = ShioriRuntimeCache()
        cache.store(runtime: runtime, context: context)
        cache.removeAll()
        #expect(runtime.requestedIDs == ["OnDestroy"])
        #expect(runtime.unloadCount == 1)
        #expect(cache.count == 0)
    }

    @Test
    func runtimeFactoryRecognizesProcessNames() {
        #expect(ShioriRuntimeFactory.kind(for: "yaya.dll") == .yaya)
        #expect(ShioriRuntimeFactory.kind(for: "/tmp/libYAYA.dylib") == .yaya)
        #expect(ShioriRuntimeFactory.kind(for: "/tmp/satori_core") == .satori)
        #expect(ShioriRuntimeFactory.kind(for: "SATORIYA.DLL") == .satori)
        #expect(ShioriRuntimeFactory.kind(for: "shiori.bundle") == .native)
    }

    @MainActor
    @Test
    func renamedYayaPreservesModuleRootAndUsesTaromatiDictionaryLayout() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer { OurinPaths.testBaseOverride = previous }

        let ghost = base.appendingPathComponent("taromati-fixture")
        let master = ghost.appendingPathComponent("ghost/master")
        let shiori = master.appendingPathComponent("shiori")
        let dictionaries = master.appendingPathComponent("dic")
        try FileManager.default.createDirectory(at: shiori, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dictionaries.appendingPathComponent("nested/deep"),
                                                withIntermediateDirectories: true)
        try Data([0x4D, 0x5A]).write(to: shiori.appendingPathComponent("aya.dll"))
        try "include, aya_common.txt\n".write(to: shiori.appendingPathComponent("aya.txt"), atomically: true, encoding: .utf8)
        try "include, aya_base.txt\ndicdir, ..\\dic\ndic, final.dic\n"
            .write(to: shiori.appendingPathComponent("aya_common.txt"), atomically: true, encoding: .utf8)
        try "basepath, ..\ncharset.dic, UTF-8\n"
            .write(to: shiori.appendingPathComponent("aya_base.txt"), atomically: true, encoding: .utf8)
        try "dicdir, nested\ncharset.dic, UTF-8\n"
            .write(to: dictionaries.appendingPathComponent("_loading_order.txt"), atomically: true, encoding: .utf8)
        try "OnBoot { 'hello' }".write(to: dictionaries.appendingPathComponent("nested/deep/boot.dic"), atomically: true, encoding: .utf8)
        try "OnClose { 'bye' }".write(to: master.appendingPathComponent("final.dic"), atomically: true, encoding: .utf8)

        let module = "shiori\\AYA.DLL"
        let manager = GhostManager(ghostURL: ghost)
        defer { manager.shutdown() }
        let context = manager.makeShioriLoadContext(moduleName: module, ghostRoot: master)
        #expect(context.moduleName == module)
        #expect(context.ghostRoot.path == master.path)
        #expect(context.yayaRoot.path == master.path)
        #expect(ShioriEnginePlugins.dictionaryDirectory(for: context)?.path == shiori.path)
        #expect(context.dictionaryEncoding == "UTF-8")
        #expect(context.dictionaryEntries.map(\.path) == ["dic/nested/deep/boot.dic", "final.dic"])
        let fallback = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        #expect(fallback.kind == .yaya)
        fallback.unload()

        let portConfig = shiori.appendingPathComponent("SHIOLINK.ourin.ini")
        try "[SHIOLINK]\nexecutable=/usr/bin/true\nmodule=aya.dll\n"
            .write(to: portConfig, atomically: true, encoding: .utf8)
        #expect(ShioriRuntimeFactory.makeRuntime(context: context)?.kind == .shiolink)
        try FileManager.default.removeItem(at: portConfig)
        try Data().write(to: shiori.appendingPathComponent("libaya.dylib"))
        #expect(ShioriRuntimeFactory.makeRuntime(context: context)?.kind == .native)
    }

    @Test
    func renamedYayaCannotReadExternalConfigOrMoveItsBaseThroughASymlink() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let ghost = base.appendingPathComponent("ghost-package")
        let master = ghost.appendingPathComponent("ghost/master")
        let shiori = master.appendingPathComponent("shiori")
        let external = base.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: shiori, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let config = shiori.appendingPathComponent("aya.txt")
        let target = external.appendingPathComponent("aya.txt")
        try "dic, secret.dic\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)

        let unprepared = ShioriRuntimeLoadContext(ghostURL: ghost, ghostRoot: master, moduleName: "shiori/aya.dll")
        #expect(prepareYayaDictionaries(unprepared).dictionaryBase == nil)
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createSymbolicLink(at: shiori.appendingPathComponent("outside"), withDestinationURL: external)
        try "basepath, outside\nbasepath, ../../../..\ninclude, outside/aya.txt\ndic, outside/secret.dic\ndic, own.dic\n"
            .write(to: config, atomically: true, encoding: .utf8)
        let context = prepareYayaDictionaries(unprepared)
        #expect(context.yayaRoot.path == shiori.path)
        #expect(context.dictionaryEntries.map(\.path) == ["own.dic"])
        #expect(ShioriRuntimeCache.key(for: context) != ShioriRuntimeCache.key(for: unprepared))
    }

    /// Taromati2 と同じ構成: descript.txt は `shiori,shiori/aya.dll`、設定は shiori/aya.txt（#170）。
    private func makeRenamedYayaGhost(config: String?) throws -> URL {
        let fm = FileManager.default
        let ghostRoot = fm.temporaryDirectory
            .appendingPathComponent("Ourin-RenamedYaya-\(UUID().uuidString)/ghost/master", isDirectory: true)
        let shiori = ghostRoot.appendingPathComponent("shiori", isDirectory: true)
        try fm.createDirectory(at: shiori, withIntermediateDirectories: true)
        try Data([0x4D, 0x5A]).write(to: shiori.appendingPathComponent("aya.dll"))
        if let config {
            try config.write(to: shiori.appendingPathComponent("aya.txt"), atomically: true, encoding: .utf8)
        }
        return ghostRoot
    }

    @Test
    func renamedYayaDllIsRecognizedByItsConfigFile() throws {
        let yaya = try makeRenamedYayaGhost(config: "// 設定\r\ninclude, aya_common.txt\r\n")
        defer { try? FileManager.default.removeItem(at: yaya.deletingLastPathComponent().deletingLastPathComponent()) }
        #expect(ShioriRuntimeFactory.kind(for: "shiori/aya.dll", ghostRoot: yaya) == .yaya)
        #expect(ShioriRuntimeFactory.kind(for: "shiori\\aya.dll", ghostRoot: yaya) == .yaya)
        #expect(ShioriRuntimeFactory.makeRuntime(for: "shiori/aya.dll", ghostRoot: yaya) is YayaAdapter)
        #expect(ShioriRuntimeFactory.yayaConfigURL(for: "shiori/aya.dll", ghostRoot: yaya).path
            == yaya.appendingPathComponent("shiori/aya.txt").path)

        // 設定が無い、または辞書の指定が無いものは、名前どおり別の SHIORI として扱う。
        let missing = try makeRenamedYayaGhost(config: nil)
        defer { try? FileManager.default.removeItem(at: missing.deletingLastPathComponent().deletingLastPathComponent()) }
        #expect(ShioriRuntimeFactory.kind(for: "shiori/aya.dll", ghostRoot: missing) == .native)
        let other = try makeRenamedYayaGhost(config: "replace, foo\r\n// dic, commented.dic\r\n")
        defer { try? FileManager.default.removeItem(at: other.deletingLastPathComponent().deletingLastPathComponent()) }
        #expect(ShioriRuntimeFactory.kind(for: "shiori/aya.dll", ghostRoot: other) == .native)

        // 名前で決まるものと、DLL でないものは変わらない。
        #expect(ShioriRuntimeFactory.kind(for: "yaya.dll", ghostRoot: other) == .yaya)
        #expect(ShioriRuntimeFactory.kind(for: "shiori/aya.bundle", ghostRoot: yaya) == .native)
    }

    @MainActor
    @Test
    func renamedYayaLoadsItsConfigRelativeToTheDllFolder() throws {
        let ghostRoot = try makeRenamedYayaGhost(config: "include, aya_common.txt\r\n")
        defer { try? FileManager.default.removeItem(at: ghostRoot.deletingLastPathComponent().deletingLastPathComponent()) }
        let shiori = ghostRoot.appendingPathComponent("shiori")
        try "charset, UTF-8\r\ndicdir, ../dic\r\ndic, local.dic\r\n"
            .write(to: shiori.appendingPathComponent("aya_common.txt"), atomically: true, encoding: .utf8)
        let dic = ghostRoot.appendingPathComponent("dic")
        try FileManager.default.createDirectory(at: dic, withIntermediateDirectories: true)
        try "OnBoot { 'hello' }".write(to: dic.appendingPathComponent("boot.dic"), atomically: true, encoding: .utf8)
        try "".write(to: shiori.appendingPathComponent("local.dic"), atomically: true, encoding: .utf8)

        let manager = GhostManager(ghostURL: ghostRoot.deletingLastPathComponent().deletingLastPathComponent())
        let context = manager.makeShioriLoadContext(moduleName: "shiori/aya.dll", ghostRoot: ghostRoot)

        // YAYA の基準は DLL のあるフォルダ（SHIORI の load に渡すモジュールのフォルダ）。
        // モジュールの検索基準（ghostRoot）は ghost/master のまま、辞書の基準だけを yayaRoot で持つ。
        #expect(context.yayaRoot.standardizedFileURL.path == shiori.standardizedFileURL.path)
        #expect(context.dictionaryEncoding == "UTF-8")
        let paths = context.dictionaryEntries.map(\.path)
        #expect(paths.contains("local.dic"))
        #expect(paths.contains { $0.hasSuffix("dic/boot.dic") }, "\(paths)")
        for path in paths {
            #expect(FileManager.default.fileExists(atPath: context.yayaRoot.appendingPathComponent(path).path), "\(path)")
        }
    }

    /// Taromati2 の構成: aya_base.txt の `basepath, ..` で基準を ghost/master へ移し、
    /// dic/_loading_order.txt の中で `dicdir, sub` を入れ子にする。
    @MainActor
    @Test
    func renamedYayaHonorsBasePathAndNestedLoadingOrder() throws {
        let ghostRoot = try makeRenamedYayaGhost(config: "include, aya_common.txt\r\n")
        defer { try? FileManager.default.removeItem(at: ghostRoot.deletingLastPathComponent().deletingLastPathComponent()) }
        let shiori = ghostRoot.appendingPathComponent("shiori")
        try "include, aya_base.txt\r\ndicdir, ../dic\r\n"
            .write(to: shiori.appendingPathComponent("aya_common.txt"), atomically: true, encoding: .utf8)
        try "basepath, ..\r\ncharset, UTF-8\r\n"
            .write(to: shiori.appendingPathComponent("aya_base.txt"), atomically: true, encoding: .utf8)
        let sub = ghostRoot.appendingPathComponent("dic/sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "dicdir, sub\r\ncharset, UTF-8\r\ndicdir, scan\r\n"
            .write(to: ghostRoot.appendingPathComponent("dic/_loading_order.txt"), atomically: true, encoding: .utf8)
        try "dic, a.dic\r\n".write(to: sub.appendingPathComponent("_loading_order.txt"), atomically: true, encoding: .utf8)
        try "OnBoot { 'a' }".write(to: sub.appendingPathComponent("a.dic"), atomically: true, encoding: .utf8)
        // 読み込み順ファイルの無いフォルダは、サブフォルダも辿って .dic を読む。
        let deep = ghostRoot.appendingPathComponent("dic/scan/deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try "".write(to: deep.appendingPathComponent("y.dic"), atomically: true, encoding: .utf8)
        try "".write(to: ghostRoot.appendingPathComponent("dic/scan/x.dic"), atomically: true, encoding: .utf8)
        try "".write(to: ghostRoot.appendingPathComponent("dic/scan/readme.txt"), atomically: true, encoding: .utf8)

        let manager = GhostManager(ghostURL: ghostRoot.deletingLastPathComponent().deletingLastPathComponent())
        let context = manager.makeShioriLoadContext(moduleName: "shiori/aya.dll", ghostRoot: ghostRoot)

        #expect(context.yayaRoot.standardizedFileURL.path == ghostRoot.standardizedFileURL.path)
        #expect(context.dictionaryEntries.map(\.path) == ["dic/sub/a.dic", "dic/scan/deep/y.dic", "dic/scan/x.dic"])

        // ゴーストのフォルダの外を指す basepath は無視する（yaya_core のファイル操作の範囲を広げない）。
        try "basepath, ../../../..\r\ncharset, UTF-8\r\n"
            .write(to: shiori.appendingPathComponent("aya_base.txt"), atomically: true, encoding: .utf8)
        let escaped = prepareYayaDictionaries(ShioriRuntimeLoadContext(
            ghostURL: ghostRoot.deletingLastPathComponent().deletingLastPathComponent(),
            ghostRoot: ghostRoot, moduleName: "shiori/aya.dll"))
        #expect(escaped.yayaRoot.standardizedFileURL.path == shiori.standardizedFileURL.path)
    }

    @Test
    func configuredModuleNameIsPassedThroughUnchanged() {
        let config = GhostConfiguration(name: "fixture", shiori: "custom_shiori.bundle")
        #expect(ShioriRuntimeFactory.moduleName(for: config) == "custom_shiori.bundle")
        #expect(ShioriRuntimeFactory.moduleName(for: nil) == "yaya.dll")
    }

    @MainActor
    @Test
    func explicitMacOSShioriLoadsTheGhostLocalModuleAndReloadsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let master = root.appendingPathComponent("ghost/master")
        let directory = master.appendingPathComponent("Native")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/shiori/native_fixture.c")
        let moduleURL = directory.appendingPathComponent("libYAYA.dylib")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-dynamiclib", source.path, "-o", moduleURL.path]
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
        try "[SHIOLINK]\nexecutable=/usr/bin/true\nmodule=libyaya.dylib\n"
            .write(to: directory.appendingPathComponent("SHIOLINK.ourin.ini"), atomically: true, encoding: .utf8)

        let manager = GhostManager(ghostURL: root)
        manager.ghostConfig = try #require(GhostConfiguration.parse(from: [
            "name": "fixture", "shiori": "yaya.dll", "shiori.macos": #"./native\\./libyaya.dylib"#
        ]))
        let module = ShioriRuntimeFactory.moduleName(for: manager.ghostConfig)
        let context = manager.makeShioriLoadContext(moduleName: module, ghostRoot: master)
        let automatic = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: module)
        let ordinary = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: master, moduleName: "Native/libyaya.dylib")
        #expect(context.nativeModuleOverride)
        #expect(context.dictionaryBase == nil)
        #expect(ShioriRuntimeCache.key(for: context) != ShioriRuntimeCache.key(for: automatic))
        #expect(ShioriRuntimeFactory.makeRuntime(context: ordinary)?.kind == .shiolink)

        do {
            let initial = try #require(manager.createLoadedShioriRuntime(moduleName: module, ghostRoot: master))
            defer { initial.unload() }
            #expect(initial.kind == .native)
            let reply = initial.request(method: "GET", id: "OnBoot", headers: [:], refs: [], timeout: 5)
            #expect(reply?.value?.contains("legacy-fixture") == true)
            let pid = try String(contentsOf: directory.appendingPathComponent("native_loaded_pid.marker"), encoding: .utf8)
            let servicePID = try #require(Int32(pid))
            #expect(servicePID != ProcessInfo.processInfo.processIdentifier)
        }
        manager.executeLoad(target: "shiori")
        defer { manager.executeUnload(target: "shiori") }
        let reloaded = try #require(manager.shioriRuntime)
        #expect(reloaded.kind == .native)
        let reply = reloaded.request(method: "GET", id: "OnBoot", headers: [:], refs: [], timeout: 5)
        #expect(reply?.value?.contains("legacy-fixture") == true)

        let outside = master.deletingLastPathComponent().appendingPathComponent("Outside.dylib")
        try FileManager.default.copyItem(at: moduleURL, to: outside)
        try FileManager.default.createSymbolicLink(at: master.appendingPathComponent("Alias.dylib"), withDestinationURL: outside)
        for name in ["yaya.dll", "Native/yaya.dylib", "../Outside.dylib", outside.path, "C:/Outside.dylib", "Alias.dylib"] {
            let override = ShioriRuntimeLoadContext(
                ghostURL: root, ghostRoot: master, moduleName: name, nativeModuleOverride: true
            )
            #expect(!NativeShioriRuntime().load(context: override), Comment(rawValue: name))
        }
    }

    @Test
    func explicitMacOSModuleIsNotReinterpretedAsYayaAndHasSeparateCacheIdentity() throws {
        let root = URL(fileURLWithPath: "/tmp/native-override-fixture")
        let config = try #require(GhostConfiguration.parse(from: [
            "name": "fixture", "shiori": "yaya.dll", "shiori.macos": "native\\libyaya.dylib"
        ]))
        let module = ShioriRuntimeFactory.moduleName(for: config)
        #expect(ShioriRuntimeFactory.kind(for: module, ghostRoot: root, configuration: config) == .native)
        #expect(ShioriRuntimeFactory.makeRuntime(for: module, ghostRoot: root, configuration: config) is NativeShioriRuntime)
        #expect(ShioriRuntimeFactory.kind(for: "yaya.dll", ghostRoot: root, configuration: config) == .yaya)
        let automatic = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: root, moduleName: module)
        let explicit = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: root, moduleName: module, nativeModuleOverride: true)
        #expect(ShioriRuntimeCache.key(for: automatic) != ShioriRuntimeCache.key(for: explicit))
    }

    @Test
    func missingExplicitMacOSModuleDoesNotFallBackToBundledEngine() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let runtime = NativeShioriRuntime()
        let context = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: root,
                                              moduleName: "libkawari_shiori.dylib", nativeModuleOverride: true)
        #expect(!runtime.load(context: context))
        #expect(!runtime.isLoaded)
    }

    @MainActor
    @Test
    func ghostManagerLoadsExplicitMacOSModuleThroughNativeRuntime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let master = root.appendingPathComponent("ghost/master")
        let modules = master.appendingPathComponent("native")
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/shiori/native_fixture.c")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-dynamiclib", source.path, "-o", modules.appendingPathComponent("libyaya.dylib").path]
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
        let manager = GhostManager(ghostURL: root)
        manager.ghostConfig = GhostConfiguration.parse(from: [
            "name": "fixture", "shiori": "yaya.dll", "shiori.macos": "native\\libyaya.dylib",
            "shiori.version": "SHIORI/3.0"
        ])
        let module = ShioriRuntimeFactory.moduleName(for: manager.ghostConfig)
        let context = manager.makeShioriLoadContext(moduleName: module, ghostRoot: master)
        #expect(context.nativeModuleOverride)
        #expect(context.dictionaryEntries.isEmpty)
        let runtime = try #require(manager.createLoadedShioriRuntime(moduleName: module, ghostRoot: master))
        defer { runtime.unload() }
        #expect(runtime.kind == .native)
        let reply = runtime.request(method: "GET", id: "OnBoot", headers: [:], refs: [], timeout: 5)
        // This real native fixture advertises SHIORI/2.6 when probed, so the
        // normal compatibility wrapper translates its Sentence response.
        #expect(reply?.value?.contains("legacy-fixture") == true)
        let pid = try String(contentsOf: modules.appendingPathComponent("native_loaded_pid.marker"), encoding: .utf8)
        #expect(Int32(pid) != ProcessInfo.processInfo.processIdentifier)
    }

    @Test
    func translationContextUsesSpecifiedReasonAndReferenceDelimiters() {
        let context = ScriptTranslationContext(
            reasons: ["owned", "sstp-send"],
            eventID: "OnBoot",
            references: ["alpha", "beta"]
        )
        #expect(context.reasonHeader == "owned,sstp-send")
        #expect(context.sourceReferencesHeader == "alpha\u{1}beta")
        #expect(ScriptTranslationContext.baseware.reasonHeader == nil)
    }

    @Test
    func responseKeepsYayaIpcFields() {
        let response = ShioriRuntimeResponse(
            ok: true,
            status: 200,
            headers: ["Charset": "UTF-8"],
            value: "\\0Hello",
            loaded_dics: ["main.dic"]
        )
        let legacy: YayaResponse = response
        #expect(legacy == response)
        #expect(legacy.loaded_dics == ["main.dic"])
    }

    @Test
    func nativeRuntimeBuildsCanonicalRequestAndParsesAllHeaders() throws {
        let fake = FakeLoader(response: "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nReference0: target\r\nReference1: next\r\nValueNotify: state\r\nValue: \\0Hello\\e\r\n\r\n")
        var capturedModule = ""
        let runtime = NativeShioriRuntime { context in
            capturedModule = context.moduleName
            return fake
        }
        let context = ShioriRuntimeLoadContext(
            ghostURL: URL(fileURLWithPath: "/tmp/fixture"),
            ghostRoot: URL(fileURLWithPath: "/tmp/fixture/ghost/master"),
            moduleName: "custom_shiori.bundle"
        )

        #expect(runtime.load(context: context))
        #expect(runtime.isLoaded)
        let response = try #require(runtime.request(
            method: "GET",
            id: "OnBoot",
            headers: ["SecurityLevel": "local"],
            refs: ["master", "secondary"],
            timeout: 1
        ))

        #expect(capturedModule == "custom_shiori.bundle")
        let request = try #require(fake.requests.first)
        #expect(request.hasPrefix("GET SHIORI/3.0\r\n"))
        #expect(request.contains("Charset: UTF-8\r\n"))
        #expect(request.contains("Sender: Ourin\r\n"))
        #expect(request.contains("ID: OnBoot\r\n"))
        #expect(request.contains("Reference0: master\r\n"))
        #expect(request.contains("Reference1: secondary\r\n"))
        #expect(request.hasSuffix("\r\n\r\n"))
        #expect(response.ok)
        #expect(response.status == 200)
        #expect(response.value == "\\0Hello\\e")
        #expect(response.headers?["Reference0"] == "target")
        #expect(response.headers?["Reference1"] == "next")
        #expect(response.headers?["ValueNotify"] == "state")

        runtime.unload()
        #expect(!runtime.isLoaded)
        #expect(fake.unloadCount == 1)
    }

    @Test
    func nativeRuntimeSupportsNotifyAndRejectsMalformedResponse() {
        let fake = FakeLoader(response: "not a shiori response")
        let runtime = NativeShioriRuntime { _ in fake }
        let context = ShioriRuntimeLoadContext(
            ghostURL: URL(fileURLWithPath: "/tmp/fixture"),
            ghostRoot: URL(fileURLWithPath: "/tmp/fixture/ghost/master"),
            moduleName: "custom.bundle"
        )
        #expect(runtime.load(context: context))
        #expect(runtime.request(method: "NOTIFY", id: "OnSecondChange", headers: [:], refs: [], timeout: 1) == nil)
        #expect(fake.requests.first?.hasPrefix("NOTIFY SHIORI/3.0\r\n") == true)
    }

    @Test
    func nativeRuntimeAppliesConfiguredProtocolVersionAndCharset() throws {
        let fake = FakeLoader(response: "SHIORI/2.6 204 No Content\r\nCharset: Shift_JIS\r\n\r\n")
        let runtime = NativeShioriRuntime { _ in fake }
        let context = ShioriRuntimeLoadContext(
            ghostURL: URL(fileURLWithPath: "/tmp/fixture"),
            ghostRoot: URL(fileURLWithPath: "/tmp/fixture/ghost/master"),
            moduleName: "legacy.bundle",
            communication: ShioriCommunicationOptions(
                version: "SHIORI/2.6",
                encoding: "Shift_JIS",
                forceEncoding: nil,
                escapeUnknown: true,
                cache: false
            )
        )

        #expect(runtime.load(context: context))
        #expect(runtime.request(method: "GET", id: "OnBoot", headers: [:], refs: [], timeout: 1)?.status == 204)
        let request = try #require(fake.requests.first)
        #expect(request.hasPrefix("GET SHIORI/2.6\r\n"))
        #expect(request.contains("Charset: Shift_JIS\r\n"))
    }

    @Test
    func escapeUnknownRoundTripsUnicodeScalarsForLegacyEncoding() throws {
        let source = "ASCII😀終端"
        let encoded = EncodingAdapter.encode(source, charset: "Shift_JIS", escapeUnknown: true)
        let wire = try #require(EncodingAdapter.decode(encoded, charset: "Shift_JIS"))
        #expect(wire.contains("?escape!unicode[0x1F600]"))
        #expect(EncodingAdapter.restoreEscapedUnicode(in: wire) == source)
    }

    @Test
    func macOSModuleSearchSkipsWindowsDLLAndFindsBundle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Ourin-ShioriRuntimeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        FileManager.default.createFile(atPath: root.appendingPathComponent("custom.dll").path, contents: Data())
        try FileManager.default.createDirectory(at: root.appendingPathComponent("custom.bundle"), withIntermediateDirectories: true)

        let found = ShioriLoader.find(name: "custom.dll", in: [root])
        #if os(macOS)
        #expect(found?.lastPathComponent == "custom.bundle")
        #else
        #expect(found?.lastPathComponent == "custom.dll")
        #endif
    }

    @Test
    func yayaRestartsHelperAndRestoresLoadContextAfterTimeout() throws {
        let helper = try makeRestartableHelper()
        defer { try? FileManager.default.removeItem(at: helper.directory) }
        let runtime = try #require(YayaAdapter(executableURL: helper.executable))
        defer { runtime.unload() }
        let context = ShioriRuntimeLoadContext(
            ghostURL: helper.directory,
            ghostRoot: helper.directory,
            moduleName: "yaya.dll"
        )

        #expect(runtime.load(context: context))
        #expect(runtime.request(method: "GET", id: "Hang", headers: [:], refs: [], timeout: 0.05) == nil)
        let restored = runtime.request(method: "GET", id: "AfterHang", headers: [:], refs: [], timeout: 2)

        #expect(restored?.value == "restored")
        #expect(runtime.isLoaded)
    }

    @Test
    func satoriRestartsHelperAndRestoresLoadContextAfterTimeout() throws {
        let helper = try makeRestartableHelper()
        defer { try? FileManager.default.removeItem(at: helper.directory) }
        let runtime = try #require(SatoriAdapter(executableURL: helper.executable))
        defer { runtime.unload() }
        let context = ShioriRuntimeLoadContext(
            ghostURL: helper.directory,
            ghostRoot: helper.directory,
            moduleName: "satori_core"
        )

        #expect(runtime.load(context: context))
        #expect(runtime.request(method: "GET", id: "Hang", headers: [:], refs: [], timeout: 0.05) == nil)
        let restored = runtime.request(method: "GET", id: "AfterHang", headers: [:], refs: [], timeout: 2)

        #expect(restored?.value == "restored")
        #expect(runtime.isLoaded)
    }

    @Test
    func satoriRestartPassesTheSameSaoriPathsToHelper() throws {
        let helper = try makeRestartableHelper()
        defer { try? FileManager.default.removeItem(at: helper.directory) }
        // ゴーストの saori/ を探索パスとして存在させる
        try FileManager.default.createDirectory(
            at: helper.directory.appendingPathComponent("saori", isDirectory: true),
            withIntermediateDirectories: true
        )
        let runtime = try #require(SatoriAdapter(executableURL: helper.executable))
        defer { runtime.unload() }
        let context = ShioriRuntimeLoadContext(
            ghostURL: helper.directory,
            ghostRoot: helper.directory,
            moduleName: "satori_core"
        )

        #expect(runtime.load(context: context))
        #expect(runtime.request(method: "GET", id: "Hang", headers: [:], refs: [], timeout: 0.05) == nil)
        #expect(runtime.request(method: "GET", id: "AfterHang", headers: [:], refs: [], timeout: 2)?.value == "restored")

        // helper が受け取った load 要求（最初のロードと再起動後のロード）の saori_paths を比べる
        let log = try String(contentsOf: helper.directory.appendingPathComponent("load.log"), encoding: .utf8)
        var loadedPaths: [[String]] = []
        for line in log.split(separator: "\n") {
            let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            loadedPaths.append(try #require(object["saori_paths"] as? [String]))
        }
        #expect(loadedPaths.count == 2)
        let first = try #require(loadedPaths.first)
        #expect(first.contains { $0.hasSuffix("/saori") && $0.contains(helper.directory.lastPathComponent) })
        #expect(loadedPaths.last == first)
    }

    @Test
    func vendoredSatoriLoadsUtf8DictionaryAndAnswersOnBoot() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let executable = repositoryRoot.appendingPathComponent("satori_core/build/satori_core")
        let sourceFixture = repositoryRoot.appendingPathComponent("satori_core/tests/fixtures/basic", isDirectory: true)
        let workingFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("Ourin-SatoriFixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: sourceFixture, to: workingFixture)
        defer { try? FileManager.default.removeItem(at: workingFixture) }

        let runtime = try #require(SatoriAdapter(executableURL: executable))
        defer { if runtime.isLoaded { runtime.unload() } }
        let context = ShioriRuntimeLoadContext(
            ghostURL: workingFixture,
            ghostRoot: workingFixture,
            moduleName: "satori_core",
            communication: ShioriCommunicationOptions(escapeUnknown: true)
        )

        #expect(runtime.load(context: context))
        let response = try #require(runtime.request(
            method: "GET",
            id: "OnBoot",
            headers: ["SecurityLevel": "local"],
            refs: [],
            timeout: 3
        ))

        #expect(response.ok)
        #expect(response.status == 200)
        #expect(response.value?.contains("里々統合テスト成功") == true)

        let escaped = try #require(runtime.request(
            method: "GET",
            id: "OnEchoReference",
            headers: [:],
            refs: ["emoji:😀"],
            timeout: 3
        ))
        #expect(escaped.value?.contains("emoji:😀") == true)

        runtime.unload()
        #expect(FileManager.default.fileExists(
            atPath: workingFixture.appendingPathComponent("satori_savedata.txt").path
        ))
    }

    @Test
    func vendoredSatoriLoadsExternalSaoriFromGhostSearchPath() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let executable = repositoryRoot.appendingPathComponent("satori_core/build/satori_core")
        let fixtureLibrary = repositoryRoot.appendingPathComponent("satori_core/build/external_saori.dylib")
        let sourceFixture = repositoryRoot.appendingPathComponent("satori_core/tests/fixtures/external", isDirectory: true)
        let workingFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("Ourin-SatoriExternalSaori-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: sourceFixture, to: workingFixture)
        defer { try? FileManager.default.removeItem(at: workingFixture) }
        let saoriDirectory = workingFixture.appendingPathComponent("saori", isDirectory: true)
        try FileManager.default.createDirectory(at: saoriDirectory, withIntermediateDirectories: true)
        // 配布ゴーストではWindows版DLLが存在し、それをmacOS版へフォールバックする。
        // テストでも同じ探索条件を再現する。
        try Data([0x4d, 0x5a]).write(
            to: saoriDirectory.appendingPathComponent("external_saori.dll")
        )
        try FileManager.default.copyItem(
            at: fixtureLibrary,
            to: saoriDirectory.appendingPathComponent("external_saori.dylib")
        )

        let runtime = try #require(SatoriAdapter(executableURL: executable))
        defer { if runtime.isLoaded { runtime.unload() } }
        let context = ShioriRuntimeLoadContext(
            ghostURL: workingFixture,
            ghostRoot: workingFixture,
            moduleName: "satori_core"
        )
        #expect(runtime.load(context: context))
        let response = try #require(runtime.request(
            method: "GET",
            id: "OnBoot",
            headers: ["SecurityLevel": "local"],
            refs: [],
            timeout: 3
        ))
        #expect(response.status == 200)
        #expect(response.value?.contains("external-saori-ok") == true)
    }
}


/// SSP MakeShiori30Request 互換のワイヤ形式検証（#111/#112）。
struct ShioriWireCodecCompatTests {
    @Test
    func securityOriginDefaultsToNull() {
        let wire = ShioriWireCodec.makeRequest(
            method: "GET", id: "OnBoot", headers: [:], refs: []
        )
        #expect(wire.contains("SecurityOrigin: null"))
        #expect(wire.contains("SecurityLevel: local"))
    }

    @Test
    func explicitSecurityOriginIsPreserved() {
        let wire = ShioriWireCodec.makeRequest(
            method: "GET",
            id: "OnBoot",
            headers: ["SecurityLevel": "external", "SecurityOrigin": "https://example.com"],
            refs: []
        )
        #expect(wire.contains("SecurityOrigin: https://example.com"))
        #expect(wire.contains("SecurityLevel: external"))
        #expect(!wire.contains("SecurityOrigin: null"))
    }

    @Test
    func emptySecurityOriginBecomesNull() {
        let wire = ShioriWireCodec.makeRequest(
            method: "GET", id: "OnBoot", headers: ["SecurityOrigin": " "], refs: []
        )
        #expect(wire.contains("SecurityOrigin: null"))
    }

    @Test
    func headerOrderFollowsSSP() {
        let wire = ShioriWireCodec.makeRequest(
            method: "NOTIFY",
            id: "OnSecondChange",
            headers: ["SenderType": "external,sstp"],
            refs: ["0", "1"]
        )
        let lines = wire.components(separatedBy: "\r\n")
        #expect(lines[0] == "NOTIFY SHIORI/3.0")
        // SSP 順: Charset → SecurityLevel → SecurityOrigin → Sender → SenderType → ID → ReferenceN
        let keys = lines.dropFirst().compactMap { $0.split(separator: ":", maxSplits: 1).first.map(String.init) }
        let expectedPrefix = ["Charset", "SecurityLevel", "SecurityOrigin", "Sender", "SenderType", "ID", "Reference0", "Reference1"]
        #expect(Array(keys.prefix(expectedPrefix.count)) == expectedPrefix)
        // ヘッダ終端の空行 + 終端CRLF
        #expect(wire.hasSuffix("\r\n\r\n"))
    }
}
