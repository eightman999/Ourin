import AppKit
import Foundation
import Testing
@testable import Ourin

/// Optional upstream Windows DLLs, staged as two isolated packages. No
/// user mailbox, host database or external service is involved.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_PE_NATIVE_PLUGIN_DIR"] != nil))
@MainActor
struct PortableNativePluginTests {
    private func checkedDirectory() throws -> URL {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_PE_NATIVE_PLUGIN_DIR"])
        try #require(path.range(of: #"^/private/tmp/ourin-[a-zA-Z0-9.-]+/native-plugins$"#,
                                options: .regularExpression) != nil)
        let directory = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("plugin")
        let config = try #require(WindowsDLLConfiguration.current)
        try #require(config.backend == .emulator && config.wine == nil)
        let hashes = [
            "console": "f20aca1d0a7cbf4880dff67c11d540d964037522656f2a5f9d847ae9d543cd17",
            "mailbox": "c6a4525d5cd45846559e9f48f99543dd39b807cbf753129fa8d616a89237eb32"
        ]
        let fm = FileManager.default
        try #require(UkagakaModuleABI.physicalPath(for: directory) == directory.path)
        try #require(try Set(fm.contentsOfDirectory(atPath: directory.path)) == Set(hashes.keys))
        for (name, hash) in hashes {
            let folder = directory.appendingPathComponent(name)
            let files = try fm.contentsOfDirectory(atPath: folder.path).sorted()
            try #require(files == ["descript.txt", "install.txt", "main.dll"])
            for file in files {
                let url = folder.appendingPathComponent(file)
                try #require(UkagakaModuleABI.physicalPath(for: url) == url.path)
            }
            let url = folder.appendingPathComponent("main.dll")
            let entry = try #require(config.modules.first { $0.path == url.path && $0.role == .plugin })
            try #require(entry.sha256 == hash && entry.resources == nil && entry.dependencies == nil)
            try #require(!entry.permitsDialog && entry.managed != true && entry.privateSaves != true)
            try #require(entry.pluginDatabase == (name == "mailbox" ? "mailbox.db" : nil))
        }
        return directory
    }

    @Test func staticTLSAndPrivateMailboxReopenWithTheRegistry() throws {
        let directory = try checkedDirectory()
        let fm = FileManager.default
        let scratch = try TestGhostFixture.makeRoot("ourin-native-plugins")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = scratch
        defer {
            OurinPaths.testBaseOverride = previous
            try? fm.removeItem(at: scratch)
        }
        let registry = PluginRegistry()
        defer { registry.unloadAll() }
        func open() throws -> Plugin {
            registry.discoverAndLoad(in: [directory])
            try #require(registry.plugins.count == 2)
            func find(_ name: String) throws -> Plugin {
                let plugin = try #require(registry.plugins.first { $0.url.deletingLastPathComponent().lastPathComponent == name })
                try #require(plugin.windowsDLL?.backend == .emulator && plugin.windowsDLL?.isLoaded == true)
                return plugin
            }
            let console = try find("console")
            #expect(try console.get(id: "version", sender: "Ourin").value == "1.0.0")
            #expect(try console.get(id: "OnMenuExec", sender: "Ourin").statusCode == 204)
            #expect(console.windowsDLL?.emulatorStateURL == nil)
            let plugin = try find("mailbox")
            #expect(try plugin.get(id: "version", sender: "Ourin").value == "1.0.2")
            let event = try plugin.get(id: "OnGhostBoot", sender: "Ourin")
            #expect(event.otherHeaders.contains { $0.key.lowercased() == "event" && $0.value == "OnExistPluginMailBox" })
            let menu = try plugin.get(id: "OnMenuExec", sender: "Ourin")
            #expect(menu.script?.contains("OnCheckMail") == true)
            return plugin
        }
        func list(_ plugin: Plugin, checked: Bool) throws -> String {
            let result = try plugin.get(id: "OnCheckMail", sender: "Ourin",
                                        references: ["Reference0": checked ? "1" : "0", "Reference1": "0"])
            return try #require(result.script)
        }
        let title = "小箱の試験"
        let body = "さくらの鈴を鳴らしました"
        let first = try open()
        let file = try #require(first.windowsDLL?.emulatorStateURL)
        let physicalRoot = try #require(UkagakaModuleABI.physicalPath(for: scratch))
        try #require(file.deletingLastPathComponent().path == physicalRoot + "/Ourin-WindowsDLL-Data")
        try #require(!fm.fileExists(atPath: file.path))
        let sent = try first.notify(id: "OnSendMail", sender: "Ourin", references: [
            "Reference0": "81", "Reference1": "2020", "Reference2": "01", "Reference3": "01",
            "Reference4": "テスト係", "Reference5": title, "Reference6": body
        ])
        #expect(sent.statusCode == 204)
        #expect(try list(first, checked: false).contains(title))
        registry.unloadAll()
        let unread = try Data(contentsOf: file)
        #expect(WindowsDLLState.Kind.pluginDatabase("mailbox.db").accepts(unread))

        let second = try open()
        try #require(second.windowsDLL !== first.windowsDLL)
        let inbox = try list(second, checked: false)
        #expect(inbox.contains("テスト係") && inbox.contains(title))
        let read = try second.get(id: "OnOpenMail", sender: "Ourin",
                                  references: ["Reference0": "Ourin", "Reference1": "81", "Reference2": "0"])
        #expect(read.script?.contains(body) == true && read.script?.contains(title) == true)
        registry.unloadAll()
        let opened = try Data(contentsOf: file)
        #expect(opened != unread && WindowsDLLState.Kind.pluginDatabase("mailbox.db").accepts(opened))

        let third = try open()
        #expect(try !list(third, checked: false).contains(title))
        #expect(try list(third, checked: true).contains(title))
        registry.unloadAll()
        #expect(try Data(contentsOf: file) == opened)
        let remaining = try fm.contentsOfDirectory(atPath: directory.appendingPathComponent("mailbox").path)
        #expect(remaining.sorted() == ["descript.txt", "install.txt", "main.dll"])
    }

    @Test func mailboxChoiceRetainsTheGhostThatOpenedTheMenu() async throws {
        let directory = try checkedDirectory()
        let scratch = try TestGhostFixture.makeRoot("ourin-ghost-mailbox")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = scratch
        let suite = "Ourin.PluginChoices.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: scratch)
        }
        let registry = PluginRegistry()
        defer { registry.unloadAll() }
        registry.discoverAndLoad(in: [directory])
        let mailbox = try #require(registry.plugins.first { registry.metas[$0]?.name == "MailBox" })
        try #require(mailbox.windowsDLL?.backend == .emulator && mailbox.windowsDLL?.isLoaded == true)
        let other = try mailbox.notify(id: "OnSendMail", sender: "別のゴースト", references: [
            "Reference0": "81", "Reference1": "2020", "Reference2": "01", "Reference3": "01",
            "Reference4": "別の係", "Reference5": "別の件名", "Reference6": "別の本文"
        ])
        try #require(other.statusCode == 204)

        let ghost = GhostManager(ghostURL: scratch)
        ghost.ghostConfig = GhostConfiguration(name: "試験用ゴースト")
        ghost.sessionDefaults = defaults
        ghost.balloonSelectionDefaults = defaults
        ghost.usageStore = RateOfUseStore(defaults: defaults)
        ghost.eventToken = EventBridge.shared.register(runtime: nil, ghostManager: ghost)
        ghost.setupWindows()
        defer { _ = ghost.shutdown() }
        let bystander = GhostManager(ghostURL: scratch.appendingPathComponent("other"))
        bystander.ghostConfig = GhostConfiguration(name: "別のゴースト")
        bystander.sessionDefaults = defaults
        bystander.balloonSelectionDefaults = defaults
        bystander.usageStore = RateOfUseStore(defaults: defaults)
        bystander.eventToken = EventBridge.shared.register(runtime: nil, ghostManager: bystander)
        defer { _ = bystander.shutdown() }
        let delegate = AppDelegate.resolve() ?? AppDelegate()
        let previousDispatcher = delegate.pluginDispatcher
        let previousManager = delegate.ghostManager
        let dispatcher = PluginEventDispatcher(registry: registry)
        delegate.pluginDispatcher = dispatcher
        delegate.ghostManager = bystander
        defer {
            delegate.pluginDispatcher = previousDispatcher
            delegate.ghostManager = previousManager
            dispatcher.stop()
        }

        func waitFor(_ stage: String, _ condition: () -> Bool) async throws {
            for _ in 0..<160 {
                if !ghost.hasPendingScriptPlayback && condition() { return }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            try #require(!ghost.hasPendingScriptPlayback && condition(), "MailBox did not finish \(stage)")
        }
        func choice(_ id: String, _ firstReference: String) -> Int? {
            ghost.pendingChoices.firstIndex {
                guard $0.pluginOrigin, case .event(let event, let refs) = $0.action else { return false }
                return event == id && refs.first == firstReference
            }
        }
        func click(_ index: Int) throws {
            let vm = ghost.getBalloonVM(for: 0)
            try #require(ghost.balloonWindows[0]?.isVisible == true && ghost.inlineChoiceIndices.contains(index))
            let anchor = try #require(vm.anchors.first { $0.choiceIndex == index && $0.range.length > 0 })
            ghost.onBalloonAnchorClicked(anchor, fromScope: 0)
        }
        // Both commands go through SakuraScript playback and the same plugin queue.
        ghost.runScript(#"\![notifyplugin,MailBox,OnSendMail,81,2020,01,01,試験係,小箱の試験,さくらの鈴を鳴らしました]\![raiseplugin,MailBox,OnMenuExec]"#)
        try await waitFor("menu") { choice("OnCheckMail", "2") != nil }
        // A different plugin can append a link while this menu is still visible.
        ghost.runPluginScript(#"\_a[OnOther]別のリンク\_a"#, options: ["nobreak"], originPluginID: "other-plugin")
        try await waitFor("appended link") {
            ghost.getBalloonVM(for: 0).anchors.contains { $0.originPluginID == "other-plugin" }
        }
        try click(try #require(choice("OnCheckMail", "2")))
        try await waitFor("per-ghost inbox") { choice("OnOpenMail", "試験用ゴースト") != nil }
        let inbox = ghost.getBalloonVM(for: 0).text
        #expect(inbox.contains("小箱の試験") && !inbox.contains("別の件名"))
        try click(try #require(choice("OnOpenMail", "試験用ゴースト")))
        try await waitFor("message") { ghost.getBalloonVM(for: 0).text.contains("さくらの鈴を鳴らしました") }
        #expect(!ghost.getBalloonVM(for: 0).text.contains("別の本文"))
        #expect(bystander.pendingChoices.isEmpty && bystander.getBalloonVM(for: 0).text.isEmpty)
    }
}
