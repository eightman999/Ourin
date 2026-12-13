import Foundation
import Testing
@testable import Ourin

@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct EventSessionLifecycleTests {
    private final class Runtime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var receive: ((String) -> String)?

        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() { isLoaded = false }
        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            .init(ok: true, status: 200, value: receive?(id))
        }
    }

    @Test(arguments: ["get", "notify", "time", "custom-get", "custom-notify"])
    func unregisteringDuringBroadcastDoesNotShiftRecipients(route: String) async throws {
        let bridge = EventBridge.shared
        let root = try TestGhostFixture.makeRoot("ourin-event-sessions")
        defer { try? FileManager.default.removeItem(at: root) }
        let ghosts = (0..<4).map { GhostManager(ghostURL: root.appendingPathComponent(String($0))) }
        let runtimes = ghosts.map { _ in Runtime() }
        var ids = (0..<3).map { bridge.register(runtime: runtimes[$0], ghostManager: ghosts[$0]) }
        defer {
            for runtime in runtimes { runtime.receive = nil }
            for id in ids { bridge.unregister(id) }
            for ghost in ghosts { _ = ghost.shutdown() }
        }
        var calls: [Int] = []
        for (i, runtime) in runtimes.enumerated() {
            runtime.receive = { _ in
                calls.append(i)
                guard calls.count == 1 else { return "" }
                // Dictionary iteration order is unspecified. Drop the sender
                // and one untouched recipient, then add a new registration.
                bridge.unregister(ids[i])
                bridge.unregister(ids[(i + 1) % 3])
                ids.append(bridge.register(runtime: runtimes[3], ghostManager: ghosts[3]))
                return #"\0\_qstale\e"#
            }
        }
        switch route {
        case "get": bridge.dispatch(.init(id: .OnKeyPress, params: [:]))
        case "notify": bridge.notify(.OnBoot)
        case "time": bridge.notify(.OnMinuteChange)
        case "custom-get": _ = bridge.requestCustom("OnFixture")
        default: bridge.notifyCustom("OnFixture")
        }
        await flushMainQueue()
        let first = try #require(calls.first)
        #expect(calls == [first, (first + 2) % 3])
        #expect(ghosts[first].getBalloonVM(for: 0).text.isEmpty)
    }
}
