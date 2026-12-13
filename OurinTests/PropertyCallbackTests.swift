import AppKit
import Testing
@testable import Ourin

@MainActor
@Suite(.serialized, .eventBridgeIsolated)
struct PropertyCallbackTests {
    private final class Runtime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var received: [(method: String, id: String, refs: [String], security: String?, status: String?)] = []

        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() { isLoaded = false }
        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            guard id.hasPrefix("OnProbe") else { return .init(ok: true, status: 204) }
            received.append((method, id, refs, headers["SecurityLevel"], headers["Status"]))
            if id == "OnProbeList" {
                return .init(ok: true, status: 200,
                             value: #"\![get,property,OnProbeLive,currentghost.balloon.scope(0).char_width,currentghost.balloon.path]"#)
            }
            return .init(ok: true, status: 204)
        }
    }

    private final class DeferredRuntime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .windowsDLL
        let deferredScriptTimeout: TimeInterval? = 10
        var isLoaded = true
        var resourceManager: ResourceManager?
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var history: [String] = []
        var calls: [String] { lock.lock(); defer { lock.unlock() }; return history }
        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() { isLoaded = false }
        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            let tick = id == "OnMinuteChange" && refs.first == "probe"
            guard id.hasPrefix("OnProbe") || id == "OnTranslate" || tick else { return .init(ok: true, status: 204) }
            lock.lock()
            history.append(id)
            lock.unlock()
            if tick { return .init(ok: true, status: 204) }
            #expect(!Thread.isMainThread)
            #expect(method == "GET" && timeout == 10)
            #expect(headers["SecurityLevel"] == "external" && headers["SecurityOrigin"] == "test")
            if ["OnProbeRaise", "OnProbeEmbed", "OnProbeSlow"].contains(id) {
                #expect(headers["Status"]?.split(separator: ",").contains("talking") == true)
            }
            switch id {
            case "OnProbeRaise":
                #expect(refs == ["one", "two"])
                #expect(release.wait(timeout: .now() + 3) == .success)
                return .init(ok: true, status: 200, value: #"\![embed,OnProbeInner,nested]"#)
            case "OnProbeEmbed":
                #expect(refs == ["one", "two"])
                #expect(release.wait(timeout: .now() + 3) == .success)
                return .init(ok: true, status: 200, value: #"\![embed,OnProbeInner,nested]"#)
            case "OnProbeInner":
                #expect(refs == ["nested"])
            case "OnProbeNumeric":
                return .init(ok: true, status: 200, value: "0")
            case "OnProbeFailed":
                return nil
            default: break
            }
            if id == "OnProbeSlow" {
                #expect(refs == ["", ""])
                #expect(release.wait(timeout: .now() + 3) == .success)
                return .init(ok: true, status: 200, value: #"\![get,property,OnProbeNext,unknown.key]"#)
            }
            if id == "OnTranslate" {
                if headers["Reference2"] == "OnProbeRaise" {
                    #expect(headers["Reference3"] == "one\u{1}two")
                } else {
                    #expect(headers["Reference2"] == "OnProbeSlow" && headers["Reference3"] == "\u{1}")
                }
                return .init(ok: true, status: 204)
            }
            return .init(ok: true, status: 204, value: "ignored")
        }
    }

    @Test(arguments: [false, true])
    func deferredCallbackResumesOnlyItsOwnPlayback(cancel: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gm = GhostManager(ghostURL: root)
        let runtime = DeferredRuntime()
        gm.shioriRuntime = runtime
        defer { _ = gm.shutdown() }
        gm.runTranslatedScript(#"\![get,property,OnProbeSlow,unknown.a,unknown.b]\![get,property,OnProbeTail,unknown.c]"#,
                               security: .external(origin: "test"))
        try await waitUntil { runtime.calls == ["OnProbeSlow"] }
        gm.processNextUnit()
        #expect(gm.waitingForScriptReply && gm.isPlaying)
        #expect(runtime.calls == ["OnProbeSlow"])
        if cancel { gm.cancelPlaybackForBalloonBreak() }
        runtime.release.signal()
        if cancel {
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(runtime.calls == ["OnProbeSlow"])
        } else {
            try await waitUntil { !gm.hasPendingScriptPlayback }
            #expect(runtime.calls == ["OnProbeSlow", "OnTranslate", "OnProbeTail", "OnProbeNext"])
        }
        #expect(!gm.waitingForScriptReply && !gm.hasPendingScriptPlayback)
    }

    @Test(arguments: ["resume", "replace", "cancel"])
    func deferredRaiseRunsItsTranslatedAnswerBeforeTheOriginalTail(action: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gm = GhostManager(ghostURL: root)
        let runtime = DeferredRuntime()
        gm.shioriRuntime = runtime
        defer { _ = gm.shutdown() }
        let security = ShioriSecurityContext.external(origin: "test")
        gm.runTranslatedScript(#"\![raise,OnProbeRaise,one,two]\![embed,OnProbeTail]"#, security: security)
        try await waitUntil { runtime.calls == ["OnProbeRaise"] }
        #expect(gm.waitingForScriptReply && gm.isPlaying)
        gm.processNextUnit()
        #expect(runtime.calls == ["OnProbeRaise"])
        if action == "cancel" { gm.cancelPlaybackForBalloonBreak() }
        if action == "replace" { gm.runTranslatedScript(#"\![embed,OnProbeReplacement]"#, security: security) }
        runtime.release.signal()
        try await waitUntil { !gm.hasPendingScriptPlayback }
        if action == "resume" {
            #expect(runtime.calls == ["OnProbeRaise", "OnTranslate", "OnProbeInner", "OnProbeTail"])
        } else {
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(runtime.calls == (action == "replace" ? ["OnProbeRaise", "OnProbeReplacement"] : ["OnProbeRaise"]))
        }
        #expect(!gm.waitingForScriptReply && !gm.hasPendingScriptPlayback)
    }

    @Test(arguments: ["embed", "embedrestart", "cancel", "replace", "shutdown"])
    func deferredEmbedKeepsOrderAndIgnoresObsoleteReplies(action: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gm = GhostManager(ghostURL: root)
        let runtime = DeferredRuntime()
        gm.shioriRuntime = runtime
        let token = EventBridge.shared.register(runtime: runtime, ghostManager: gm)
        defer { EventBridge.shared.unregister(token); _ = gm.shutdown() }
        let security = ShioriSecurityContext.external(origin: "test")
        let command = action == "embedrestart" ? "embedrestart" : "embed"
        gm.runTranslatedScript("\\![\(command),OnProbeEmbed,one,two]\\![embed,OnProbeTail]", security: security)
        try await waitUntil { runtime.calls == ["OnProbeEmbed"] }
        gm.processNextUnit()
        EventBridge.shared.notify(.OnMinuteChange, params: ["Reference0": "probe"])
        #expect(gm.waitingForScriptReply && gm.isPlaying)
        #expect(runtime.calls == ["OnProbeEmbed"])
        switch action {
        case "cancel": gm.cancelPlaybackForBalloonBreak()
        case "replace": gm.runTranslatedScript(#"\![embed,OnProbeReplacement]"#, security: security)
        case "shutdown": _ = gm.shutdown()
        default:
            gm.runTranslatedNotifyScript(#"\![embed,OnProbeAppended]"#, security: security)
        }
        runtime.release.signal()
        try await waitUntil { !gm.hasPendingScriptPlayback }
        if action == "embed" || action == "embedrestart" {
            let tail = action == "embed" ? ["OnProbeTail"] : []
            #expect(runtime.calls == ["OnProbeEmbed", "OnProbeInner"] + tail + ["OnProbeAppended"])
            EventBridge.shared.notify(.OnMinuteChange, params: ["Reference0": "probe"])
            #expect(runtime.calls.last == "OnMinuteChange")
        } else {
            try await Task.sleep(nanoseconds: 100_000_000)
            let replacement = action == "replace" ? ["OnProbeReplacement"] : []
            #expect(runtime.calls == ["OnProbeEmbed"] + replacement)
        }
        #expect(!gm.waitingForScriptReply && !gm.hasPendingScriptPlayback)
    }

    @Test func deferredEmbedRestartPreservesTailForNumericEmptyAndFailedReplies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gm = GhostManager(ghostURL: root)
        let runtime = DeferredRuntime()
        gm.shioriRuntime = runtime
        defer { _ = gm.shutdown() }
        gm.runTranslatedScript(
            #"\![embedrestart,OnProbeNumeric]\![embedrestart,OnProbeEmpty]\![embedrestart,OnProbeFailed]\![embed,OnProbeTail]"#,
            security: .external(origin: "test"))
        try await waitUntil { !gm.hasPendingScriptPlayback }
        #expect(runtime.calls == ["OnProbeNumeric", "OnProbeEmpty", "OnProbeFailed", "OnProbeTail"])
        #expect(!gm.waitingForScriptReply && !gm.isPlaying)
    }

    @Test func timerAndEmbeddedEventsReadTheCurrentReceivingGhostStatus() async throws {
        let gm = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let runtime = Runtime()
        gm.shioriRuntime = runtime
        defer { _ = gm.shutdown() }
        gm.scheduleLocalEventTimer(intervalMs: 20, repeatSpec: "1", event: "OnProbeTimer", references: [],
                                   notifyOnly: false, security: .external(origin: "test"))
        // A timer must see the state at delivery, not the state at scheduling.
        gm.isPlaying = true
        gm.timeCriticalActive = true
        try await waitUntil { runtime.received.count == 1 }
        #expect(runtime.received.first?.status == "talking,timecritical")
        #expect(runtime.received.first?.security == "external")
        gm.isPlaying = false
        gm.timeCriticalActive = false
        gm.passiveModeActive = true
        #expect(!gm.executeEmbeddedEvent(event: "OnProbeEmbed", references: []))
        #expect(runtime.received.last?.status == "passive")
        gm.passiveModeActive = false
        gm.dispatchLocalEvent(event: "OnProbeNotify", references: [], notifyOnly: true)
        #expect(runtime.received.last?.method == "NOTIFY")
        #expect(runtime.received.last?.status == nil)
        #expect(runtime.received.map(\.id) == ["OnProbeTimer", "OnProbeEmbed", "OnProbeNotify"])
    }

    @Test func namedListsPreserveCaseAndDots() {
        let properties = PropertyManager()
        properties.register("balloonlist", provider: BalloonPropertyProvider(mode: .balloonlist,
            balloons: [Balloon(name: "Case.Name+", path: "/balloons/abc/")]))
        properties.register("ghostlist", provider: GhostPropertyProvider(mode: .ghostlist,
            ghosts: [Ghost(name: "Test.Ghost", path: "/ghosts/test/")], activeIndices: [0]))
        #expect(properties.get("BALLOONLIST(Case.Name+).Name") == "Case.Name+")
        #expect(properties.get("balloonlist(abc).name") == "Case.Name+")
        #expect(properties.get("balloonlist(unknown).name") == nil)
        #expect(properties.get("ghostlist(Test.Ghost).name") == "Test.Ghost")
    }

    @Test func callbacksKeepSlotsAndDoNotRepeatEmptyResponses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let balloon = root.appendingPathComponent("balloon/TestID")
        try FileManager.default.createDirectory(at: balloon, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "charset,UTF-8\nname,Case.Name+\nfont.height,14\n".write(
            to: balloon.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        let gm = GhostManager(ghostURL: root)
        let runtime = Runtime()
        gm.shioriRuntime = runtime
        let token = EventBridge.shared.register(runtime: runtime, ghostManager: gm)
        defer { EventBridge.shared.unregister(token); _ = gm.shutdown() }
        try #require(gm.activateBalloonDirectory(balloon))
        gm.runTranslatedScript(#"\![get,property,OnProbeList,"balloonlist(Case.Name+).name",unknown.missing,"balloonlist(Case.Name+).name"]"#,
                               security: .external(origin: "test"))
        let deadline = Date().addingTimeInterval(5)
        while (runtime.received.count < 2 || gm.isPlaying), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(runtime.received.map { $0.id } == ["OnProbeList", "OnProbeLive"])
        #expect(runtime.received.allSatisfy { $0.method == "GET" && $0.security == "external" })
        #expect(runtime.received.first?.refs == ["Case.Name+", "", "Case.Name+"])
        #expect(runtime.received.last?.refs == ["7", balloon.path + "/"])
    }

    @Test func coordinatesAndShellBelongToRequestingGhost() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let shell = root.appendingPathComponent("shell/master")
        try FileManager.default.createDirectory(at: shell, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "charset,UTF-8\nname,Blue.Shell\nhomeurl,https://example.invalid/shell/\n".write(
            to: shell.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        let gm = GhostManager(ghostURL: root)
        let other = GhostManager(ghostURL: root.appendingPathComponent("other"))
        defer { _ = gm.shutdown(); _ = other.shutdown() }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 120, height: 120),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        gm.characterWindows[0] = window
        let properties = PropertyManager()
        properties.bindCurrentGhostRuntime(other)
        let keys = ["currentghost.scope(0).x", "currentghost.scope(0).y", "currentghost.scope(0).rect",
                    "currentghost.shelllist(master).name", "currentghost.shelllist(Blue.Shell).path",
                    "currentghost.shelllist.current.name", "currentghost.shelllist.current.homeurl"]
        let height = NSScreen.screens.first?.frame.height ?? window.frame.maxY
        let rect = GhostManager.propertyRectValue(frame: window.frame, primaryScreenHeight: height)
        let shellPath = try #require(UkagakaModuleABI.physicalPath(for: shell))
        #expect(properties.references(for: keys, from: gm) ==
                ["160", String(Int(height - 100)), rect, "Blue.Shell", shellPath + "/", "Blue.Shell",
                 "https://example.invalid/shell/"])
    }
}
