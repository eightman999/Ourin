import Foundation
import Testing
@testable import Ourin

private final class CloseAllRuntime: GhostShioriRuntime {
    let kind: ShioriRuntimeKind = .native
    var isLoaded = true
    var resourceManager: ResourceManager?
    var response: ShioriRuntimeResponse = .init(ok: true, status: 204)
    var deferredScriptTimeout: TimeInterval?
    var onTranslate: (([String: String], TimeInterval) -> ShioriRuntimeResponse)?
    // beginCloseSequence は request をグローバルキューから呼ぶため、テスト側の
    // ポーリング読み取りと競合しないようロックで保護する。
    private let lock = NSLock()
    private var recordedRequests: [(method: String, id: String, refs: [String])] = []
    var requests: [(method: String, id: String, refs: [String])] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    func load(context: ShioriRuntimeLoadContext) -> Bool { true }

    func request(
        method: String,
        id: String,
        headers: [String: String],
        refs: [String],
        timeout: TimeInterval
    ) -> ShioriRuntimeResponse? {
        lock.lock()
        recordedRequests.append((method, id, refs))
        lock.unlock()
        if id == "OnTranslate", let onTranslate { return onTranslate(headers, timeout) }
        return response
    }

    func unload() { isLoaded = false }
}

@Suite(.serialized)
struct CloseAllSequenceTests {
    @Test @MainActor
    func dependencyTranslationDoesNotHoldMainOrCompleteTwice() async throws {
        let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { _ = manager.shutdown() }
        let runtime = CloseAllRuntime()
        runtime.deferredScriptTimeout = 10
        runtime.response = .init(ok: true, status: 200, value: #"\e"#)
        let release = DispatchSemaphore(value: 0)
        runtime.onTranslate = { headers, timeout in
            #expect(!Thread.isMainThread)
            #expect(timeout == 10)
            #expect(headers["Reference2"] == "OnCloseAll")
            #expect(headers["Reference3"] == "user")
            #expect(release.wait(timeout: .now() + 3) == .success)
            return .init(ok: true, status: 200, value: #"\e"#)
        }
        manager.shioriRuntime = runtime
        var completions = 0
        try #require(manager.beginCloseSequence(eventID: "OnCloseAll", completion: { completions += 1 }))
        try await waitUntil { runtime.requests.last?.id == "OnTranslate" }
        manager.processNextUnit()
        #expect(!manager.canPlayTalkNow())
        #expect(completions == 0)
        release.signal()
        try await waitUntil { completions > 0 }
        manager.processNextUnit()
        #expect(completions == 1)
        #expect(runtime.requests.map(\.id) == ["OnCloseAll", "OnTranslate"])
    }

    @Test @MainActor
    func emptyTranslationStillCompletesClose() async throws {
        let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { _ = manager.shutdown() }
        let runtime = CloseAllRuntime()
        runtime.response = .init(ok: true, status: 200, value: #"\e"#)
        runtime.onTranslate = { _, timeout in
            #expect(timeout == 2)
            return .init(ok: true, status: 200, value: "  ")
        }
        manager.shioriRuntime = runtime
        var completed = false
        try #require(manager.beginCloseSequence(completion: { completed = true }))
        try await waitUntil { completed }
        #expect(completed)
        #expect(runtime.requests.map(\.id) == ["OnClose", "OnTranslate"])
    }

    @Test @MainActor
    func earlierPlaybackCannotCompleteAnOutstandingCloseRequest() async throws {
        let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { _ = manager.shutdown() }
        let runtime = CloseAllRuntime()
        runtime.response = .init(ok: true, status: 200, value: #"\e"#)
        manager.shioriRuntime = runtime
        var completed = 0
        try #require(manager.beginCloseSequence(completion: { completed += 1 }))
        // The request's reply cannot run on the main thread until we yield.
        manager.processNextUnit()
        #expect(completed == 0)
        try await waitUntil { completed != 0 }
        #expect(completed == 1)
        #expect(runtime.requests.map(\.id) == ["OnClose", "OnTranslate"])
    }

    @Test @MainActor
    func numericAndErrorCloseResponsesDoNotStartPlaybackOrBlockCompletion() async throws {
        for (status, value) in [(200, "0"), (500, "failed")] {
            let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            defer { _ = manager.shutdown() }
            let runtime = CloseAllRuntime()
            runtime.response = .init(ok: true, status: status, value: value)
            manager.shioriRuntime = runtime
            var completed = 0
            try #require(manager.beginCloseSequence(completion: { completed += 1 }))
            try await waitUntil(timeoutNanoseconds: 2_000_000_000) { completed != 0 }
            #expect(completed == 1)
            #expect(runtime.requests.map(\.id) == ["OnClose"])
            #expect(!manager.hasPendingScriptPlayback)
        }
    }

    @Test @MainActor
    func closeAllWithAnAnswerOrErrorDoesNotSendOnClose() async throws {
        for status in [200, 500] {
            let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let runtime = CloseAllRuntime()
            runtime.response = .init(ok: status == 200, status: status, value: status == 200 ? #"\e"# : nil)
            manager.shioriRuntime = runtime
            var completed = false
            try #require(manager.beginCloseSequence(eventID: "OnCloseAll", completion: { completed = true }))
            try await waitUntil { completed }
            #expect(completed)
            #expect(runtime.requests.map(\.id) == (status == 200 ? ["OnCloseAll", "OnTranslate"] : ["OnCloseAll"]))
            _ = manager.shutdown()
        }
    }

    @Test @MainActor
    func closeAllUsesGetAndRunsCompletionAfterEmptyResponse() async throws {
        let manager = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-close-all-sequence"))
        let runtime = CloseAllRuntime()
        manager.shioriRuntime = runtime
        var completed = false

        #expect(manager.beginCloseSequence(
            eventID: EventID.OnCloseAll.rawValue,
            reason: "user",
            completion: { completed = true }
        ))

        for _ in 0..<20 where !completed {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        #expect(runtime.requests.first?.method == "GET")
        #expect(runtime.requests.first?.id == "OnCloseAll")
        #expect(runtime.requests.first?.refs == ["user"])
        #expect(runtime.requests.map(\.id) == ["OnCloseAll", "OnClose"])
        #expect(runtime.requests.last?.refs == ["user"])
        #expect(completed)
        _ = manager.shutdown()
    }

    @Test
    func closeAllReferenceLabelsMapToReferenceZeroThroughTwo() {
        let params = EventReferenceTable.params(forEvent: EventID.OnCloseAll.rawValue, refs: [
            "closeReason": "user",
            "menuScope": "0",
            "windowScope": "1"
        ])

        #expect(params["Reference0"] == "user")
        #expect(params["Reference1"] == "0")
        #expect(params["Reference2"] == "1")
    }

    @Test @MainActor
    func reloadUsesGetOnCloseBeforeReplacingGhost() async throws {
        let manager = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-reload-sequence"))
        let runtime = CloseAllRuntime()
        runtime.response = .init(ok: true, status: 200, value: "\\0reload\\e")
        manager.shioriRuntime = runtime

        manager.handleMenuAction("menu_reload")

        for _ in 0..<20 where runtime.requests.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        #expect(runtime.requests.first?.method == "GET")
        #expect(runtime.requests.first?.id == EventID.OnClose.rawValue)
        #expect(runtime.requests.first?.refs == ["reload"])
        _ = manager.shutdown()
    }
}
