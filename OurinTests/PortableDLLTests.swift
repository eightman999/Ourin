import AppKit
import CryptoKit
import SwiftUI
import Testing
@testable import Ourin

@MainActor
struct PortableDLLTests {
    @Test func settingsAreAvailableInTheSidebar() {
        #expect(ContentView.Section.allCases.contains(.windowsDLL))
        let view = NSHostingView(rootView: WindowsDLLSettingsView())
        view.frame = NSRect(x: 0, y: 0, width: 620, height: 500)
        view.layoutSubtreeIfNeeded()
        #expect(view.fittingSize.width > 0 && view.fittingSize.height > 0)
    }

    @Test func longSHIORIPathsDoNotPushApprovalButtonsOffscreen() {
        let directory = "/private/tmp/" + String(repeating: "とても長い辞書の場所/", count: 30)
        let url = URL(fileURLWithPath: directory + "yaya.dll")
        let prior = WindowsDLLConfiguration.Entry(
            role: .shiori, path: url.path, sha256: String(repeating: "a", count: 64),
            resources: [.init(path: "yaya.txt", sha256: String(repeating: "b", count: 64))],
            privateSaves: true)
        let review = DLLReview(url: url, role: .shiori, prior: prior)
        let view = NSHostingView(rootView: DLLApprovalSheet(review: review) { _ in })
        view.layoutSubtreeIfNeeded()
        #expect(view.fittingSize.width == 570)
        #expect(view.fittingSize.height > 0 && view.fittingSize.height <= 660)
    }

    @Test func stateIsPrivateAndStaleSessionsCannotOverwriteIt() throws {
        let root = try TestGhostFixture.makeRoot("ourin-state")
        let fm = FileManager.default
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer {
            OurinPaths.testBaseOverride = previous
            try? fm.removeItem(at: root)
        }
        let module = root.appendingPathComponent("shared_value.dll")
        let digest = Data(repeating: 1, count: 32)
        let a = try WindowsDLLState(module: module, digest: digest)
        let b = try WindowsDLLState(module: module, digest: digest)
        let bytes = Data([0, 1, 2, 3])
        #expect(a.saved == nil)
        try a.save(bytes)
        #expect(throws: Error.self) { try b.save(Data([4])) }
        #expect(throws: Error.self) { try a.save(Data()) }
        #expect(throws: Error.self) { try a.save(Data(count: WindowsDLLState.limit + 1)) }
        #expect(try WindowsDLLState(module: module, digest: digest).saved == bytes)
        #expect(try WindowsDLLState(module: module, digest: Data(repeating: 2, count: 32)).saved == nil)
        #expect(try WindowsDLLState(module: root.appendingPathComponent("other.dll"), digest: digest).saved == nil)

        let original = root.appendingPathComponent("values.dat")
        try bytes.write(to: original)
        try fm.removeItem(at: a.url)
        try fm.createSymbolicLink(at: a.url, withDestinationURL: original)
        #expect(throws: Error.self) { _ = try WindowsDLLState(module: module, digest: digest) }
        #expect(throws: Error.self) { try a.save(Data([9])) }
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test func shioriStateHasTypedSlotsAndRejectsCorruptSaves() throws {
        func blob(_ slots: [UInt8]) -> Data {
            var body = Data("OSV1".utf8)
            for id in slots { body += Data([id, 1, 0, 0, 0, 42]) }
            return body + Data(SHA256.hash(data: body))
        }
        let yaya = WindowsDLLState.Kind.yaya
        let satori = WindowsDLLState.Kind.satori
        #expect(yaya.accepts(blob([1, 6])))
        #expect(satori.accepts(blob([7, 9])))
        #expect(satori.accepts(blob([8, 10])))
        for ids: [UInt8] in [[], [0], [1, 1], [2, 1], [7], [255]] {
            #expect(!yaya.accepts(blob(ids)))
        }
        for ids: [UInt8] in [[1], [9], [10], [10, 7], [8, 11]] {
            #expect(!satori.accepts(blob(ids)))
        }
        var invalid = blob([1])
        invalid[9] ^= 1
        #expect(!yaya.accepts(invalid))
        let base = try TestGhostFixture.makeRoot("ourin-shiori-state")
        let old = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = old
            try? FileManager.default.removeItem(at: base)
        }
        let dll = base.appendingPathComponent("yaya.dll")
        let hash = Data(repeating: 0x77, count: 32)
        let save = try WindowsDLLState(module: dll, digest: hash, kind: yaya)
        let other = try WindowsDLLState(module: dll, digest: hash)
        #expect(save.url != other.url)
        try save.save(blob([1]))
        #expect(throws: Error.self) { try save.save(invalid) }
        #expect(try Data(contentsOf: save.url) == blob([1]))
        try invalid.write(to: save.url)
        #expect(throws: Error.self) { _ = try WindowsDLLState(module: dll, digest: hash, kind: yaya) }
    }
}

/// Opt-in copy of the legacy SSU shipped under ssp/data/compatmodules
/// in the source revision pinned by engines/aosora/UPSTREAM.json.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_PE_SSU_DIR"] != nil))
@MainActor
struct PortableRealSaoriTests {
    @Test func shiftJISVersionNegotiationReachesTheDLLThroughFunctionEx() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_PE_SSU_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/real-saori$"#,
                                options: .regularExpression) != nil)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try #require(UkagakaModuleABI.physicalPath(for: root) == path)
        let dll = root.appendingPathComponent("ssu.dll")
        let config = try #require(WindowsDLLConfiguration.current)
        try #require(config.backend == .emulator && config.wine == nil)
        try #require(config.resolve("ssu.dll", in: root, role: .saori) != nil)
        let registry = SaoriRegistry(searchPaths: [root])
        let manager = SaoriManager(registry: registry)
        defer { manager.unloadAll() }
        let loader = try manager.loadModule(named: "ssu")
        #expect(loader.moduleURL.path == dll.path)
        #expect(loader.negotiatedCharset == "Shift_JIS")
        let length = try manager.execute(moduleName: "ssu.dll", arguments: ["length", "桜と鈴"])
        #expect(length.statusCode == 200 && length.headerValue("Result") == "3")
        let split = try manager.execute(moduleName: "ssu", arguments: ["split", "桃,桜,梅", ","])
        #expect(split.headerValue("Result") == "3")
        #expect((0..<3).compactMap { split.headerValue("Value\($0)") } == ["桃", "桜", "梅"])
        // A caller selecting UTF-8 explicitly retains control of the wire.
        let explicit = try manager.execute(moduleName: "ssu", arguments: ["length", "桜と鈴"], charset: "UTF-8")
        #expect(explicit.headerValue("Result") == "5")
        #expect(throws: SaoriProtocolError.self) {
            _ = try manager.execute(moduleName: "ssu", arguments: ["length", "🍎"])
        }
        manager.unloadModule(named: "ssu")
        #expect(loader.negotiatedCharset == nil && !loader.isLoaded)

        let file = root.appendingPathComponent("ourin-probe-\(UUID().uuidString).dic")
        let dictionary = "OnCall { FUNCTIONEX('./ssu', 'replace', '桜と鈴', 'と', 'の') }\n"
        try Data(dictionary.utf8).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let context = ShioriRuntimeLoadContext(
            ghostURL: root, ghostRoot: root, moduleName: "yaya.dll",
            dictionaryEntries: [DicEntry(path: file.lastPathComponent, encoding: "UTF-8",
                                         sourceConfig: "yaya.txt", sourceLine: 1)]
        )
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        try #require(runtime.kind == .yaya && runtime.load(context: context))
        defer { runtime.unload() }
        #expect(runtime.request(method: "GET", id: "OnCall", timeout: 10)?.value == "桜の鈴")
    }
}

/// Explicit opt-in. Use copies in a generated scratch tree and synthetic
/// event data only. Never render a returned menu or execute an OS operation.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_DLL_REAL_PLUGINS"] != nil))
@MainActor
struct PortableRealPluginTests {
    @Test func menuAndSharedValueSurviveTheRegistry() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_DLL_REAL_PLUGINS"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/real-plugins$"#,
                                options: .regularExpression) != nil)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try #require(UkagakaModuleABI.physicalPath(for: root) == path)
        try #require(WindowsDLLConfiguration.current?.backend == .emulator)
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer { OurinPaths.testBaseOverride = previous }
        let registry = PluginRegistry()
        registry.discoverAndLoad(in: [root.appendingPathComponent("plugin")])
        defer { registry.unloadAll() }

        func find(_ name: String) throws -> Plugin {
            let plugin = try #require(registry.plugins.first { $0.url.lastPathComponent.lowercased() == name })
            try #require(plugin.windowsDLL?.backend == .emulator && plugin.windowsDLL?.isLoaded == true)
            return plugin
        }
        let menu = try find("saknife.dll")
        let refs = ["Reference0": "1", "Reference1": "Test", "Reference2": "master"]
        #expect(try menu.get(id: "version", sender: "Ourin").statusCode == 200)
        #expect(try menu.get(id: "OnGhostBoot", sender: "Ourin", references: refs).statusCode == 204)
        let reply = try menu.get(id: "OnMenuExec", sender: "Ourin", references: refs)
        #expect(reply.statusCode == 200)
        let hasScript = !(reply.script ?? "").isEmpty
        let hasEvent = reply.otherHeaders.contains { $0.key.lowercased() == "event" && !$0.value.isEmpty }
        #expect(hasScript && hasEvent)

        let original = root.appendingPathComponent("plugin/shared_value/values.dat")
        try #require(!FileManager.default.fileExists(atPath: original.path))
        let storage = try find("shared_value.dll")
        let store = try #require(storage.windowsDLL?.emulatorStateURL)
        #expect(store.path.hasPrefix(path + "/Ourin-WindowsDLL-Data/"))
        let value = "確認-" + UUID().uuidString
        let write = try storage.get(id: "OnSharedValueWrite", sender: "Ourin",
                                    references: ["Reference0": "OurinTest", "Reference1": value])
        #expect(write.statusCode == 204)
        func matches(_ plugin: Plugin) throws -> Bool {
            let result = try plugin.get(id: "OnSharedValueRead", sender: "Ourin",
                                        references: ["Reference0": "Ourin", "Reference1": "OurinTest"])
            return result.statusCode == 200 && result.otherHeaders.contains {
                $0.key.lowercased() == "reference2" && $0.value == value
            }
        }
        #expect(try matches(storage))
        registry.unloadAll()
        try #require(storage.windowsDLL?.isLoaded == false)
        #expect(try Data(contentsOf: store).count > 6)
        registry.discoverAndLoad(in: [root.appendingPathComponent("plugin")])
        let reopened = try find("shared_value.dll")
        #expect(reopened.windowsDLL !== storage.windowsDLL)
        #expect(try matches(reopened))
        registry.unloadAll()
        #expect(!FileManager.default.fileExists(atPath: original.path))
    }
}

/// Only pristine Windows modules and explicitly approved text files are
/// staged. The three plugins share a DLL filename but not their dictionaries.
/// No returned script, form, event or external operation is executed.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_PE_YAYA_PLUGIN_DIR"] != nil))
@MainActor
struct PortableYayaPluginTests {
    @Test func yayaPluginDictionariesStayWithTheirOwnModule() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_PE_YAYA_PLUGIN_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/yaya-plugins$"#,
                                options: .regularExpression) != nil)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try #require(UkagakaModuleABI.physicalPath(for: root) == path)
        let directory = root.appendingPathComponent("plugin", isDirectory: true)
        let config = try #require(WindowsDLLConfiguration.current)
        try #require(config.backend == .emulator && config.wine == nil)
        let names = ["inventory", "diary", "stamp"]
        let scratch = try TestGhostFixture.makeRoot("ourin-yaya-plugins")
        defer { try? FileManager.default.removeItem(at: scratch) }
        for name in names {
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            let entry = try #require(config.modules.first {
                $0.path == folder.appendingPathComponent("yaya.dll").path && $0.role == .plugin
            })
            let expected = name == "stamp"
                ? ["yaya.txt", "system_config.txt", "sc.dic", "system/yaya_plugin2.dic", "system/yaya_optional.dic"]
                : ["yaya.txt", "main.uka", "System_yaya/yaya_plugin2.dic", "System_yaya/yaya_optional.dic"]
            try #require(entry.resources?.map(\.path).sorted() == expected.sorted())
            try #require(entry.dependencies == nil && !entry.permitsDialog && entry.privateSaves != true)
            // Registry conversion and native variable files belong to this
            // invocation only. Never import an existing profile or bundle.
            let destination = scratch.appendingPathComponent(name, isDirectory: true)
            let copies = try WindowsDLLPermissions.resourceSnapshots(for: entry)
            for item in copies {
                let file = destination.appendingPathComponent(item.path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try item.bytes.write(to: file, options: .withoutOverwriting)
            }
            for file in ["install.txt", "descript.txt", "yaya.dll"] {
                let source = folder.appendingPathComponent(file)
                try #require(UkagakaModuleABI.physicalPath(for: source) == source.path)
                try FileManager.default.copyItem(at: source, to: destination.appendingPathComponent(file))
            }
        }
        let registry = PluginRegistry()
        defer { registry.unloadAll() }
        registry.discoverAndLoad(in: [scratch])
        try #require(registry.plugins.count == names.count)
        func verify(_ plugin: Plugin, name: String, path: String) throws {
            #expect(try plugin.get(id: "version", sender: "Ourin").statusCode == 200, "\(name) \(path)")
            let args = ["Reference0": "1", "Reference1": "Test", "Reference2": "master"]
            let boot = try plugin.get(id: "OnGhostBoot", sender: "Ourin", references: args)
            let menu = try plugin.get(id: "OnMenuExec", sender: "Ourin", references: args)
            if name == "diary" {
                // This dictionary deliberately defines an empty OnMenuExec.
                #expect(boot.statusCode == 204 && menu.statusCode == 204, "\(name) \(path)")
                let input = try plugin.get(id: "OnCallInputBeautifulDiary", sender: "Ourin",
                                           references: ["Reference0": "前", "Reference1": "後"])
                #expect(input.statusCode == 200, "\(name) \(path)")
                #expect(input.script == #"前\![open,inputbox,OnInputBeautifulDiary]後"#, "\(name) \(path)")
            } else {
                #expect(boot.statusCode == 200, "\(name) \(path)")
                #expect(boot.otherHeaders.contains { $0.key.lowercased() == "event" && !$0.value.isEmpty }, "\(name) \(path)")
                #expect(menu.statusCode == 200 && menu.script?.isEmpty == false, "\(name) \(path)")
            }
        }
        for name in names {
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            let native = try #require(registry.plugins.first { $0.url.deletingLastPathComponent().lastPathComponent == name })
            try #require(native.windowsDLL == nil)
            // Normal discovery prefers YAYA. Separately exercise the pinned
            // Windows binaries without changing the user's engine priority.
            let dll = try #require(config.resolve("yaya.dll", in: folder, role: .plugin))
            let original = Plugin(windowsDLL: dll)
            try #require(original.load(directoryURL: folder))
            defer { original.unload() }
            try #require(dll.backend == .emulator && dll.isLoaded)
            try verify(original, name: name, path: "PE")
            try verify(native, name: name, path: "native")
        }
    }
}

/// A directory of scratch copies, each containing just ghost/master and
/// text dictionaries. Excludes Windows DLLs, native modules and user saves.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_DICTIONARY_CASES"] != nil))
@MainActor
struct PortableGhostTests {
    @Test func builtInsBootFromUnmodifiedDictionaries() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_DICTIONARY_CASES"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/sample-dictionaries$"#,
                                options: .regularExpression) != nil)
        let folder = URL(fileURLWithPath: path)
        try #require(UkagakaModuleABI.physicalPath(for: folder) == path)
        let fm = FileManager.default
        let inputs = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                               options: .skipsHiddenFiles).sorted { $0.path < $1.path }
        try #require(!inputs.isEmpty)
        for (index, source) in inputs.enumerated() {
            let base = try TestGhostFixture.makeRoot("ourin-dictionary-case")
            let previous = OurinPaths.testBaseOverride
            OurinPaths.testBaseOverride = base
            defer {
                OurinPaths.testBaseOverride = previous
                try? fm.removeItem(at: base)
            }
            let copy = base.appendingPathComponent("ghost/sample")
            let master = copy.appendingPathComponent("ghost/master")
            let documents = source.appendingPathComponent("ghost/master")
            try #require(UkagakaModuleABI.physicalPath(for: documents) == documents.path)
            let files = try #require(fm.enumerator(at: documents, includingPropertiesForKeys: nil))
            for case let input as URL in files {
                let info = try input.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey,
                                                               .isSymbolicLinkKey, .fileSizeKey])
                try #require(info.isSymbolicLink == false)
                if info.isDirectory == true { continue }
                try #require(info.isRegularFile == true && ["txt", "dic"].contains(input.pathExtension.lowercased()))
                try #require((info.fileSize ?? .max) <= 8 * 1024 * 1024)
                let output = master.appendingPathComponent(String(input.path.dropFirst(documents.path.count + 1)))
                try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: input, to: output)
            }
            let config = try #require(GhostConfiguration.load(from: master))
            let context = prepareYayaDictionaries(ShioriRuntimeLoadContext(
                ghostURL: copy, ghostRoot: master, moduleName: ShioriRuntimeFactory.moduleName(for: config)))
            let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
            try #require(runtime.kind == .yaya || runtime.kind == .satori)
            defer { runtime.unload() }
            try #require(runtime.load(context: context), "case \(index)")
            let headers = ["Sender": "Ourin", "Charset": "UTF-8", "SecurityLevel": "local"]
            _ = runtime.request(method: "NOTIFY", id: "OnInitialize", headers: headers, refs: [], timeout: 5)
            func content(_ id: String, _ ref: String) -> Bool {
                let result = runtime.request(method: "GET", id: id, headers: headers, refs: [ref], timeout: 10)
                let text = result?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return result?.status == 200 && !text.isEmpty && !text.contains("\u{fffd}")
            }
            let first = content("OnFirstBoot", "0")
            let boot = content("OnBoot", "master")
            #expect(first && boot, "case \(index) must return initial and normal boot scripts")
            print("Dictionary fixture \(index) \(runtime.kind) first=\(first) boot=\(boot)")
            runtime.unload()
            #expect(!runtime.isLoaded)
        }
    }
}

/// Unlike PortableGhostTests this suite executes each approved *original*
/// SHIORI in its own guest CPU. The outputs are parsed but never played.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_REAL_PE_GHOSTS"] != nil))
@MainActor
struct PortableRealShioriTests {
    @Test func approvedWindowsDictionariesUseTheOriginalModules() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_REAL_PE_GHOSTS"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/pe-shiori$"#,
                                options: .regularExpression) != nil)
        let config = try #require(WindowsDLLConfiguration.current)
        try #require(config.backend == .emulator && config.wine == nil)
        let store = try TestGhostFixture.makeRoot("ourin-shiori-reload")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = store
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: store)
        }
        let inputs = config.modules.filter { $0.role == .shiori && $0.path.hasPrefix(path + "/") }
        try #require(!inputs.isEmpty)
        for (index, entry) in inputs.enumerated() {
            let master = URL(fileURLWithPath: entry.path).deletingLastPathComponent()
            let root = master.deletingLastPathComponent().deletingLastPathComponent()
            try #require(entry.preferWindows == true && entry.resources?.isEmpty == false)
            try #require(root.deletingLastPathComponent().path == path)
            try #require(UkagakaModuleABI.physicalPath(for: master) == root.path + "/ghost/master")
            let desc = try #require(GhostConfiguration.load(from: master))
            let context = prepareYayaDictionaries(ShioriRuntimeLoadContext(
                ghostURL: root, ghostRoot: master, moduleName: ShioriRuntimeFactory.moduleName(for: desc)))
            let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
            try #require(runtime.kind == .windowsDLL)
            defer { runtime.unload() }
            try #require(runtime.load(context: context), "module \(index) failed to load")
            let headers = ["Sender": "Ourin", "Charset": "UTF-8", "SecurityLevel": "local"]
            _ = runtime.request(method: "NOTIFY", id: "OnInitialize", headers: headers, refs: [], timeout: 2)
            for (id, refs) in [("version", [String]()), ("OnFirstBoot", ["0"]),
                               ("OnBoot", ["master"]), ("OnClose", ["user"])] {
                let result = runtime.request(method: "GET", id: id, headers: headers, refs: refs, timeout: 4)
                let text = result?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let valid = result?.status == 200 && !text.isEmpty && !text.contains("\u{fffd}")
                #expect(valid, "module \(index) must return a valid \(id) response")
            }
            GhostManager.notifyShioriDestruction(runtime, reason: nil)
            runtime.unload()
            #expect(!runtime.isLoaded)
            if entry.privateSaves == true {
                let dll = URL(fileURLWithPath: entry.path)
                let digest = Data(SHA256.hash(data: try WindowsDLLPermissions.snapshot(dll)))
                let kind = try #require(entry.saveKind)
                let state = try WindowsDLLState(module: dll, digest: digest, kind: kind)
                let first = try #require(state.saved)
                try #require(runtime.load(context: context), "module \(index) must reopen its private state")
                let boot = runtime.request(method: "GET", id: "OnBoot", headers: headers, refs: ["master"], timeout: 4)
                #expect(boot?.status == 200 && boot?.value?.isEmpty == false)
                _ = runtime.request(method: "GET", id: "OnClose", headers: headers, refs: ["user"], timeout: 4)
                runtime.unload()
                let next = try #require(try WindowsDLLState(module: dll, digest: digest, kind: kind).saved)
                if kind == .satori {
                    // First unload created exactly one primary. Second unload
                    // must have rotated it, byte for byte, to the backup slot.
                    let payload = first.dropFirst(9).dropLast(32)
                    #expect(next.dropLast(32).suffix(payload.count).elementsEqual(payload))
                    #expect(next.count > first.count)
                }
                for name in kind.reservedNames {
                    #expect(!FileManager.default.fileExists(atPath: master.appendingPathComponent(name).path))
                }
            }
        }
    }
}

/// Copies of the same Windows YAYA engines with the repository's probe
/// dictionary. No scripts or existing save files from a user are needed.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OURIN_PE_SAVE_FIXTURES"] != nil))
@MainActor
struct PortableYayaSaveTests {
    @Test func savedJapaneseVariableSurvivesIndependentProcesses() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_PE_SAVE_FIXTURES"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/pe-saves$"#,
                                options: .regularExpression) != nil)
        let config = try #require(WindowsDLLConfiguration.current)
        try #require(config.backend == .emulator)
        let inputs = config.modules.filter { $0.path.hasPrefix(path + "/") && $0.privateSaves == true }
        try #require(!inputs.isEmpty)
        let base = try TestGhostFixture.makeRoot("ourin-shiori-vars")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        let expected = "再起動・変数-" + UUID().uuidString
        for entry in inputs {
            try #require(entry.saveKind == .yaya)
            let master = URL(fileURLWithPath: entry.path).deletingLastPathComponent()
            try #require(master.deletingLastPathComponent().path == path)
            let module = try #require(config.resolve("yaya.dll", in: master, role: .shiori))
            let runtime = WindowsShioriRuntime(module: module)
            let context = ShioriRuntimeLoadContext(ghostURL: master, ghostRoot: master, moduleName: "yaya.dll")
            defer { runtime.unload() }
            try #require(runtime.load(context: context))
            #expect(runtime.request(method: "GET", id: "OnRead", timeout: 4)?.value == "未保存")
            #expect(runtime.request(method: "GET", id: "OnSet", refs: [expected], timeout: 4)?.value == "saved")
            runtime.unload()
            #expect(!runtime.isLoaded)
            try #require(runtime.load(context: context))
            #expect(runtime.request(method: "GET", id: "OnRead", timeout: 4)?.value == expected)
            runtime.unload()
            #expect(!FileManager.default.fileExists(atPath: master.appendingPathComponent("yaya_variable.cfg").path))
        }
    }
}
