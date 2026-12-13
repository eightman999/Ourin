import Foundation
import Testing
@testable import Ourin

struct BacklogStorageTests {
    @Test func inlineThresholdUsesGraphemesAndNeverOpensAStore() {
        var attempts = 0
        func attemptOpen() -> BacklogTextStore? {
            attempts += 1
            return nil
        }
        let exact = String(repeating: "あ", count: 999_999) + "👨‍👨‍👧‍👦"
        for value in ["桜", exact] {
            let entry = GhostBacklogEntry(text: value, store: attemptOpen())
            #expect(entry.overflow == nil)
            #expect(entry.text == value)
        }
        #expect(attempts == 0)
        let oversized = exact + "!"
        let fallback = GhostBacklogEntry(text: oversized, store: attemptOpen())
        #expect(attempts == 1)
        #expect(fallback.text == oversized)
    }

    @Test func onlySuffixReachesPrivateSQLiteAndRoundTripsExactly() throws {
        let prefix = String(repeating: "a", count: 999_999) + "は\u{3099}"
        let suffix = "桜🌸\0\n" + String(repeating: "Ourin-SQLite-probe", count: 12_000)
        let original = prefix + suffix
        let entry = GhostBacklogEntry(text: original)
        let overflow = try #require(entry.overflow)
        defer { overflow.store.close() }
        #expect(entry.inlineText.utf8.elementsEqual(prefix.utf8))
        #expect(overflow.text?.utf8.elementsEqual(suffix.utf8) == true)
        #expect(entry.text.utf8.elementsEqual(original.utf8))
        let url = overflow.store.fileURL
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = try #require(attributes[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o077 == 0)
        let file = try Data(contentsOf: url)
        #expect(file.starts(with: "SQLite format 3\0".utf8))
        #expect(file.count >= suffix.utf8.count && file.count < original.utf8.count)
        #expect(file.range(of: Data("Ourin-SQLite-probe".utf8)) == nil)
        #expect(entry.text.utf8.elementsEqual(original.utf8))
    }

    @Test func failedWriteKeepsOriginalInMemory() throws {
        let store = try #require(BacklogTextStore())
        store.close()
        let original = String(repeating: "X", count: 1_000_001)
        let entry = GhostBacklogEntry(text: original, store: store)
        #expect(entry.overflow == nil)
        #expect(entry.text == original)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    @MainActor
    @Test func onlyVisibleTextIsStoredAndEvictionReleasesTheLastDatabase() throws {
        let root = try TestGhostFixture.makeRoot("ourin-backlog")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        let prefix = String(repeating: "B", count: 1_000_000)
        for suffix in ["first", "second"] {
            manager.recordBacklog(from: "control-only", displayTokens: [
                .scope(0), .text(prefix), .surface(7), .newline, .text(suffix), .end
            ])
        }
        let url = try #require(manager.backlogEntries.first?.overflow?.store.fileURL)
        #expect(manager.backlogEntries.last?.overflow?.store.fileURL == url)
        #expect(manager.backlogEntries.first?.overflow?.text == "\nfirst")
        for number in 1...199 { manager.recordBacklog(from: "short \(number)") }
        #expect(manager.backlogEntries.count == 200)
        #expect(manager.backlogEntries.first?.text == prefix + "\nsecond")
        #expect(FileManager.default.fileExists(atPath: url.path))
        manager.recordBacklog(from: "last")
        #expect(manager.backlogEntries.count == 200)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    @Test func clearAndShutdownInvalidateSnapshotsWithoutTouchingOtherGhosts() throws {
        let root = try TestGhostFixture.makeRoot("ourin-backlog-lifetime")
        defer { try? FileManager.default.removeItem(at: root) }
        let a = GhostManager(ghostURL: root.appendingPathComponent("a"))
        let b = GhostManager(ghostURL: root.appendingPathComponent("b"))
        defer { _ = a.shutdown(); _ = b.shutdown() }
        let text = String(repeating: "a", count: 1_000_001)
        for ghost in [a, b] { ghost.recordBacklog(from: "", displayTokens: [.text(text)]) }
        let first = try #require(a.backlogEntries.first?.overflow)
        let second = try #require(b.backlogEntries.first?.overflow)
        #expect(first.store.fileURL != second.store.fileURL)
        a.clearBacklog()
        #expect(a.backlogEntries.isEmpty && first.text == nil)
        #expect(!FileManager.default.fileExists(atPath: first.store.fileURL.path))
        #expect(second.text == "a")
        _ = b.shutdown()
        #expect(b.backlogEntries.isEmpty && second.text == nil)
        #expect(!FileManager.default.fileExists(atPath: second.store.fileURL.path))
        b.recordBacklog(from: "", displayTokens: [.text(text)])
        #expect(b.backlogEntries.isEmpty)
    }
}
