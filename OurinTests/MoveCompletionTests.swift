import AppKit
import Testing
@testable import Ourin

@MainActor
@Suite(.serialized, .eventBridgeIsolated)
struct MoveCompletionTests {
    private final class Runtime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var received: [(method: String, id: String, refs: [String], security: String?)] = []
        var reply = ""
        var cancelOnOverlap = false
        var overlap: [String] = []
        var overlapSecurity: String?
        var positionEvent: ((String) -> String)?
        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() { isLoaded = false }
        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            if let positionEvent, id == "OnOffscreen" || id == "OnOverlap" {
                return .init(ok: true, status: 200, value: positionEvent(id))
            }
            if cancelOnOverlap, id == "OnOverlap", refs.first == "0-1" {
                overlap = refs
                overlapSecurity = headers["SecurityLevel"]
                return .init(ok: true, status: 200, value: "\\![moveasync,cancel,0]")
            }
            guard id == "OnMoveComplete" || id == "OnArrived" else { return .init(ok: true, status: 204) }
            received.append((method, id, refs, headers["SecurityLevel"]))
            return .init(ok: true, status: 200, value: reply)
        }
    }

    private func manager() -> GhostManager {
        let gm = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        gm.characterWindows[0] = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 120, height: 120),
                                          styleMask: .borderless, backing: .buffered, defer: false)
        gm.characterWindows[0]?.isReleasedWhenClosed = false
        return gm
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(condition())
    }

    @Test func synchronousMoveWaitsForNotificationBeforeContinuing() async throws {
        let gm = manager()
        let runtime = Runtime()
        let token = EventBridge.shared.register(runtime: runtime, ghostManager: gm)
        defer { EventBridge.shared.unregister(token); _ = gm.shutdown() }
        runtime.reply = "\\_qignored"
        gm.runTranslatedScript("\\_q\\![move,--base=me,--X=40,--time=120,--ease=inout,--event=one]done")
        try await wait { !runtime.received.isEmpty && !gm.isPlaying }
        let call = try #require(runtime.received.first)
        #expect(runtime.received.count == 1)
        #expect(call.method == "NOTIFY")
        #expect(call.id == "OnMoveComplete")
        let y = Int((NSScreen.screens.first?.frame.maxY ?? 0) - 220)
        #expect(Array(call.refs.prefix(7)) == ["one", "0", "complete", "140", String(y), "0", "0"])
        #expect((Int(call.refs.last ?? "") ?? 0) >= 110)
        #expect(gm.getBalloonVM(for: 0).text == "done")
    }

    @Test func replacementCancelsOnlyPreviousMoveAndDeliversAsyncResponse() async throws {
        let gm = manager()
        let runtime = Runtime()
        let token = EventBridge.shared.register(runtime: runtime, ghostManager: gm)
        defer { EventBridge.shared.unregister(token); _ = gm.shutdown() }
        gm.executeMoveCommand(args: ["--base=me", "--X=250", "--Y=-30", "--time=700", "--event=old"], async: true)
        gm.executeMoveCommand(args: ["--base=me", "--X=20", "--time=150", "--event=new"], async: false)
        try await wait { runtime.received.count >= 2 }
        #expect(runtime.received.count == 2)
        #expect(runtime.received[0].method == "GET")
        #expect(Array(runtime.received[0].refs.prefix(3)) == ["old", "0", "canceled"])
        #expect(Array(runtime.received[0].refs.dropFirst(5).prefix(2)) == ["250", "-30"])
        #expect(runtime.received[1].method == "NOTIFY")
        #expect(Array(runtime.received[1].refs.prefix(3)) == ["new", "0", "complete"])

        runtime.reply = "\\_qarrived"
        gm.executeMoveCommand(args: ["--X=0", "--base=me", "--async=OnArrived"], async: true,
                              security: .external(origin: "test"))
        try await wait { runtime.received.count >= 3 && gm.getBalloonVM(for: 0).text.contains("arrived") }
        let custom = try #require(runtime.received.last)
        #expect(custom.method == "GET")
        #expect(custom.id == "OnArrived")
        #expect(custom.refs.first == "OnArrived")
        #expect(custom.security == "external")
    }

    @Test func missingScopeAndDiscardedMoves() async throws {
        let gm = manager()
        let runtime = Runtime()
        let token = EventBridge.shared.register(runtime: runtime, ghostManager: gm)
        defer { EventBridge.shared.unregister(token); _ = gm.shutdown() }
        gm.executeMoveCommand(args: ["--scope=17", "--event=absent"], async: false)
        let call = try #require(runtime.received.first)
        #expect(Array(call.refs.prefix(7)) == ["absent", "17", "canceled", "", "", "", ""])
        gm.executeMoveCommand(args: ["--base=me", "--x=12"], async: false)
        gm.executeMoveCommand(args: ["--base=me", "--x=7", "--time=500", "--event=discard"], async: true)
        gm.discardWindowMoves()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(gm.windowMoves.isEmpty)
        #expect(runtime.received.count == 1)
    }

    @Test func forceOnlyWhileMovingAndRepeatedOptions() throws {
        let gm = manager()
        defer { _ = gm.shutdown() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "ghost.nomikire")
        defaults.set(true, forKey: "ghost.nokasanari")
        gm.stickyWindowRelationships[0] = [1]
        gm.stickyWindowOffsets[0] = [1: .zero]
        gm.executeMoveCommand(args: ["--base=me", "--x=50", "--time=800", "--event=follow"], async: true)
        #expect(gm.movingScopeIDs == [0: "follow", 1: "follow"])
        #expect(!gm.allowsOverlapEvent(.OnOverlap, defaults: defaults))
        gm.executeMoveCommand(args: ["--base=me", "--x=50", "--time=800", "--event=solo",
                                    "--option=ignore-sticky-window", "--option=force-overlap-events"], async: true)
        #expect(gm.movingScopeIDs == [0: "solo"])
        for event in [EventID.OnOverlap, .OnOffscreen, .OnOtherOverlap, .OnOtherOffscreen] {
            #expect(gm.allowsOverlapEvent(event, defaults: defaults))
        }
        gm.cancelMoveWindowAsync(scope: 0)
        #expect(!gm.allowsOverlapEvent(.OnOtherOffscreen, defaults: defaults))
    }

    @Test func movingReferencesIncludePreviousParticipantsAndRedactOtherIDs() {
        let refs = GhostManager.overlapReferences(current: "A-B/0-C/1", previous: "C/1-D/2", pairs: true,
                                                  moving: [("A-B/0", "m"), ("C/1", ""), ("D/2", ""), ("E/0", "hidden")])
        #expect(refs["Reference2"] == "A-B/0\u{1}C/1\u{1}D/2")
        #expect(refs["Reference3"] == "m\u{1}\u{1}")
        let left = GhostManager.overlapReferences(current: "", previous: "10", pairs: false,
                                                  moving: [("1", "wrong"), ("10", "right")])
        #expect(left["Reference2"] == "10")
        #expect(left["Reference3"] == "right")
    }

    @Test func overlapRatioPrecedenceAndCenteredExpansion() {
        let gm = manager()
        defer { _ = gm.shutdown() }
        #expect(gm.overlapRatio(scope: 0) == 80)
        gm.ghostConfig = GhostConfiguration.parse(from: ["name": "test", "seriko.overlap.ratio": "90",
                                                         "sakura.seriko.overlap.ratio": "100"])
        #expect(gm.overlapRatio(scope: 0) == 100)
        #expect(gm.overlapRatio(scope: 1) == 90)
        gm.shellOverlapRatios = GhostConfiguration.overlapRatios(from: [
            "seriko.overlap.ratio": "60", "kero.seriko.overlap.ratio": "10", "char2.seriko.overlap.ratio": "200",
            "char3.seriko.overlap.ratio": "201", "char4.seriko.overlap.ratio": "80.5", "char5.seriko.overlap.ratio": "9"
        ])
        #expect((0...5).map { gm.overlapRatio(scope: $0) } == [60, 10, 200, 60, 60, 60])
        let rect = CGRect(x: 50, y: 100, width: 100, height: 200)
        #expect(gm.overlapFrame(scope: 2, windowFrame: rect) == CGRect(x: 0, y: 0, width: 200, height: 400))
    }

    @Test func opaqueBoundsUseAlphaAndKeepTheTopLeftOrigin() throws {
        let gm = manager()
        defer { _ = gm.shutdown() }
        let bitmap = try #require(CGContext(data: nil, width: 160, height: 120,
                                            bitsPerComponent: 8, bytesPerRow: 160 * 4,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.clear(CGRect(x: 0, y: 0, width: 160, height: 120))
        bitmap.setFillColor(CGColor(gray: 0, alpha: 1))
        bitmap.fill(CGRect(x: 20, y: 10, width: 80, height: 60))
        let image = NSImage(cgImage: try #require(bitmap.makeImage()), size: NSSize(width: 160, height: 120))
        let expected = CGRect(x: 20, y: 50, width: 80, height: 60)
        #expect(gm.opaqueBounds(image) == expected)
        #expect(gm.overlapImageBounds.object(forKey: image)?.rectValue == expected)
    }

    @Test func overlapReplyInterruptsSynchronousPlaybackAndCancelsMove() async throws {
        let gm = manager()
        let runtime = Runtime()
        runtime.cancelOnOverlap = true
        let token = EventBridge.shared.register(runtime: runtime, ghostManager: gm)
        defer { EventBridge.shared.unregister(token); _ = gm.shutdown() }
        gm.characterWindows[1] = NSWindow(contentRect: CGRect(x: 230, y: 100, width: 120, height: 120),
                                          styleMask: .borderless, backing: .buffered, defer: false)
        for window in gm.characterWindows.values {
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = true
            window.alphaValue = 0
            window.orderFront(nil)
        }
        _ = gm.overlapTransitionEvents()
        gm.runTranslatedScript("\\_q\\![move,--base=me,--X=160,--time=2000,--event=walk,--option=force-overlap-events]skipped",
                               security: .external(origin: "test"))
        try await wait { !runtime.received.isEmpty && !gm.isPlaying }
        #expect(runtime.overlap == ["0-1", "", "0", "walk"])
        let result = try #require(runtime.received.first)
        #expect(runtime.overlapSecurity == "external")
        #expect(result.security == "external")
        #expect(result.method == "NOTIFY")
        #expect(Array(result.refs.prefix(3)) == ["walk", "0", "canceled"])
        #expect((Int(result.refs[5]) ?? 0) > 0)
        #expect(!gm.getBalloonVM(for: 0).text.contains("skipped"))
    }

    @Test func invalidMovesDoNotReplaceOrBlockPlayback() async throws {
        let gm = manager()
        defer { _ = gm.shutdown() }
        gm.executeMoveCommand(args: ["--base=me", "--X=20", "--time=5000"], async: true)
        let id = try #require(gm.windowMoves[0]?.id)
        for args in [["--X=\(Int.max)"], ["--Y=\(Int.min)"], ["--X=1", "--time=\(Int.max)"],
                     ["--X=NaN", "--Y=1"], ["--Y=Inf", "--X=10"], ["--time=-1"], ["--time=3600001"],
                     ["--base=me", "--X=8388608"], ["--scope=9223372036854775808"], ["cancel", "NaN"],
                     ["1", "2", "\(Int.max)"], ["\(Int.min)", "fix"]] {
            gm.executeMoveCommand(args: args, async: false)
            #expect(gm.windowMoves[0]?.id == id)
            #expect(gm.playbackQueue.isEmpty)
        }
        gm.moveWindowAsync(scope: 0, x: Int.max, y: 1, time: 100, method: "linear")
        #expect(gm.windowMoves[0]?.id == id)
        gm.cancelMoveWindowAsync(scope: 0)
        gm.runTranslatedScript("\\_q\\![move,--X=10,--time=\(Int.max)]done")
        try await wait { !gm.isPlaying && gm.getBalloonVM(for: 0).text == "done" }
        #expect(gm.windowMoves.isEmpty)
        #expect(!WindowMoveLimits.isValid(CGPoint(x: CGFloat.nan, y: 0)))
        #expect(!WindowMoveLimits.isValid(CGPoint(x: 0, y: CGFloat.infinity)))
    }

    @Test func unregisterDuringOverlapSkipsStaleDeliveryAndKeepsOtherGhost() async throws {
        let departing = manager(), remaining = manager()
        let bridge = EventBridge.shared
        let first = Runtime(), second = Runtime()
        let a = bridge.register(runtime: first, ghostManager: departing)
        let b = bridge.register(runtime: second, ghostManager: remaining)
        defer {
            bridge.unregister(a)
            bridge.unregister(b)
            _ = departing.shutdown()
            _ = remaining.shutdown()
        }
        var departedEvents: [String] = []
        var otherEvents: [String] = []
        first.positionEvent = { id in
            departedEvents.append(id)
            bridge.unregister(a)
            return "\\_qstale"
        }
        second.positionEvent = { id in otherEvents.append(id); return "" }
        for gm in [departing, remaining] {
            // Respect the user's settings and opt these test moves into both events.
            gm.executeMoveCommand(args: ["--base=me", "--X=10", "--time=2000", "--option=force-overlap-events"], async: true)
            // Both hidden windows have left the screen and overlap sets.
            gm.lastOffscreenRef0 = "0"
            gm.lastOverlapRef0 = "0-1"
        }
        try await wait {
            bridge.checkMovingWindows()
            return !departedEvents.isEmpty
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(departedEvents == ["OnOffscreen"])
        #expect(otherEvents == ["OnOffscreen", "OnOverlap"])
        #expect(departing.getBalloonVM(for: 0).text.isEmpty)
    }

    @Test func easing() {
        #expect(GhostManager.moveAnimationProgress(0.25, method: "linear") == 0.25)
        #expect(GhostManager.moveAnimationProgress(0.25, method: "in") < 0.25)
        #expect(GhostManager.moveAnimationProgress(0.25, method: "out") > 0.25)
        #expect(GhostManager.moveAnimationProgress(0.25, method: "inout") < 0.25)
        #expect(GhostManager.moveAnimationProgress(0.75, method: "inout") > 0.75)
    }
}

extension SSTPDispatcherTests {
    @Test func executeMoveAsyncRejectsUnsafeNumbersBeforeDispatch() {
        let spy = SpySstpDispatcherHost()
        for args in [["--X=\(Int.max)"], ["--Y=\(Int.min)"], ["--X=1", "--time=\(Int.max)"],
                     ["--X=NaN"], ["--Y=inf"], ["--time=-1"], ["--time=3600001"],
                     ["1", "2", "\(Int.max)"], ["0", "\(Int.max)", "2", "10", "linear"],
                     ["0", "1", "2", "\(Int.max)", "linear"]] {
            var headers = ["Command": "MoveAsync"]
            for (index, arg) in args.enumerated() { headers["Reference\(index)"] = arg }
            let request = SSTPRequest(method: "EXECUTE", version: "SSTP/1.4", headers: headers)
            let result = SSTPDispatcher.dispatch(request: request, host: spy, bridge: bridge)
            #expect(result.contains("400 Bad Request"))
        }
        #expect(spy.effects.isEmpty)
    }

    @Test func executeMoveAsyncOptionsAndRemoteRestriction() {
        let spy = SpySstpDispatcherHost()
        let args = ["--base=me", "--X=20", "--event=OnArrived", "--time=500", "--ease=out"]
        var headers = ["Command": "MoveAsync"]
        for (index, arg) in args.enumerated() { headers["Reference\(index)"] = arg }
        let request = SSTPRequest(method: "EXECUTE", version: "SSTP/1.4", headers: headers)
        let result = SSTPDispatcher.dispatch(request: request, host: spy, bridge: bridge)
        #expect(result.contains("200 OK"))
        #expect(spy.effects.first?.kind == .moveAsyncCommand(args: args))
        let rejected = SSTPDispatcher.dispatchExternal(request: request, host: spy, bridge: bridge)
        #expect(rejected.contains("420"))
        #expect(spy.effects.count == 1)
    }
}
