import Foundation
import Testing
@testable import Ourin

@Suite(.eventBridgeIsolated)
struct SakuraScriptTerminationTests {
    @Test(arguments: ["", "日本語", "e\u{301}👩🏽‍💻", #"\\e"#],
          ["", "残り", #"\n\w100"#, #"\![quicksection,false]\e本文"#])
    func endBoundsTokensAndDisplayedText(prefix: String, tail: String) {
        let engine = SakuraScriptEngine()
        let script = prefix + #"\e"# + tail

        #expect(engine.parse(script: script) == engine.parse(script: prefix) + [.end])
        #expect(engine.displayText(from: script) == engine.displayText(from: prefix))
    }

    @Test
    func choiceRangeCannotConsumeAnEndTag() {
        let tokens = SakuraScriptEngine().parse(script: #"\__q[OnSelect]本文\e非表示\__q"#)

        #expect(tokens == [.choiceQueue(title: "", id: "OnSelect", references: []),
                           .text("本文"), .end])
    }

    @Test
    func localJumpCanBypassAnEndTag() {
        let script = #"\j[Target]非表示\e\_a[Target]本文\_a\e非表示"#
        #expect(SakuraScriptEngine().displayText(from: script) == "本文")
    }

    @Test(arguments: ["!", "?"], ["字", "末尾", "👩🏽‍💻末尾"])
    func unclosedPassthroughKeepsItsTrailingText(marker: String, text: String) {
        let engine = SakuraScriptEngine()
        let script = "\\_" + marker + text
        #expect(engine.parse(script: script) == [.command(name: "_" + marker, args: []), .text(text)])
    }

    @Test
    func endTagInPassthroughRemainsLiteral() {
        let script = #"\_?\e\_?本文\e非表示"#
        #expect(SakuraScriptEngine().displayText(from: script) == #"\e本文"#)
    }

    @MainActor
    @Test
    func playbackIgnoresTextAndWaitAfterItsEndTag() async throws {
        let root = try TestGhostFixture.makeRoot("ourin-script-termination")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }

        manager.runScript(#"\_q本文\e\_w[60000]非表示"#)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while manager.isPlaying && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(manager.getBalloonVM(for: 0).text == "本文")
        #expect(manager.playbackQueue.isEmpty)
        #expect(!manager.isPlaying)
    }
}
