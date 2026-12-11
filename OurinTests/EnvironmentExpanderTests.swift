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
    func scriptExpansionKeepsEscapedPercentFollowedByVariableName() {
        let expander = EnvironmentExpander(propertyManager: PropertyManager())

        // \% の直後が変数名でも展開しない（\% 自体は後段のパーサーが % に戻す）
        #expect(expander.expand(script: "\\%month") == "\\%month")
        #expect(expander.expand(script: "100\\% complete") == "100\\% complete")
        #expect(expander.expand(script: "\\%month と \\%day") == "\\%month と \\%day")

        // % そのものの展開は従来どおり
        let expanded = expander.expand(script: "%month")
        #expect(expanded != "%month")
        #expect(Int(expanded) != nil)
        #expect(expander.expand(script: "%month") == expander.expand(text: "%month"))
    }

    @Test
    func scriptExpansionTreatsEscapedBackslashAsOnePair() {
        let expander = EnvironmentExpander(propertyManager: PropertyManager())

        // \\ の直後の %month は展開される（\\ + \% の並びは \\ を先に読む）
        let expanded = expander.expand(script: "\\\\%month")
        #expect(expanded.hasPrefix("\\\\"))
        #expect(!expanded.contains("%month"))
        #expect(expander.expand(script: "\\\\\\%month") == "\\\\\\%month")
        // 後ろに文字が無い末尾の \ はそのまま
        #expect(expander.expand(script: "abc\\") == "abc\\")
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

    @Test @MainActor
    func bootScriptSelfAndKeroNameUseGhostOwnDescriptNames() {
        let manager = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-boot-selfname"))
        defer { manager.shutdown() }
        // 保存値（初回は未設定、別ゴーストの後は前回の名前）が残っていても、
        // OnNotifySelfInfo より先に展開される起動時の応答は自身の descript.txt の名前になる。
        manager.sakuraEngine.envExpander.selfname = "前回のゴースト"
        manager.sakuraEngine.envExpander.keroname = "前回の相方"
        let config = GhostConfiguration(name: "テストゴースト", sakuraName: "さくら", keroName: "うにゅう")

        manager.applyCharacterNames(from: config)

        let script = "\\h%selfnameと%keroname。\\e"
        #expect(
            manager.translateForDisplay(script, context: .init(eventID: "OnBoot"))
                == "\\hさくらとうにゅう。\\e"
        )
    }

    @Test @MainActor
    func ownCharacterNamesSurviveSharedSelfInfoBroadcast() {
        let defaults = UserDefaults.standard
        let savedSakura = defaults.object(forKey: "OurinSakuraName")
        let savedKero = defaults.object(forKey: "OurinKeroName")
        let manager = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-shared-selfname"))
        defer {
            manager.shutdown()
            if let savedSakura { defaults.set(savedSakura, forKey: "OurinSakuraName") } else { defaults.removeObject(forKey: "OurinSakuraName") }
            if let savedKero { defaults.set(savedKero, forKey: "OurinKeroName") } else { defaults.removeObject(forKey: "OurinKeroName") }
        }
        let config = GhostConfiguration(name: "テストゴースト", sakuraName: "さくら", keroName: "うにゅう")
        manager.ghostConfig = config
        manager.applyCharacterNames(from: config)

        // EventBridge は OnNotifySelfInfo を全セッションへ配る。他ゴーストの名前で自分の値を上書きしない。
        manager.saveCharacterNames(sakuraName: "他のゴースト", keroName: "他の相方")

        #expect(
            manager.translateForDisplay("%selfname/%keroname", context: .init(eventID: "OnBoot"))
                == "さくら/うにゅう"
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
