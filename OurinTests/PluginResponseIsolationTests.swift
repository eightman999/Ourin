import Foundation
import Testing
@testable import Ourin

@MainActor
@Suite(.serialized, .eventBridgeIsolated)
struct PluginResponseIsolationTests {
    private final class Runtime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var calls: [[String]] = []
        let reply: String?

        init(reply: String?) { self.reply = reply }

        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() { isLoaded = false }
        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            guard id == "OnPrivatePluginEvent" else { return .init(ok: true, status: 204) }
            calls.append([method] + refs)
            return .init(ok: true, status: reply == nil ? 204 : 200, value: reply)
        }
    }

    @Test(arguments: ["explicit-204", "caller-empty", "primary-204", "explicit-script", "missing"])
    func responseNeverRetriesOnThePrimaryGhost(_ scenario: String) async throws {
        let root = try TestGhostFixture.makeRoot("ourin-plugin-response")
        let savedBase = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer {
            OurinPaths.testBaseOverride = savedBase
            try? FileManager.default.removeItem(at: root)
        }
        let primary = GhostManager(ghostURL: root.appendingPathComponent("primary"))
        let other = GhostManager(ghostURL: root.appendingPathComponent("other"))
        let first = Runtime(reply: scenario == "primary-204" ? nil : "unexpected")
        let second = Runtime(reply: scenario == "caller-empty" ? "" :
                              (scenario == "explicit-script" ? #"\q[answer,OnPick]"# : nil))
        primary.shioriRuntime = first
        other.shioriRuntime = second
        let bridge = EventBridge.shared
        let a = bridge.register(runtime: first, ghostManager: primary)
        let b = bridge.register(runtime: second, ghostManager: other)
        let dispatcher = PluginEventDispatcher(registry: PluginRegistry())
        defer {
            dispatcher.stop()
            bridge.unregister(b)
            bridge.unregister(a)
            _ = other.shutdown()
            _ = primary.shutdown()
        }

        // Simulate the old host callback without changing the application's primary manager.
        var retries = 0
        dispatcher.onEmitEvent = { event, refs, _ in
            retries += 1
            return bridge.dispatchPluginResponseEvent(event, params: refs, caller: primary)
        }
        dispatcher.onScript = { _, _ in retries += 1 }
        let target: String? = switch scenario {
        case "explicit-204", "explicit-script": "other"
        case "missing": "no-such-ghost"
        default: nil
        }
        let caller = scenario == "caller-empty" ? other : primary
        let response = PluginResponse(statusCode: 200, statusMessage: "OK",
                                      script: #"\q[fallback,OnPick]"#, scriptOption: "notranslate",
                                      target: target,
                                      otherHeaders: ["Event": "OnPrivatePluginEvent", "Reference0": "private"])
        var action = try #require(OurinPluginEventBridge.transportAction(from: response, notifyOnly: false))
        action.originPluginID = "source-plugin"
        dispatcher.deliverResponse(action, callerGhost: caller)
        // EventBridge queues playback on the main queue after synchronous SHIORI delivery.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(retries == 0)
        let oneCall = [["GET", "private"]]
        let isPrimary = scenario == "primary-204"
        #expect(first.calls == (isPrimary ? oneCall : []))
        #expect(second.calls == (isPrimary || scenario == "missing" ? [] : oneCall))
        let receiver = isPrimary ? primary : other
        let unrelated = isPrimary ? other : primary
        #expect(unrelated.choiceSourceScript.isEmpty)
        if scenario == "missing" {
            #expect(receiver.choiceSourceScript.isEmpty)
            return
        }
        let title = scenario == "explicit-script" ? "answer" : "fallback"
        let limit = Date().addingTimeInterval(2)
        while receiver.pendingChoices.isEmpty && Date() < limit {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(receiver.pendingChoices.map(\.title) == [title])
        #expect(receiver.pendingChoices.map(\.originPluginID) == ["source-plugin"])
        receiver.cancelInlineChoices()
    }
}
