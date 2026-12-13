import CryptoKit
import Foundation
import Testing
@testable import Ourin

/// Optional, offline probe of the two native Go ports. Each pinned NAR
/// contains the port's unmodified descriptors and binary with a new, empty
/// configuration. No account data, calendar fetch, or OnCommunicate.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_MAC_PLUGIN_FIXTURES"] != nil))
@MainActor
struct MacPluginPortTests {
    @Test
    func installAndNotifyNativePortsWithoutServiceCalls() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_MAC_PLUGIN_FIXTURES"])
        let input = URL(fileURLWithPath: path, isDirectory: true)
        let base = try TestGhostFixture.makeRoot("ourin-mac-plugin-ports")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        let profiles = [
            (file: "GoogleCalendar", name: "ukagakaGoogleCalendar", sender: "GolangGoogleCalendar",
             digest: "972e8f22f60ef681a9315d657c7494e92419276dff8365fb68e98dd4dd6b9bb8"),
            (file: "simpleChatGPT", name: "ukagakaSimpleChatGPT", sender: "GolangAI",
             digest: "c6a767c3a4ee5e0506c23c97e2f2f55473cdb912f4f7b9c2fed835c9a898e55f")
        ]
        let pluginRoot = try OurinPaths.subdirectory("plugin")
        for profile in profiles {
            let nar = profile.file + ".nar"
            let data = try Data(contentsOf: input.appendingPathComponent(nar))
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try #require(actual == profile.digest)
            let archive = base.appendingPathComponent(nar)
            try data.write(to: archive, options: .withoutOverwriting)
            let result = try NarInstaller().installWithResult(fromNar: archive)
            let expected = pluginRoot.appendingPathComponent(profile.name)
            try #require(result.target.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path)
        }
        let registry = PluginRegistry()
        defer { registry.unloadAll() }
        for _ in 0..<2 {
            registry.discoverAndLoad(in: [pluginRoot])
            try #require(registry.plugins.count == profiles.count)
            for profile in profiles {
                let plugin = try #require(registry.plugins.first { registry.metas[$0]?.name == profile.name })
                let meta = try #require(registry.metas[plugin])
                #expect(meta.isNative && meta.receivesOtherGhostTalk(at: .before))
                #expect(!meta.receivesOtherGhostTalk(at: .after))
                #expect(plugin.convention == .ukagaka && plugin.url.lastPathComponent == "main.dylib")
                #expect(plugin.windowsDLL == nil && plugin.engine == nil)
                let response = try plugin.get(id: "version")
                #expect(response.statusCode == 204)
                #expect(response.otherHeaders.contains { $0.key.lowercased() == "sender" && $0.value == profile.sender })
            }
            registry.dispatchOnOtherGhostTalk(script: #"\0test\e"#, ghostName: "Demo", baseName: "Sakura",
                                              eventID: "OnTalk", phase: .before)
            for plugin in registry.plugins {
                #expect(try plugin.get(id: "OnSecondChange").statusCode == 204)
            }
            registry.unloadAll()
        }
    }
}

/// Real Rust PLUGIN, disposable JSON-lines peer instead of a voice service.
/// Only the pinned synthetic NAR may be installed by this opt-in test.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_SPEAKER_FIXTURE"] != nil))
@MainActor
struct SpeakerPluginPortTests {
    private struct Record: Decodable {
        let method: String
        let expected: Bool?
    }

    @Test func rustPluginHandsOneJapaneseTalkToItsWorkerBeforeShutdown() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_SPEAKER_FIXTURE"])
        let archive = URL(fileURLWithPath: path).appendingPathComponent("GhostSpeaker.nar")
        let data = try Data(contentsOf: archive)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try #require(digest == "67553cc4f5bc8c6423c041a9616905bf68725b2f5bbfad4b05f4a82f8e159cc6")
        let base = try TestGhostFixture.makeRoot("ourin-speaker")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        let nar = base.appendingPathComponent("GhostSpeaker.nar")
        try data.write(to: nar, options: .withoutOverwriting)
        let installed = try NarInstaller().installWithResult(fromNar: nar)
        let plugins = try OurinPaths.subdirectory("plugin")
        let directory = installed.target.resolvingSymlinksInPath()
        try #require(directory.path == plugins.appendingPathComponent("GhostSpeaker").resolvingSymlinksInPath().path)
        try #require(FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("ghost_speaker_worker").path))
        let registry = PluginRegistry()
        defer { registry.unloadAll() }
        for _ in 0..<2 {
            registry.discoverAndLoad(in: [plugins])
            let plugin = try #require(registry.plugins.first { $0.url.lastPathComponent == "ghost_speaker.dylib" })
            let meta = try #require(registry.metas[plugin])
            try #require(meta.isNative && meta.receivesOtherGhostTalk(at: .before))
            #expect(!meta.receivesOtherGhostTalk(at: .after))
            let dispatcher = PluginEventDispatcher(registry: registry)
            for phase in [PluginOtherGhostTalkTiming.before, .after] {
                dispatcher.onOtherGhostTalk(ghostName: "桜", baseName: "桜", reasons: "", eventID: "OnTalk",
                                            script: #"\0音声テスト\e"#, refs: ["項目", "次"], phase: phase)
            }
            dispatcher.onOtherGhostTalk(ghostName: "桜", baseName: "桜", reasons: "plugin-script", eventID: "OnTalk",
                                        script: #"\0再通知しない\e"#, refs: [], phase: .before)
            var done = false
            dispatcher.stop(finishPending: true) { done = true }
            try await waitUntil { done }
            try #require(done)
            registry.unloadAll()
        }
        let log = try String(contentsOf: directory.appendingPathComponent("worker-events.jsonl"), encoding: .utf8)
        let records = try log.split(separator: "\n").map { try JSONDecoder().decode(Record.self, from: Data($0.utf8)) }
        #expect(records.filter { $0.method != "PopDialog" }.map(\.method) ==
                Array(repeating: ["Init", "SpeakAsync", "GetEngineStatus", "GracefulShutdown"], count: 2).flatMap { $0 })
        #expect(records.compactMap(\.expected) == [true, true])
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("vars.yaml").path))
    }
}
