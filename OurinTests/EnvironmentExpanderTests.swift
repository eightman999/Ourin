import Foundation
import Testing
@testable import Ourin

@Suite(.serialized)
struct EnvironmentExpanderTests {
    @Test
    func lastGhostNameExpandsFromStaticContext() {
        let mgr = PropertyManager()
        let expander = EnvironmentExpander(propertyManager: mgr)
        EnvironmentExpander.lastInstalledGhostName = "TestGhost"
        EnvironmentExpander.lastInstalledObjectName = "TestObject"
        defer {
            EnvironmentExpander.lastInstalledGhostName = nil
            EnvironmentExpander.lastInstalledObjectName = nil
        }
        #expect(expander.expand(text: "installed: %lastghostname") == "installed: TestGhost")
        #expect(expander.expand(text: "object: %lastobjectname") == "object: TestObject")
    }

    @Test
    func lastGhostNameEmptyWhenUnset() {
        let mgr = PropertyManager()
        let expander = EnvironmentExpander(propertyManager: mgr)
        EnvironmentExpander.lastInstalledGhostName = nil
        #expect(expander.expand(text: "%lastghostname") == "")
    }

    @Test
    func defaultLexiconIsInjectedForSupportedWordClasses() {
        let mgr = PropertyManager()
        let expander = EnvironmentExpander(propertyManager: mgr)
        let keys = ["ms", "mz", "ml", "mc", "mh", "mt", "me", "mp", "m?", "dms"]

        for key in keys {
            #expect(expander.lexicon[key]?.isEmpty == false)
            let expanded = expander.expand(text: "%\(key)")
            #expect(!expanded.isEmpty)
            #expect(expanded != "%\(key)")
        }
    }

    @Test
    func sakuraScriptEngineExpandsDefaultWordClassesInText() {
        let engine = SakuraScriptEngine()

        let tokens = engine.parse(script: "%msが%mpの%mhで%meを食べた。")

        guard case .text(let text) = tokens.first else {
            Issue.record("Expected the first token to be text")
            return
        }
        #expect(!text.contains("%ms"))
        #expect(!text.contains("%mp"))
        #expect(!text.contains("%mh"))
        #expect(!text.contains("%me"))
    }

    @Test
    func percentStarExpandsToCommunicationMarkerCommand() {
        let engine = SakuraScriptEngine()

        #expect(engine.expandEnvironment(in: "本文%*") == "本文\\![*]")
        #expect(
            engine.parse(script: engine.expandEnvironment(in: "本文%*"), expandEnvironment: false)
                == [.text("本文"), .command(name: "!", args: ["*"])]
        )
    }

    @Test func expansionPreservesUnicodeAndSyntaxPriority() {
        let expander = EnvironmentExpander(propertyManager: PropertyManager())
        expander.selfname = "桜"
        expander.keroname = "鈴"
        for prefix in ["", "🇯🇵", "e\u{301}", "あ％", "👩🏽‍💻"] {
            for suffix in ["", "👨‍👩‍👦", "\u{301}"] {
                let cases = [
                    ("本文", "本文"),
                    ("%SELFNAME", "桜"),
                    ("%charname[1] %selfname", "鈴 %selfname"),
                    ("%charname(1) %charname[0]", "鈴 桜"),
                    ("%(charname(0)) %charname[1] %selfname", "桜 %charname[1] %selfname")
                ]
                for (input, expected) in cases {
                    #expect(Array(expander.expand(text: prefix + input + suffix).utf8)
                            == Array((prefix + expected + suffix).utf8))
                }
            }
        }
    }
}

@Suite(.serialized, .eventBridgeIsolated)
struct SakuraPlaybackQueueTests {
    @Test func queueOperationsKeepScriptOrder() {
        for prefix in 0...6 {
            for consumed in 0...prefix {
                for added in 0...4 {
                    var queue = GhostManager.PlaybackQueue()
                    for id in 0..<prefix { queue.append(.scope(id)) }
                    for _ in 0..<consumed { _ = queue.popFirst() }
                    let remaining = queue.count
                    for id in 0..<added { queue.append(.scope(100 + id)) }
                    queue.prioritizeAppendedUnits(after: remaining)
                    queue.prepend(.scope(-1))
                    let following = queue
                    queue.append(contentsOf: following)
                    let once = [-1] + Array(100..<(100 + added)) + Array(consumed..<prefix)
                    var observed: [Int] = []
                    while case .scope(let id) = queue.popFirst() { observed.append(id) }
                    #expect(observed == once + once)
                    #expect(queue.isEmpty)
                }
            }
        }
    }

}

@Suite(.serialized, .eventBridgeIsolated)
struct SakuraPlaybackGenerationTests {
    @MainActor
    @Test func replacingAScriptCannotAdvancePastItsClickWait() async throws {
        let root = try TestGhostFixture.makeRoot("ourin-replaced-playback")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        let balloon = manager.getBalloonVM(for: 0)
        let replacement = #"\_q始\x[noclear]終\e"#
        for phase in ["queued start", "scheduled wait", "running command"] {
            switch phase {
            case "scheduled wait":
                manager.runScript(#"\_q旧\_w[50]旧\e"#)
                await withCheckedContinuation { resume in
                    DispatchQueue.main.async { resume.resume() }
                }
                try #require(balloon.text == "旧")
                manager.runScript(replacement)
            case "running command":
                manager.playbackQueue.append(.deferredCommand { manager.runScript(replacement) })
                manager.processNextUnit()
            default:
                manager.runScript(#"\_q旧\e"#)
                manager.runScript(replacement)
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(balloon.text == "始", "Replaced during \(phase)")
            #expect(manager.isPlaying)
            manager.onBalloonClicked(fromScope: 0)
            #expect(balloon.text == "始終")
            #expect(!manager.isPlaying)
        }
    }
}
