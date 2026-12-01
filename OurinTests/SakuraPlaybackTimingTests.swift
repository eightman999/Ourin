import Foundation
import Testing
@testable import Ourin

// Run with -only-testing:OurinTests/SakuraPlaybackTimingTests in both checkouts.
// Measures GhostManager.runScript through end-of-playback in a macOS app test host.
// Setup and teardown are outside the timed interval. All authored waits are included.
@Suite(.serialized, .eventBridgeIsolated)
struct SakuraPlaybackTimingTests {
    @MainActor
    @Test func instantLetterSpeedKeepsAuthoredWaitsAndNewlines() async throws {
        let root = try TestGhostFixture.makeRoot("ourin-instant-letters")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        let balloon = manager.getBalloonVM(for: 0)
        for text in ["かな", "e\u{301}☔", "👩🏽‍💻🇯🇵"] {
            let started = ContinuousClock.now
            manager.runTranslatedScript(#"\0\![set,balloonwait,0]"# + text + #"\n[half]続き\_w[50]末尾\e"#)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            #expect(balloon.text == text + "\n続き")
            #expect(manager.isPlaying)
            let deadline = started + .seconds(3)
            while manager.isPlaying {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(started.duration(to: .now) >= .milliseconds(50))
            #expect(balloon.text == text + "\n続き末尾")
        }
    }

    @MainActor
    @Test func timedAndImmediateScriptsFinishWithTheExpectedText() async throws {
        let root = try TestGhostFixture.makeRoot("ourin-playback-timing")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        let balloon = manager.getBalloonVM(for: 0)
        let samples = [
            ("typed", #"ちりん。\_w[100]桜。\e"#, "ちりん。桜。"),
            ("quick", #"\_qちりん。\_w[100]桜。\e"#, "ちりん。桜。"),
            ("control-heavy", String(repeating: #"\_q\_q"#, count: 2_048) + #"\_q桜。\e"#, "桜。")
        ]
        for (name, script, expected) in samples {
            var samplesInMilliseconds: [Double] = []
            for _ in 0..<3 {
                let clock = ContinuousClock()
                let start = clock.now
                manager.runScript(script)
                while manager.isPlaying && start.duration(to: clock.now) < .seconds(15) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                let elapsed = start.duration(to: clock.now)
                let parts = elapsed.components
                samplesInMilliseconds.append(Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)
                try #require(!manager.isPlaying)
                #expect(balloon.text == expected)
            }
            let median = samplesInMilliseconds.sorted()[1]
            print("SakuraPlayback \(name) milliseconds \(samplesInMilliseconds) median \(median)")
        }
    }
}
