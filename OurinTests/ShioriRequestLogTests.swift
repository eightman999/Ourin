import Foundation
import Testing
@testable import Ourin

struct ShioriRequestLogTests {
    private final class Recorder: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var requests: [[String]] = []
        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() {}
        func request(method: String, id: String, headers: [String:String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            requests.append(refs)
            return .init(ok: true, status: 204)
        }
    }

    @Test
    func largeScriptOmittedFromDiagnosticsStillReachesAllDispatchPaths() {
        let script = String(repeating: #"\i[56]"#, count: 200_000) + "末尾"
        let params = ["Reference0": script, "Reference2": "next"]
        let log = ShioriDispatcher.requestLog(method: "GET", id: "OnExample", params: params)
        #expect(log.contains("OnExample"))
        #expect(log.contains("omitted 2 fields"))
        #expect(log.utf8.count < 512)
        #expect(!log.contains("末尾"))

        let runtime = Recorder()
        let dispatcher = ShioriDispatcher()
        dispatcher.useRuntime(runtime)
        _ = dispatcher.sendGet(id: .OnSecondChange, params: params)
        _ = dispatcher.sendGetCustom(eventName: "OnExample", params: params)
        dispatcher.sendNotify(id: .OnSecondChange, params: params, ignoreResponseScript: true)
        dispatcher.sendNotifyCustom(eventName: "OnExample", params: params, ignoreResponseScript: true)
        #expect(runtime.requests.count == 4)
        for refs in runtime.requests {
            #expect(refs == [script, "", "next"])
        }
    }

    @Test
    func previewBudgetCombinesFieldsAndUsesUTF8Bytes() {
        let value = String(repeating: "字", count: 800)
        let params = ["Reference0": value, "Reference1": value]
        let log = ShioriDispatcher.requestLog(method: "NOTIFY", id: "OnExample", params: params)
        #expect(log.contains("omitted"))
        #expect(!log.contains(value))
    }

    @Test
    func shortRequestKeepsNumericReferenceOrderAndMetadata() {
        let log = ShioriDispatcher.requestLog(method: "GET", id: "OnExample", params: [
            "Reference10": "ten", "Reference2": "two", "Status": "talking"
        ])
        #expect(log.contains("Reference2: two\r\nReference10: ten\r\nStatus: talking"))
    }
}
