import Foundation
import Testing
@testable import Ourin

struct PlaybackOrderingPropertyTests {
    // Fixes: 5eccc8d, c41c30c.
    @Test @MainActor func bracketedWaitArgumentsAndCommunicationMarkersStayOutOfSpokenText() throws {
        let root = try TestGhostFixture.makeRoot("ourin-numeric-wait")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        let engine = SakuraScriptEngine()
        for digits in ["0", "9", "10", "25", "099", "12345"] {
            let value = try #require(Double(digits))
            manager.sakuraEngine.run(script: "\\w[\(digits)]")
            if case .wait(let seconds) = manager.playbackQueue.popFirst() {
                #expect(seconds == value * 0.05)
            } else {
                Issue.record("Expected a bracketed wait for \(digits)")
            }
            #expect(manager.playbackQueue.isEmpty)

            let firstDigit = String(digits.prefix(1))
            let validShorthand = firstDigit != "0"
            let shortArguments = validShorthand ? [firstDigit] : []
            let literalDigits = validShorthand ? String(digits.dropFirst()) : digits
            for word in ["x", "鈴", "🙂"] {
                #expect(engine.parse(script: word + "\\w[\(digits)]" + word + "%*") == [
                    .text(word), .command(name: "w", args: [digits]), .text(word), .command(name: "!", args: ["*"])
                ])
                #expect(engine.parse(script: word + "\\w" + digits + word + "%*") == [
                    .text(word), .command(name: "w", args: shortArguments),
                    .text(literalDigits + word), .command(name: "!", args: ["*"])
                ])
            }
        }
    }

    // Fixes: 327e600, 8d8c5b2, c1458b2.
    @Test @MainActor func blankAndNumericControlResponsesPreserveTalk() throws {
        let root = try TestGhostFixture.makeRoot("ourin-control-responses")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        for text in ["hello", "鈴", #"\0こんにちは\e"#] {
            for number in ["0", "-1", "2.75", "1e3"] {
                for padding in ["", " ", "\t"] {
                    let numeric = padding + number + padding
                    #expect(!GhostManager.shouldAcceptTranslationResponse(original: text, candidate: numeric))
                    #expect(GhostManager.shouldAcceptTranslationResponse(original: number, candidate: numeric))
                    #expect(!GhostManager.shouldAcceptTranslationResponse(original: text, candidate: padding))
                    #expect(GhostManager.shouldAcceptTranslationResponse(original: text, candidate: text + number))
                    manager.runNotifyScript(numeric, translationContext: .init(eventID: "OnChoiceSelect"))
                    #expect(manager.backlogEntries.isEmpty)
                    #expect(!manager.isPlaying)
                }
            }
        }
    }

    // Fixes: 6ee967f, 81be279, b39bb8c, 01a473e, 0be5ca8, fc9f870, 87dddb0, ebdd9d5, a5edc7a, dbdec0b.
    @Test @MainActor func commandsRemainBetweenTheirSurroundingText() throws {
        let root = try TestGhostFixture.makeRoot("ourin-playback-order")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }

        // Generate every ordered pair, including repeated commands and pairs of different kinds.
        let commands = [
            (#"\f[align,right]"#, "deferred"), (#"\4"#, "moveAway"),
            (#"\![sound,pause,tone.wav]"#, "deferred"), (#"\![set,alpha,75,100]"#, "alpha"),
            (#"\![anim,stop]"#, "deferred"), (#"\![hide]"#, "deferred"),
            (#"\![lock,repaint]"#, "deferred"), (#"\![notify,OnTest,ref]"#, "deferred"),
            (#"\![get,word,lookup]"#, "deferred"), (#"\__v[disable]"#, "voice")
        ]
        for (first, firstKind) in commands {
            for (second, secondKind) in commands {
                let script = "A" + first + "B" + second + "C"
                manager.sakuraEngine.run(script: script)
                let order = manager.playbackQueue.map { unit in
                    switch unit {
                    case .textToken(let value): "text:" + value
                    case .speakTextToken(let value): "speak:" + value
                    case .deferredCommand: "deferred"
                    case .moveAway: "moveAway"
                    case .setAlpha: "alpha"
                    case .voiceCommand: "voice"
                    default: "unexpected"
                    }
                }
                #expect(order == ["text:A", "speak:A", firstKind, "text:B", "speak:B", secondKind, "text:C", "speak:C"],
                        "script=\(script)")
                manager.playbackQueue.removeAll()
            }
        }
    }
}
