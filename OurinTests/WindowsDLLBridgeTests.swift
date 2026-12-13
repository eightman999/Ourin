import Foundation
import Testing
@testable import Ourin

struct WindowsDLLBridgePolicyTests {
    @Test func shellProjectionHasOnlyKnownNumericOffsetsAndAClosedSetOfKeys() throws {
        let settings = [
            "Kero.Balloon.OffsetY": "272", "sakura.balloon.offsetxl": "-13",
            "kero.balloon.alignment": "none", "sakura.balloon.offsety": "7\r\nname,Foo",
            "sakura.other.balloon.offsetx": "42", "char2.balloon.offsetx": "32768",
            "path": "/private/tmp/must-not-be-copied"
        ]
        let refs = ["shell", "/private/tmp/host/shell/", "0,1,2"]
        let request = try #require(WindowsShellOffsets(id: .OnNotifyShellInfo, references: refs, settings: settings))
        #expect(request.references == ["shell", WindowsShellOffsets.directory, "0,1,2"])
        #expect(request.descriptor == Data("kero.balloon.offsety,272\r\nsakura.balloon.offsetxl,-13\r\n".utf8))
        let reply = "kero.balloon.offsety,249\r\nsakura.balloon.offsetxl,-13\r\n"
        request.receive(Data(reply.utf8))
        #expect(request.edits == ["Kero.Balloon.OffsetY": "249", "sakura.balloon.offsetxl": "-13"])
        for bad in [reply + "name,Foo\r\n", reply + reply, "kero.balloon.offsety,249\r\n",
                    reply.replacingOccurrences(of: "249", with: "32768"),
                    reply.replacingOccurrences(of: "249", with: "-32769"),
                    reply.replacingOccurrences(of: "249", with: "0,\u{00}"),
                    reply.replacingOccurrences(of: "249", with: "NaN"),
                    reply + String(repeating: "\n", count: 4096)] {
            request.receive(Data(bad.utf8))
            #expect(request.edits.isEmpty)
        }
        #expect(WindowsShellOffsets(id: .OnNotifyShellInfo, references: [], settings: settings) == nil)
        #expect(WindowsShellOffsets(id: .OnNotifyBalloonInfo, references: refs, settings: [:]) == nil)
        #expect(WindowsShellOffsets(id: .OnNotifyBalloonInfo, references: refs, settings: settings)?.references == refs)
        #expect(WindowsShellOffsets(id: .OnBoot, references: refs, settings: settings) == nil)
        let names = ["ghost", "s", "k", "shell", "/host/", "balloon", "b/"]
        let selfInfo = try #require(WindowsShellOffsets(id: .OnNotifySelfInfo, references: names, settings: settings))
        #expect(selfInfo.references == ["ghost", "s", "k", "shell", WindowsShellOffsets.directory, "balloon", "b/"])
    }

    @Test func taskDialogOffersOnlyStandardChoicesAndValidDefaults() {
        for mask: UInt32 in 1...63 {
            let ids = [1, 6, 7, 2, 4, 8].enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element }
            let bits = UInt32(ids.count - 1) << 8
            let item = WindowsDLLDialog(source: "task.dll", style: 0x10000 | bits | mask, caption: "", message: "")
            #expect(item.isValid)
            #expect(item.defaultButtonIndex == ids.count - 1)
            #expect(item.choices.map(\.id) == ids)
        }
        for style: UInt32 in [0x10000, 0x10101, 0x10040, 0x1ffff] {
            let item = WindowsDLLDialog(source: "task.dll", style: style, caption: "", message: "")
            #expect(!item.isValid)
        }
    }

    @Test func offlineGuideIsPackagedInBothLanguages() throws {
        for (language, code) in [("ja-JP", "ja"), ("en-US", "en")] {
            let url = try #require(OurinUserGuide.url(language: language))
            let page = try String(contentsOf: url, encoding: .utf8)
            #expect(url.isFileURL && page.contains("<html lang=\"" + code + "\">"))
            #expect(page.contains("<nav") && page.contains("Windows DLL") && page.contains(".NET"))
        }
    }

    @Test func oldPermissionsCannotOptIntoTheNewProtocols() throws {
        let legacy = #"{"backend":"emulator","modules":[{"role":"shiori","path":"/known.dll","sha256":"01"}]}"#
        func parse(_ source: String) throws -> WindowsDLLConfiguration {
            try JSONDecoder().decode(WindowsDLLConfiguration.self, from: Data(source.utf8))
        }
        let prior = try #require(parse(legacy).modules.first)
        #expect(prior.allowGUI == nil && prior.dependencies == nil && prior.managed == nil)
        #expect(prior.allowManagedDialog == nil && !prior.permitsDialog)
        let managed = legacy.replacingOccurrences(of: #""role":"#, with: #""managed":true,"role":"#)
        #expect(try !parse(managed).modules[0].permitsDialog)
        let prompt = managed.replacingOccurrences(of: #""role":"#, with: #""allowManagedDialog":true,"role":"#)
        #expect(try parse(prompt).modules[0].permitsDialog)
        for extra in [#""dependencies":[]"#, #""managed":true,"allowGUI":true"#,
                      #""allowManagedDialog":true"#, #""managed":false,"allowManagedDialog":true"#,
                      #""managed":true,"privateSaves":true"#, #""managed":true,"resources":[]"#,
                      #""managed":true,"dependencies":[{"path":"dep.dll","sha256":"02"}]"#] {
            let mixed = legacy.replacingOccurrences(of: #""role":"#, with: extra + #","role":"#)
            #expect(throws: DecodingError.self) { _ = try parse(mixed) }
        }
        for option in [#""allowGUI":true"#, #""managed":true"#, #""allowManagedDialog":true"#,
                       #""dependencies":[{"path":"dep.dll","sha256":"02"}]"#] {
            let wine = legacy.replacingOccurrences(of: #""backend":"emulator""#,
                with: #""wine":"/w","helpers":"/h","prefix":"/p""#)
            #expect(throws: DecodingError.self) {
                _ = try parse(wine.replacingOccurrences(of: #""role":"#, with: option + #","role":"#))
            }
        }
    }

    @Test func nativeDialogOffersOnlyWin32ChoicesAndLiteralText() throws {
        let choices = [[1], [1, 2], [3, 4, 5], [6, 7, 2], [6, 7], [4, 2], [2, 10, 11]]
        for (kind, expected) in choices.enumerated() {
            let item = WindowsDLLDialog(source: "栞.dll", style: UInt32(kind) | 0x120, caption: "確認", message: "本文")
            #expect(item.isValid && item.choices.map(\.id) == expected)
            let roundTrip = try JSONDecoder().decode(WindowsDLLDialog.self, from: JSONEncoder().encode(item))
            #expect(roundTrip.isValid && roundTrip.message == "本文")
        }
        #expect(WindowsDLLDialog.plainText("a\u{202e}b\nc") == "a b c")
        #expect(WindowsDLLDialog.plainText("a\nb", multiline: true) == "a\nb")
        for bad in [
            WindowsDLLDialog(source: "a.dll", style: 7, caption: "", message: ""),
            WindowsDLLDialog(source: "a.dll", style: 0x4000, caption: "", message: ""),
            WindowsDLLDialog(source: "../a.dll", style: 0, caption: "A", message: ""),
            WindowsDLLDialog(source: "a.dll", style: 0, caption: String(repeating: "桜", count: 171), message: ""),
            WindowsDLLDialog(source: "a.dll", style: 0, caption: "X", message: String(repeating: "x", count: 8193))
        ] { #expect(!bad.isValid) }
    }
}

/// Build the pinned, text-only fixture as documented in engines/windows-dll/README.md.
/// These fixtures contain the self-authored functions in delay_import_test.py.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_DELAY_IMPORT_DIR"] != nil))
struct WindowsDLLDelayImportTests {
    @Test func eagerImportsBindOnlyApprovedPeers() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_DELAY_IMPORT_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-compat\.[a-zA-Z0-9_-]+/delay\z"#,
                                options: .regularExpression) != nil)
        for (bits, owner, peer) in [
            ("32", "3b2870c35be4a2a606bc65e94d25255903518db506b6b6b6c914784833deaf7c",
             "2db6f3374eb0b008c1738d2c0fc7bfbe5b74ac442f3ffb6d46c2b828fc99ca1b"),
            ("64", "290332ebe32718315755b587d5b9ecfce55f89875e5adb9deb826785c2633148",
             "476f90a30cb6cecae546b6a053fa169cf69cf3a9261f019c7661fb24e5227205")
        ] {
            let directory = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(bits, isDirectory: true)
            let file = directory.appendingPathComponent("main.dll")
            try #require(UkagakaModuleABI.physicalPath(for: file) == file.path)
            let entry = try WindowsDLLPermissions.inspect(file, role: .shiori, dependencyPaths: ["peer.dll"])
            try #require(entry.sha256 == owner && entry.dependencies?.first?.sha256 == peer)
            var missing = entry
            missing.dependencies = nil
            let blocked = WindowsDLLConfiguration(modules: [missing], backend: .emulator)
            let denied = try #require(blocked.resolve("main.dll", in: directory, role: .shiori))
            defer { denied.unload() }
            #expect(!denied.load())
            let config = WindowsDLLConfiguration(modules: [entry], backend: .emulator)
            let module = try #require(config.resolve("main.dll", in: directory, role: .shiori))
            try #require(module.load())
            defer { module.unload() }
            #expect(module.request(Data("X".utf8), timeout: 3) == Data("Y".utf8))
        }
    }
}

/// The fixture is built by engines/windows-dll/tests/managed-dependency/build.py.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_LINKED_MANAGED_DIR"] != nil))
@MainActor
struct WindowsDLLManagedDependencyTests {
    @Test func approvedLibraryLoadsWithShioriAndReopens() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_LINKED_MANAGED_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-compat\.[a-zA-Z0-9_-]+/linked-managed\z"#,
                                options: .regularExpression) != nil)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let file = directory.appendingPathComponent("OurinQuery.dll")
        try #require(UkagakaModuleABI.physicalPath(for: file) == file.path)
        let entry = try WindowsDLLPermissions.inspect(file, role: .shiori, dependencyPaths: ["OurinLibrary.dll"])
        try #require(entry.sha256 == "806d9eb9443298086e7ad48e12b8d82d17d47d1f03a57bcf7a8d9cf5bb51fc72")
        try #require(entry.dependencies?.first?.sha256 == "e10200769e45555aad4adcf5c62d44b28ae30c6edb3a4b7e261dcb346b41250d")
        let approved = try #require(WindowsDLLConfiguration.current?.modules.first)
        try #require(approved.allowManagedDependencies == true && approved.dependencies == entry.dependencies)
        try #require(approved.path == entry.path && approved.sha256 == entry.sha256)
        let context = ShioriRuntimeLoadContext(ghostURL: directory, ghostRoot: directory, moduleName: file.lastPathComponent)
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        try #require(runtime.kind == .windowsDLL)
        for _ in 0..<2 {
            try #require(runtime.load(context: context))
            defer { runtime.unload() }
            #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 5)?.value == "こんにちは、表ソ😀！")
        }
    }
}

/// Opt in separately from both CLI managed tests and native PE dialog tests.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_MANAGED_DIALOG_DIR"] != nil))
struct WindowsDLLManagedDialogIntegrationTests {
    @Test func managedDialogRequiresPermissionAndReturnsDialogResult() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_MANAGED_DIALOG_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-compat\.[a-zA-Z0-9_-]+/cil-dialog\z"#,
                                options: .regularExpression) != nil)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let file = directory.appendingPathComponent("dialog.dll")
        try #require(UkagakaModuleABI.physicalPath(for: file) == file.path)
        var entry = try WindowsDLLPermissions.inspect(file, role: .shiori)
        try #require(entry.sha256 == "0fd0762b8842949b2ce6d3dc557d9a6dd9eda2a9c56a42cd573b86102d7a958e")
        try #require(entry.managed == true && !entry.permitsDialog)
        let boot = Data("GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n".utf8)
        let denied = WindowsDLLConfiguration(modules: [entry], backend: .emulator)
        let blocked = try #require(denied.resolve("dialog.dll", in: directory, role: .shiori))
        defer { blocked.unload() }
        try #require(blocked.load())
        try #require(blocked.request(boot, timeout: 3) == nil)
        try #require(!blocked.isLoaded)

        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ourin-dll-dialog")
        try #require(UkagakaModuleABI.physicalPath(for: helper) == helper.path)
        try #require(FileManager.default.isExecutableFile(atPath: helper.path))
        entry.allowManagedDialog = true
        let approved = WindowsDLLConfiguration(modules: [entry], backend: .emulator)
        let dll = try #require(approved.resolve("dialog.dll", in: directory, role: .shiori))
        defer { dll.unload() }
        try #require(dll.load())
        let started = ProcessInfo.processInfo.systemUptime
        let response = try #require(dll.request(boot, timeout: 3))
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let value = try #require([0, 6, 7].first {
            response == Data("SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \($0)\r\n\r\n".utf8)
        })
        if value == 0 { try #require(elapsed >= 30 && elapsed < 33) }
        try #require(dll.isLoaded)
        print("OURIN_MANAGED_DIALOG result=\(value) seconds=\(elapsed)")
    }
}

/// Use only the dedicated tree from engines/windows-dll/tests/bridge-fixtures.py.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_DLL_EXTENSIONS_DIR"] != nil))
@MainActor
struct WindowsDLLBridgeTests {
    private func fixture() throws -> URL {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_DLL_EXTENSIONS_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-bridge\.[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil)
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try #require(UkagakaModuleABI.physicalPath(for: url) == path)
        try #require(WindowsDLLConfiguration.current?.backend == .emulator)
        return url
    }

    @Test func approvedPEImportsAndExplicitLookupReachTheSameGuest() throws {
        let config = try #require(WindowsDLLConfiguration.current)
        let root = try fixture()
        for bits in ["32", "64"] {
            let folder = root.appendingPathComponent(bits)
            for name in ["dynamic.dll", "static.dll"] {
                let dll = folder.appendingPathComponent(name)
                let inspected = try WindowsDLLPermissions.inspect(dll, role: .shiori, dependencyPaths: ["peer.dll"])
                #expect(inspected.dependencies == config.modules.first { $0.path == dll.path }?.dependencies)
                let module = try #require(config.resolve(name, in: folder, role: .shiori))
                try #require(module.load())
                #expect(module.request(Data("x".utf8)) == Data("Y".utf8))
                module.unload()
                #expect(!module.isLoaded)
                var changed = inspected
                changed.dependencies = [.init(path: "peer.dll", sha256: String(repeating: "0", count: 64))]
                let denied = WindowsDLLConfiguration(modules: [changed], backend: .emulator)
                let changedModule = try #require(denied.resolve(name, in: folder, role: .shiori))
                #expect(!changedModule.load() && !changedModule.isLoaded)
            }
        }
    }

    @Test func managedAssembliesUseTheNormalShioriRuntime() throws {
        let directory = try fixture().appendingPathComponent("managed")
        for (name, expected) in [("TEXT.dll", "起動😀5"), ("PROTOCOLS.dll", "\\0\\s[0]桜鈴の起動テストです。\\e")] {
            let file = directory.appendingPathComponent(name)
            var inspected = try WindowsDLLPermissions.inspect(file, role: .shiori)
            #expect(inspected.managed == true)
            inspected.managed = nil
            let unapproved = WindowsDLLConfiguration(modules: [inspected], backend: .emulator)
            #expect(unapproved.resolve(name, in: directory, role: .shiori) == nil)
            let context = ShioriRuntimeLoadContext(ghostURL: directory, ghostRoot: directory, moduleName: name)
            let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
            try #require(runtime.kind == .windowsDLL)
            for _ in 0..<2 {
                try #require(runtime.load(context: context))
                #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 5)?.value == expected)
                if name == "TEXT.dll" {
                    #expect(runtime.request(method: "GET", id: "OnBoot", timeout: 5)?.value == "起動😀6")
                }
                runtime.unload()
            }
        }
    }

    @Test func managedGuestByteArraysAndVirtualPointers() throws {
        let root = try fixture().appendingPathComponent("managed")
        let config = try #require(WindowsDLLConfiguration.current)
        let raw = try #require(config.resolve("BYTES.dll", in: root, role: .shiori))
        try #require(raw.load())
        defer { raw.unload() }
        let binary = Data([0, 255, 10, 0])
        #expect(raw.request(binary) == binary)
        let pointer = try #require(config.resolve("POINTER.dll", in: root, role: .shiori))
        try #require(pointer.load())
        defer { pointer.unload() }
        let response = try #require(pointer.request(Data("GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n".utf8)))
        #expect(String(decoding: response, as: UTF8.self).contains("Value: 仮想メモリ"))
        #expect(pointer.request(Data("freed".utf8)) == nil && !pointer.isLoaded)
    }

    @Test func managedLengthPointerSaoriNegotiatesShiftJISAfterReload() throws {
        let root = try fixture().appendingPathComponent("managed")
        let manager = SaoriManager(registry: SaoriRegistry(searchPaths: [root]))
        defer { manager.unloadAll() }
        for _ in 0..<2 {
            let loader = try manager.loadModule(named: "length.dll")
            #expect(loader.negotiatedCharset == "Shift_JIS")
            let result = try manager.execute(moduleName: "length.dll", arguments: ["伺か"])
            #expect(result.statusCode == 200 && result.headerValue("Result") == "表ソ")
            let wrong = try manager.execute(moduleName: "length.dll", arguments: ["別の入力"])
            #expect(wrong.statusCode == 400 && wrong.headerValue("Result") == nil)
            let response = try manager.requestFromFunctionEx(
                moduleName: "length.dll", requestText: "EXECUTE SAORI/1.0\r\nCharset: UTF-8\r\nArgument0: 伺か\r\n\r\n"
            )
            #expect(try SaoriProtocol.parseResponse(response).headerValue("Result") == "表ソ")
            manager.unloadModule(named: "length.dll")
        }
    }

    @Test func pluginMenuAndSaoriReturnValuesReachTheirRegistries() throws {
        let root = try fixture()
        let old = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer { OurinPaths.testBaseOverride = old }
        let registry = PluginRegistry()
        registry.discoverAndLoad()
        defer { registry.unloadAll() }
        let plugin = try #require(registry.plugins.first { $0.url.lastPathComponent == "example.dll" })
        #expect(plugin.windowsDLL?.isLoaded == true)
        #expect(try plugin.get(id: "OnMenuExec").script == "\\0追加メニュー\\e")
        let manager = SaoriManager(registry: SaoriRegistry(searchPaths: [root.appendingPathComponent("managed")]))
        defer { manager.unloadAll() }
        let result = try manager.execute(moduleName: "function.dll", arguments: ["確認"])
        #expect(result.statusCode == 200)
        #expect(result.headerValue("Result") == "読み取り成功" && result.headerValue("Value0") == "42")
    }
}

/// Opt in on a Mac with a WindowServer session. This presents one real AppKit
/// prompt per architecture. Leave it alone for the 30-second timeout path,
/// or choose Yes/No to exercise the corresponding guest response.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_DIALOG_INTEGRATION_DIR"] != nil))
struct WindowsDLLDialogIntegrationTests {
    // Pinned outputs of build-portable.sh (OURIN_DIALOG, /timestamp:0).
    // A replacement manifest alone must not allow some other DLL to run.
    private let hashes = [
        "32": "26aa005b7ab8e41b09139934dce44328cf12aca89459e835e714371abe083757",
        "64": "197502d83aaff5fd4b72030a8e69756049117ba2cf6051b060b40ba9ff6757a5"
    ]
    private let boot = Data("GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n".utf8)

    private func fixture(_ bits: String) throws -> (URL, WindowsDLLConfiguration.Entry) {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["OURIN_DIALOG_INTEGRATION_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-compat\.[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try #require(UkagakaModuleABI.physicalPath(for: root) == path)
        let manifest = try #require(environment["OURIN_WINDOWS_DLL_CONFIG"])
        let url = URL(fileURLWithPath: manifest)
        try #require(url.deletingLastPathComponent().path == path && url.pathExtension == "json")
        try #require(UkagakaModuleABI.physicalPath(for: url) == manifest)
        let config = try #require(WindowsDLLConfiguration.current)
        try #require(config.backend == .emulator && config.wine == nil)
        let digest = try #require(hashes[bits])
        let directory = root.appendingPathComponent(bits, isDirectory: true)
        let file = directory.appendingPathComponent("dialog.dll")
        try #require(UkagakaModuleABI.physicalPath(for: file) == file.path)
        let entries = config.modules.filter { $0.path == file.path }
        try #require(entries.count == 1)
        let approved = try #require(entries.first)
        let inspected = try WindowsDLLPermissions.inspect(file, role: .shiori)
        try #require(inspected.sha256 == digest)
        var expected = inspected
        expected.allowGUI = true
        try #require(approved == expected)
        return (directory, approved)
    }

    @Test(arguments: ["32", "64"])
    func noDialogPermissionStopsGuest(bits: String) throws {
        let (directory, approved) = try fixture(bits)
        var entry = approved
        entry.allowGUI = nil
        let denied = WindowsDLLConfiguration(modules: [entry], backend: .emulator)
        let dll = try #require(denied.resolve("dialog.dll", in: directory, role: .shiori))
        defer { dll.unload() }
        try #require(dll.load())
        #expect(dll.request(boot, timeout: 3) == nil)
        #expect(!dll.isLoaded)
    }

    @Test(arguments: ["32", "64"])
    func nativeDialogReturnsChoiceOrRealTimeout(bits: String) throws {
        let (directory, approved) = try fixture(bits)
        let bundle = try #require(UkagakaModuleABI.physicalPath(for: Bundle.main.bundleURL))
        let helper = URL(fileURLWithPath: bundle).appendingPathComponent("Contents/Helpers/ourin-dll-dialog")
        try #require(UkagakaModuleABI.physicalPath(for: helper) == helper.path)
        try #require(FileManager.default.isExecutableFile(atPath: helper.path))
        let config = WindowsDLLConfiguration(modules: [approved], backend: .emulator)
        let dll = try #require(config.resolve("dialog.dll", in: directory, role: .shiori))
        defer { dll.unload() }
        try #require(dll.load())
        let started = ProcessInfo.processInfo.systemUptime
        let response = try #require(dll.request(boot, timeout: 3))
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let result: String
        switch String(decoding: response, as: UTF8.self) {
        case "SHIORI/3.0 200 OK\r\nValue: no reply\r\n\r\n":
            // A missing presenter returns zero immediately. The parent kills a
            // stuck helper at 33 seconds. Neither case is a real modal timeout.
            try #require(elapsed >= 30 && elapsed < 33)
            result = "timeout"
        case "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \\0\\s[0]桜を表示しました。\\e\r\n\r\n":
            result = "yes"
        case "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \\0\\s[0]いいえを受け取りました。\\e\r\n\r\n":
            result = "no"
        default:
            Issue.record("Unexpected response from the pinned dialog fixture")
            return
        }
        try #require(dll.isLoaded)
        print("OURIN_DIALOG_INTEGRATION bits=\(bits) result=\(result) seconds=\(elapsed)")
    }
}
