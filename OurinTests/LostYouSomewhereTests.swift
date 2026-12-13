import AppKit
import CryptoKit
import Testing
@testable import Ourin

enum LostYouSomewhereFixture {
    static func archive() throws -> URL {
        try archive("OURIN_DUAL_BALLOON_NAR", sha256: "9aaca3c6fa56a1939882bf91339791caa376bb0155fedee6daab24493c0bc28e")
    }

    static func archive(_ key: String, sha256: String) throws -> URL {
        let url = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment[key]))
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        try #require(digest == sha256)
        return url
    }
}

/// Local, opt-in integration with the author's unmodified standalone NAR.
/// The fixture, including both balloons, is never copied into the project.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_DUAL_BALLOON_NAR"] != nil))
@MainActor
struct LostYouSomewhereTests {
    // Direct local event test on a disposable profile. The story normally
    // exposes this menu later. No save edits and no flags are forced here.
    @Test func lightsoutInlineEventsInTheBalloon() async throws {
        let archive = try LostYouSomewhereFixture.archive()
        let root = try TestGhostFixture.makeRoot("ourin-lys-lights")
        try await exerciseLightsout(archive: archive, root: root, engine: .satori)
    }

    fileprivate func exerciseLightsout(archive: URL, root: URL, engine: ShioriRuntimeKind) async throws {
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: root)
        }
        let result = try NarInstaller().installWithResult(fromNar: archive)
        let suite = "Ourin.LostYouSomewhere.Lights.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = GhostManager(ghostURL: result.target)
        manager.sessionDefaults = defaults
        manager.balloonSelectionDefaults = defaults
        manager.usageStore = RateOfUseStore(defaults: defaults)
        defer { _ = manager.shutdown() }
        var boot: GhostBootResult?
        manager.start { _, result in boot = result }
        func renderedDigest() throws -> SHA256.Digest {
            let window = try #require(manager.balloonWindows[0])
            let view = try #require(window.contentView)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let image = try #require(bitmap.representation(using: .png, properties: [:]))
            return SHA256.hash(data: image)
        }
        func settle(_ label: String) async throws {
            let since = Date()
            let timeout: TimeInterval = engine == .windowsDLL && boot == nil ? 75 : 20
            while Date().timeIntervalSince(since) < timeout {
                try await Task.sleep(nanoseconds: 100_000_000)
                if boot != nil, !manager.hasPendingScriptPlayback, Date().timeIntervalSince(since) >= 0.7 { break }
            }
            print("LYS lights \(label): \(manager.pendingChoices.count) choices, \(manager.inlineChoiceIndices.count) inline")
            try #require(boot?.succeeded == true && !manager.hasPendingScriptPlayback)
            for window in manager.balloonWindows.values where window.isVisible {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
        }
        func pick(_ command: String, argument: String? = nil, x: CGFloat, y: CGFloat) async throws {
            let index = try #require(manager.pendingChoices.firstIndex { choice in
                guard case .event("OnLightsoutCall", let refs) = choice.action,
                      refs.first == "lightsout." + command else { return false }
                return argument == nil || refs.dropFirst().first == argument
            }, "Missing lightsout.\(command)")
            try #require(manager.inlineChoiceIndices.contains(index))
            let window = try #require(manager.balloonWindows[0])
            let view = try #require(window.contentView)
            try #require(window.isVisible && !window.ignoresMouseEvents)
            try #require(manager.getBalloonVM(for: 0).anchors.contains { $0.choiceIndex == index && $0.range.length > 0 })
            // The pinned NAR's normal balloon is 328 x 179 points. Test actual
            // positions in it, independently of the script's choice numbers.
            let point = CGPoint(x: x * window.frame.width / 328, y: (179 - y) * window.frame.height / 179)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 4600 + index, clickCount: 1, pressure: 1))
                try #require(event.window === window)
                if type == .leftMouseDown && !window.isKeyWindow {
                    try #require(view.acceptsFirstMouse(for: event))
                }
                window.sendEvent(event)
                try await Task.sleep(nanoseconds: 40_000_000)
            }
            try await settle(command)
        }
        try await settle("boot")
        try #require(manager.shioriRuntime?.kind == engine)
        try #require(manager.shioriRuntime?.isLoaded == true)
        let offset = manager.shellBalloonSettings["kero.balloon.offsety"]
        #expect(offset == "249")
        if engine == .windowsDLL {
            try #require(manager.shioriRuntime?.deferredScriptTimeout != nil)
        }
        manager.dispatchLocalEvent(event: "OnLightsoutStart", references: [], notifyOnly: false)
        try await settle("menu")
        try #require(manager.pendingChoices.count == 4)
        let menu = try renderedDigest()
        try await pick("initializeQuestionData", argument: "0", x: 54, y: 30)
        try #require(manager.pendingChoices.count == 11)
        try await pick("selectQuestionData", argument: "1", x: 170, y: 41)
        try #require(manager.pendingChoices.contains { choice in
            guard case .event("OnLightsoutCall", let refs) = choice.action else { return false }
            return refs == ["lightsout.selectQuestionData", "0"]
        })
        try await pick("startPlayerAnswer", x: 55, y: 146)
        try #require(manager.pendingChoices.count == 10)
        let board = try renderedDigest()
        try await pick("selectcell", argument: "1", x: 43, y: 39)
        try #require(manager.pendingChoices.count == 12)
        #expect(try renderedDigest() != board)
        try await pick("restart", x: 127, y: 146)
        try #require(manager.pendingChoices.count == 10)
        #expect(try renderedDigest() == board)
        try await pick("redisplayFirstMenu", x: 231, y: 146)
        #expect(manager.pendingChoices.count == 4)
        #expect(try renderedDigest() == menu)
        try await verifyItemPreview(in: manager)
        #expect(manager.shioriRuntime?.isLoaded == true)
    }

    /// Feed an inline choice to the distributed OnChoiceHover/OnExtramodeSearchItem
    /// handlers. This tests the preview separately from unlocking the walk.
    private func verifyItemPreview(in manager: GhostManager) async throws {
        let label = "Item"
        let preview = "詳細不明なアイテム"
        manager.runScript(#"\0\_q\q[Item,OnExtramodeSearchItem,0,987]\_q\e"#)
        let primary = manager.getBalloonVM(for: 0)
        let detail = manager.getBalloonVM(for: 1)
        try await waitUntil { !manager.hasPendingScriptPlayback && primary.text == label }
        let item = try #require(primary.anchors.first { $0.choiceIndex == 0 })
        try #require(!detail.text.contains(preview))
        manager.onBalloonAnchorHover(item, fromScope: 0, hovering: true)
        try await waitUntil { detail.text.contains(preview) && !manager.hasPendingScriptPlayback }
        try #require(detail.text.contains(preview))
        #expect(primary.text == label)
        #expect(manager.balloonWindows[1]?.isVisible == true)
        try #require(primary.anchors.contains(item))
        try #require(manager.inlineChoiceIndices == [0])
        manager.onBalloonAnchorHover(item, fromScope: 0, hovering: false)
        manager.onBalloonAnchorClicked(item, fromScope: 0)
        try await waitUntil { !manager.hasPendingScriptPlayback }
        #expect(manager.pendingChoices.isEmpty)
        #expect(detail.text.contains(preview))
        print("LYS item preview via OnChoiceHover and click")
    }

    @Test func firstBootAndMenuInCharacterWindow() async throws {
        let archive = try LostYouSomewhereFixture.archive()
        let root = try TestGhostFixture.makeRoot("ourin-lys")
        try await exerciseCharacterWindow(archive: archive, root: root, engine: .satori)
    }

    fileprivate func exerciseCharacterWindow(archive: URL, root: URL, engine: ShioriRuntimeKind) async throws {
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: root)
        }
        let result = try NarInstaller().installWithResult(fromNar: archive)
        let descriptor = result.target.appendingPathComponent("shell/master/descript.txt")
        let byUUID = try #require(NarRegistry.shared.ghost(matching: "m4n64KPs99B4GodmLythlw=="))
        #expect(UkagakaPackageIdentity.samePath(byUUID.path.path, result.target.path))
        let original = try Data(contentsOf: descriptor)
        let suite = "Ourin.LostYouSomewhere.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(10, forKey: "OurinBootCount") // Other ghosts have already run.
        let usage = RateOfUseStore(defaults: defaults)
        func newSession() -> GhostManager {
            let instance = GhostManager(ghostURL: result.target)
            instance.balloonSelectionDefaults = defaults
            instance.sessionDefaults = defaults
            instance.usageStore = usage
            return instance
        }
        var manager = newSession()
        defer { _ = manager.shutdown() }
        var boot: GhostBootResult?
        manager.start() { _, result in boot = result }
        let start = Date()
        func state(_ stage: String) {
            let b = manager.getBalloonVM(for: 0)
            let c = manager.characterViewModels[0]?.currentSurfaceID ?? -1
            print("LYS \(stage) \(Int(Date().timeIntervalSince(start)))s s=\(c) balloon=\(b.text.count), scope1=\(manager.getBalloonVM(for: 1).text.count) choices=\(manager.pendingChoices.count) click=\(manager.pendingClick != nil) busy=\(manager.hasPendingScriptPlayback) visible=\(manager.balloonWindows[0]?.isVisible == true) done=\(boot != nil)")
        }
        var pages = 0
        func settle(_ stage: String, minimum: TimeInterval = 0.6) async throws {
            let since = Date()
            while Date().timeIntervalSince(since) < 70 {
                try await Task.sleep(nanoseconds: 150_000_000)
                if manager.pendingClick != nil, pages < 20 {
                    state("page")
                    pages += 1
                    manager.onBalloonClicked(fromScope: manager.currentScope)
                }
                if boot != nil && !manager.hasPendingScriptPlayback && Date().timeIntervalSince(since) >= minimum { break }
            }
            state(stage)
        }
        func clickChoice(_ index: Int) throws {
            try #require(manager.inlineChoiceIndices.contains(index))
            let hit = manager.balloonViewModels.compactMap { scope, vm -> (Int, BalloonAnchorRange)? in
                guard manager.balloonWindows[scope]?.isVisible == true,
                      let anchor = vm.anchors.first(where: { $0.choiceIndex == index && $0.range.length > 0 })
                else { return nil }
                return (scope, anchor)
            }.first
            let (scope, anchor) = try #require(hit, "Missing visible choice \(index)")
            manager.onBalloonAnchorClicked(anchor, fromScope: scope)
        }
        func select(_ event: String?) throws {
            let index = try #require(manager.pendingChoices.firstIndex(where: {
                guard case .event(let id, _) = $0.action else { return false }
                return event.map { id == $0 } ?? !id.hasPrefix("On")
            }))
            try clickChoice(index)
        }
        try await settle("start", minimum: 5)
        try #require(boot?.succeeded == true)
        #expect(boot?.eventID == "OnFirstBoot")
        try #require(manager.shioriRuntime?.kind == engine)
        #expect(manager.characterWindows[0]?.isVisible == true)
        #expect(manager.activeBalloonDirectoryURL?.lastPathComponent == result.manifest.balloonDirectory)
        #expect(manager.characterViewModels[0]?.currentSurfaceID != 10)
        #expect(manager.shellBalloonSettings["kero.balloon.offsety"] == "249")
        // The shell hides parts from the surface test list. Its eyelids and
        // transition frames still need to resolve during SERIKO playback.
        #expect(manager.surfaceTable?.disableNoDefineSurfaces == true)
        for id in [8187, 8188, 8189, 8190, 8191, 8192] + Array(6001...6005) {
            #expect(manager.loadImage(surfaceId: id, scope: 0) != nil)
        }
        try select("On初回・開始")
        try await settle("setup")
        try select("OnEndFirstSetup")
        try await settle("dialog")
        try select(nil)
        try await settle("name")
        try select("OnFirstInputNameNG")
        try await settle("visitor")
        let monitor = InputMonitor(center: NotificationCenter())
        var input = [EventID]()
        var pointerHits = [String]()
        var middleReplies = [Bool](), wheelReplies = [Bool]()
        var handReplies = [EventID]()
        monitor.startInputMonitoring { event in
            input.append(event.id)
            if event.id == .OnMouseMove, let name = event.params["Reference4"] {
                pointerHits.append(name)
            }
            let handled = EventBridge.shared.dispatchInput(event)
            if event.params["Reference4"] == "hand" {
                if handled { handReplies.append(event.id) }
                if event.id == .OnMouseClickEx && event.params["Reference5"] == "middle" { middleReplies.append(handled) }
                if event.id == .OnMouseWheel && event.params["Reference2"] == "-1" { wheelReplies.append(handled) }
            }
            return handled
        }
        defer { monitor.stop() }
        func windowPoint(_ position: NSPoint) throws -> (NSWindow, NSPoint) {
            let window = try #require(manager.characterWindows[0])
            let size = try #require(window.contentView?.bounds.size)
            let vm = try #require(manager.characterViewModels[0])
            #expect(!manager.timeCriticalActive)
            #expect(window.acceptsMouseMovedEvents)
            #expect(window.identifier?.rawValue == "GhostCharacterWindow_0")
            let local = NSPoint(
                x: (position.x + vm.serikoMoveOffset.x - size.width / 2) * CGFloat(vm.scaleX) + size.width / 2,
                y: size.height / 2 - (position.y + vm.serikoMoveOffset.y - size.height / 2) * CGFloat(vm.scaleY)
            )
            return (window, local)
        }
        func pointAt(_ position: NSPoint, doubleClick: Bool = false) throws {
            let (window, local) = try windowPoint(position)
            let start = ProcessInfo.processInfo.systemUptime
            var events: [(NSEvent.EventType, Int)] = [(.mouseMoved, 0)]
            if doubleClick {
                events += [(.leftMouseDown, 1), (.leftMouseUp, 1), (.leftMouseDown, 2), (.leftMouseUp, 2)]
            }
            for (index, args) in events.enumerated() {
                let event = try #require(NSEvent.mouseEvent(with: args.0, location: local, modifierFlags: [],
                    timestamp: start + Double(index) * 0.04, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 100 + index, clickCount: args.1, pressure: 0.7))
                #expect(event.window === window)
                _ = monitor.handleLocalMouseEvent(event, manager: manager)
            }
        }
        try pointAt(NSPoint(x: 130, y: 88))
        #expect(input.contains(.OnMouseEnterAll))
        try await settle("enter")
        try select(nil)
        try await settle("ready")
        #expect(pages > 0)
        func verifyMenu(_ label: String) async throws {
            try await waitUntil(timeoutNanoseconds: 10_000_000_000) { manager.pendingChoices.count > 1 && !manager.hasPendingScriptPlayback }
            state(label)
            try #require(manager.pendingChoices.count > 1)
            #expect(manager.inlineChoiceIndices.count == manager.pendingChoices.count)
            #expect(manager.balloonWindows.values.contains { $0.isVisible && !$0.frame.isEmpty })
            #expect(manager.characterWindows[0]?.isVisible == true)
            for vm in manager.balloonViewModels.values {
                #expect(!vm.text.contains("（aya") && !vm.text.contains("\u{5}"))
            }
        }
        func pressM() throws {
            let window = try #require(manager.characterWindows[0])
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                      context: nil, characters: "m", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 0x2E))
                _ = monitor.handleLocalKeyEvent(event, activeWindow: window)
            }
        }
        try pressM()
        try await verifyMenu("M")
        manager.cancelInlineChoices()
        let hand = NSPoint(x: 140, y: 245)
        #expect(manager.collisionRegionName(at: hand, scope: 0) == "hand")
        try pointAt(hand, doubleClick: true)
        #expect(input.contains(.OnMouseDoubleClick))
        try await verifyMenu("double")
        manager.cancelInlineChoices()
        var closed = false
        try #require(manager.beginCloseSequence(eventID: "OnCloseAll", completion: { closed = true }))
        try await waitUntil(timeoutNanoseconds: 45_000_000_000) { closed }
        state("closed")
        try #require(closed)
        _ = manager.shutdown()
        let saved = result.target.appendingPathComponent("ghost/master/satori_savedata.txt")
        let bytes: Data
        if engine == .windowsDLL {
            #expect(!FileManager.default.fileExists(atPath: saved.path))
            let module = saved.deletingLastPathComponent().appendingPathComponent("satori.dll")
            let digest = Data(SHA256.hash(data: try WindowsDLLPermissions.snapshot(module)))
            // The loader opens the state store on a worker. It sees the
            // runner's temporary base, not the main thread's install override.
            let savedBytes = try await Task.detached {
                try WindowsDLLState(module: module, digest: digest, kind: .satori).saved
            }.value
            bytes = try #require(savedBytes)
        } else {
            bytes = try Data(contentsOf: saved)
        }
        try #require(!bytes.isEmpty)
        let closingFlag = try #require("終了処理フラグ".data(using: .shiftJIS))
        #expect(bytes.range(of: closingFlag) == nil)
        #expect(try Data(contentsOf: descriptor) == original)
        manager = newSession()
        boot = nil
        manager.start { _, result in boot = result }
        try await settle("reloaded", minimum: 5)
        try #require(boot?.eventID == "OnBoot")
        try #require(manager.shioriRuntime?.kind == engine && manager.shioriRuntime?.isLoaded == true)
        #expect(manager.characterViewModels[0]?.currentSurfaceID != 10)
        #expect(manager.activeBalloonDirectoryURL?.lastPathComponent == result.manifest.balloonDirectory)
        // Some random responses offer a 15 s follow-up gesture. Its real
        // timerraise can dismiss the balloon of a later, unrelated gesture.
        // Let the ghost end that interaction without modifying its timers.
        func finishTouchChain() async throws {
            let key = "timerraise|ontouchchaincancel"
            guard manager.localEventTimers[key] != nil else { return }
            let deadline = ProcessInfo.processInfo.systemUptime + 22
            while manager.localEventTimers[key] != nil && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try #require(manager.localEventTimers[key] == nil)
            try await settle("touch chain expired")
        }
        // A wheel click is an extended button. Rotation is a separate action
        // and this ghost only responds to the second notch on the same part.
        for scroll in [false, true] {
            manager.cancelInlineChoices()
            manager.currentScope = 0
            await withCheckedContinuation { continuation in
                manager.updateSurface(id: 0, resolveAlias: false) { continuation.resume() }
            }
            try #require(manager.collisionRegionName(at: hand, scope: 0) == "hand")
            try pointAt(hand)
            let (window, local) = try windowPoint(hand)
            let before = manager.getBalloonVM(for: 0).text
            let start = ProcessInfo.processInfo.systemUptime
            let events: [NSEvent.EventType] = scroll ? [.scrollWheel, .scrollWheel] : [.otherMouseDown, .otherMouseUp]
            input.removeAll()
            for (i, type) in events.enumerated() {
                let event = try #require(TestGhostFixture.pointerEvent(in: window, at: local,
                    timestamp: start + Double(i) * 0.04, type: type, wheel: -1))
                let actual = event.locationInWindow
                try #require(event.window === window)
                try #require(hypot(actual.x - local.x, actual.y - local.y) < 0.01,
                             "Pointer in restored window was \(actual), expected \(local)")
                _ = monitor.handleLocalMouseEvent(event, manager: manager)
            }
            #expect(!input.contains(.OnMouseClick))
            try await settle(scroll ? "wheel" : "middle", minimum: 3)
            #expect(manager.getBalloonVM(for: 0).text != before)
            #expect(manager.balloonWindows[0]?.isVisible == true)
            try await finishTouchChain()
        }
        #expect(middleReplies == [true])
        #expect(wheelReplies == [false, true])
        // OnMouseDown installs a timerraise. OnMouseUp only takes ownership
        // of the click after the ghost's 500 ms timer has actually fired.
        for hold in [true, false] {
            manager.cancelInlineChoices()
            manager.currentScope = 0
            await withCheckedContinuation { continuation in
                manager.updateSurface(id: 0, resolveAlias: false) { continuation.resume() }
            }
            try #require(manager.collisionRegionName(at: hand, scope: 0) == "hand")
            try pointAt(hand)
            let before = manager.getBalloonVM(for: 0).text
            input.removeAll()
            handReplies.removeAll()
            if hold {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let (window, local) = try windowPoint(hand)
                    let event = try #require(NSEvent.mouseEvent(with: type, location: local, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 150, clickCount: 1, pressure: 0.7))
                    _ = monitor.handleLocalMouseEvent(event, manager: manager)
                    if type == .leftMouseDown { try await Task.sleep(nanoseconds: 760_000_000) }
                }
                #expect(handReplies.contains(.OnMouseDown))
                #expect(handReplies.contains(.OnMouseUp))
            } else {
                for step in 0..<55 {
                    try pointAt(NSPoint(x: hand.x + (step.isMultiple(of: 2) ? 1 : -1), y: hand.y))
                    if handReplies.contains(.OnMouseMove) { break }
                    try await Task.sleep(nanoseconds: 25_000_000)
                }
                #expect(handReplies.contains(.OnMouseMove))
            }
            #expect(!input.contains(.OnMouseClick))
            try await settle(hold ? "hand hold" : "hand stroke", minimum: 3)
            #expect(manager.getBalloonVM(for: 0).text != before)
            #expect(manager.balloonWindows[0]?.isVisible == true)
            try await finishTouchChain()
        }
        try pressM()
        try await verifyMenu("reloaded M")
        // Follow the ghost's real settings links, including the embedded
        // OnSelectMenuChoice references, not a direct host-side replacement.
        func setting(_ target: String, argument: String? = nil) -> Int? {
            manager.pendingChoices.firstIndex { choice in
                guard case .event("OnSelectMenuChoice", let refs) = choice.action,
                      refs.first == target else { return false }
                return argument == nil || refs.dropFirst().first == argument
            }
        }
        func chooseSetting(_ target: String, argument: String? = nil) async throws {
            let index = try #require(setting(target, argument: argument), "Missing menu target \(target)")
            try clickChoice(index)
            // An OnSelectMenuChoice handler can yield between clearing the
            // previous balloon and the nested embed that builds the next one.
            try await waitUntil(timeoutNanoseconds: 15_000_000_000) {
                !manager.hasPendingScriptPlayback && !manager.pendingChoices.isEmpty
                    && manager.pendingChoices.count == manager.inlineChoiceIndices.count
            }
            try await settle(target, minimum: 0.5)
            try #require(!manager.pendingChoices.isEmpty, "No response menu after \(target)")
            #expect(manager.pendingChoices.count == manager.inlineChoiceIndices.count)
        }
        if setting("OnTalkSetting") == nil {
            try await chooseSetting("OnChoiceMenuKind", argument: "1")
        }
        try await chooseSetting("OnTalkSetting")
        try await chooseSetting("OnTalkTimeInterval")
        let deadline = manager.inlineChoiceTimer
        let visibleLinks = manager.inlineChoiceIndices
        #expect(visibleLinks.count == 47)
        #expect(!manager.canPlayTalkNow())
        EventBridge.shared.notify(.OnSecondChange, params: ["Reference0": "10"])
        EventBridge.shared.notify(.OnMinuteChange, params: ["Reference0": "10"])
        try await settle("timer during settings")
        #expect(manager.inlineChoiceIndices == visibleLinks)
        #expect(manager.inlineChoiceTimer === deadline)
        try await chooseSetting("OnTalkTimeSetDefault", argument: "180")
        #expect(setting("OnBackTalkSetting") != nil)
        try await chooseSetting("OnBackTalkSetting")
        try await chooseSetting("OnBackMainMenu")
        if setting("OnSystemActSetting") == nil {
            try await chooseSetting("OnChoiceMenuKind", argument: "1")
        }
        try await chooseSetting("OnSystemActSetting")
        try await chooseSetting("OnSystemBalloonSetting")
        try await chooseSetting("OnChangeLargeBalloon")
        #expect(manager.activeBalloonDirectoryURL?.lastPathComponent == "On_The_Old_Mountain_Radio_Large")
        #expect(manager.balloonConfig?.fontHeight == 14)
        #expect(manager.balloonImageLoader?.loadSurface(index: 0)?.size == CGSize(width: 379, height: 202))
        #expect(manager.shellBalloonSettings["kero.balloon.offsety"] == "272")
        #expect(try Data(contentsOf: descriptor) == original)
        try await chooseSetting("OnChangeLargeBalloon")
        #expect(manager.activeBalloonDirectoryURL?.lastPathComponent == result.manifest.balloonDirectory)
        #expect(manager.balloonConfig?.fontHeight == 12)
        #expect(manager.balloonImageLoader?.loadSurface(index: 0)?.size == CGSize(width: 328, height: 179))
        #expect(manager.shellBalloonSettings["kero.balloon.offsety"] == "249")
        #expect(try Data(contentsOf: descriptor) == original)

        // The ghost builds this menu from the baseware's OnNotifyDressupInfo.
        try await chooseSetting("OnBackSystemActSetting")
        try await chooseSetting("OnSystemShellSetting")
        try await chooseSetting("OnDressupShellSetting")
        let cat = try #require(manager.pendingChoices.firstIndex { choice in
            guard case .event("OnChangeDressupMenu", let refs) = choice.action else { return false }
            return refs.starts(with: ["猫", "猫耳セット"])
        })
        try clickChoice(cat)
        try await settle("guest dressup", minimum: 2)
        try #require(manager.isDressupBindGroupEnabled(scope: 0, bindGroupID: 10))

        // Also exercise the native shell menu toggle on a fixed, moving pose.
        manager.cancelInlineChoices()
        manager.currentScope = 0
        await withCheckedContinuation { continuation in
            manager.updateSurface(id: 0, resolveAlias: false) { continuation.resume() }
        }
        let vm = try #require(manager.characterViewModels[0])
        try #require(vm.currentSurfaceID == 0)
        let group = try #require(manager.dressupMenuEntries(for: 0).first { $0.bindGroupID == 10 })
        #expect(group.category == "猫" && group.part == "猫耳セット")
        let ear = CGPoint(x: 105, y: 72), tail = CGPoint(x: 222, y: 190)
        manager.toggleDressupBindGroup(scope: 0, bindGroupID: 10)
        try await waitUntil { !vm.displayedStaticBindAnimations.contains(10) }
        try #require(!manager.isDressupBindGroupEnabled(scope: 0, bindGroupID: 10))
        let originalRegions = manager.collisionRegions(for: 0, surfaceID: 0).count
        manager.toggleDressupBindGroup(scope: 0, bindGroupID: 10)
        try await waitUntil { vm.displayedStaticBindAnimations.contains(10) }
        #expect(vm.overlays.filter { $0.id == "dressup_seriko_10_0" }.count == 1)
        #expect(manager.collisionRegions(for: 0, surfaceID: 0).count == originalRegions + 6)
        #expect(manager.collisionRegionName(at: ear, scope: 0) == "catear")
        #expect(manager.collisionRegionName(at: tail, scope: 0) == "tail")
        try pointAt(ear)
        try pointAt(tail)
        #expect(Array(pointerHits.suffix(2)) == ["catear", "tail"])
        manager.toggleDressupBindGroup(scope: 0, bindGroupID: 10)
        try await waitUntil { !vm.displayedStaticBindAnimations.contains(10) }
        #expect(!vm.overlays.contains { $0.id == "dressup_seriko_10_0" })
        #expect(manager.collisionRegions(for: 0, surfaceID: 0).count == originalRegions)
        #expect(manager.collisionRegionName(at: ear, scope: 0) != "catear")
        #expect(manager.collisionRegionName(at: tail, scope: 0) != "tail")
        try await settle("dressup", minimum: 1)
        #expect(!manager.hasPendingScriptPlayback)
        #expect(try Data(contentsOf: descriptor) == original)
        let environment = ProcessInfo.processInfo.environment
        if environment["OURIN_LYS_WHITE_NAR"] != nil || environment["OURIN_LYS_UNLAX_NAR"] != nil {
            try await verifyAdditionalShells(in: manager)
            #expect(try Data(contentsOf: descriptor) == original)
        }
    }

    /// Both packages name the character in accept. The ghost may select its
    /// own initial shell until the introductory dialogue is complete.
    private func verifyAdditionalShells(in manager: GhostManager) async throws {
        let white = try LostYouSomewhereFixture.archive("OURIN_LYS_WHITE_NAR", sha256: "6d8473f47d6e936bb6edffba5c4c49569758a35296acd951c80742be8decef8a")
        let unlax = try LostYouSomewhereFixture.archive("OURIN_LYS_UNLAX_NAR", sha256: "d2925e2ae1d307489308665fb162425af9341014006e662a40acff951da0378c")
        let installer = NarInstaller()
        let target = manager.ghostURL
        try #require(manager.activeShellName == "master")
        for (name, url) in [("white", white), ("unlax", unlax)] {
            let result = try installer.installWithResult(fromNar: url)
            #expect(result.manifest.accept == "ルストリカ")
            let expected = target.appendingPathComponent("shell/\(name)")
            try #require(result.target.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path)
        }
        func showPose() async throws -> SHA256.Digest {
            manager.currentScope = 0
            await withCheckedContinuation { continuation in
                manager.updateSurface(id: 0, resolveAlias: false) { continuation.resume() }
            }
            let vm = try #require(manager.characterViewModels[0])
            let image = try #require(vm.image)
            try #require(vm.currentSurfaceID == 0)
            let bitmap = try #require(SurfaceBlendRenderer.composite(base: image, overlays: vm.overlays)?
                .cgImage(forProposedRect: nil, context: nil, hints: nil))
            let rep = NSBitmapImageRep(cgImage: bitmap)
            var visible = 0
            for y in stride(from: 0, to: bitmap.height, by: 8) {
                for x in stride(from: 0, to: bitmap.width, by: 8) {
                    if (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 { visible += 1 }
                }
            }
            let name = manager.activeShellName
            let regions = manager.collisionRegions(for: 0, surfaceID: 0)
            let groups = manager.dressupMenuEntries(for: 0)
            print("LYS shell \(name) \(image.size) groups=\(groups.count) active=\(vm.displayedStaticBindAnimations.sorted()) regions=\(regions.count) opaque=\(visible)")
            #expect(visible > 250)
            #expect(manager.characterWindows[0]?.isVisible == true)
            #expect(image.size == (name == "unlax" ? NSSize(width: 616, height: 650) : NSSize(width: 298, height: 360)))
            #expect(manager.shellBalloonSettings["kero.balloon.offsety"] == (name == "unlax" ? "302" : "249"))
            #expect(!regions.isEmpty)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            return SHA256.hash(data: png)
        }
        manager.cancelInlineChoices()
        let base = try await showPose()
        // The exact same two files are also addressable via the descriptor
        // UUID and the current process's last successful shell installation.
        let selections = [("white", "1Qj+Rc7K9lOQSg53QIS7XA=="), ("unlax", "lastinstalled"), ("master", "master")]
        for (name, key) in selections {
            // Exercise the same action (including %2B and %3D decoding) as
            // the right-click shell submenu, then wait for the ghost's reply.
            let encoded = try #require(key.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            manager.handleMenuAction("switch_shell:\(encoded)")
            try await Task.sleep(nanoseconds: 500_000_000)
            var pages = 0
            try await waitUntil(timeoutNanoseconds: 60_000_000_000) {
                if manager.pendingClick != nil, pages < 15 {
                    pages += 1
                    manager.onBalloonClicked(fromScope: manager.currentScope)
                }
                return !manager.hasPendingScriptPlayback
            }
            print("LYS shell change \(name) pages=\(pages) choices=\(manager.pendingChoices.count)")
            try #require(!manager.hasPendingScriptPlayback)
            try #require(manager.activeShellName == name)
            try #require(manager.shioriRuntime?.isLoaded == true)
            let digest = try await showPose()
            let groups = manager.dressupMenuEntries(for: 0)
            if name == "unlax" {
                #expect(groups.count == 149)
                #expect(manager.collisionRegionName(at: CGPoint(x: 334, y: 100), scope: 0) == "head")
                #expect(manager.isDressupBindGroupEnabled(scope: 0, bindGroupID: 39999))
                let view = try #require(manager.characterViewModels[0])
                let enabled = view.displayedStaticBindAnimations
                try #require(enabled.count >= 10)
                // Toggle the optional back accessory while retaining all defaults.
                manager.toggleDressupBindGroup(scope: 0, bindGroupID: 10001)
                try await waitUntil { view.displayedStaticBindAnimations.contains(10001) }
                #expect(view.displayedStaticBindAnimations == enabled.union([10001]))
                manager.toggleDressupBindGroup(scope: 0, bindGroupID: 10001)
                try await waitUntil { view.displayedStaticBindAnimations == enabled }
                #expect(view.displayedStaticBindAnimations == enabled)
            } else {
                #expect(groups.contains { $0.bindGroupID == 10 })
                #expect(!groups.contains { $0.bindGroupID == 39999 })
            }
            #expect((digest == base) == (name == "master"))
        }
    }
}

/// Separate invocation with the one-use manifest from tests/lys-fixture.py.
/// Keep the native and original-DLL tests on the same AppKit event path.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_LYS_WINDOW_TEST"] == "1"))
@MainActor
struct LostYouSomewhereWindowsPlaybackTests {
    @Test func nestedDLLInlineEventsInTheBalloon() async throws {
        let archive = try LostYouSomewhereFixture.archive()
        try await LostYouSomewhereTests().exerciseLightsout(archive: archive, root: makeRoot("puzzle"), engine: .windowsDLL)
    }

    @Test func nestedDLLInteractionAndReopen() async throws {
        let archive = try LostYouSomewhereFixture.archive()
        try await LostYouSomewhereTests().exerciseCharacterWindow(archive: archive, root: makeRoot("character"), engine: .windowsDLL)
    }

    private func makeRoot(_ name: String) throws -> URL {
        try #require(ProcessInfo.processInfo.environment["OURIN_TEST_BASE_DIR"]?.hasPrefix("/") == true)
        let path = try #require(ProcessInfo.processInfo.environment["OURIN_WINDOWS_DLL_CONFIG"])
        try #require(path.range(of: #"^/private/tmp/ourin-lys-window\.[a-z0-9_]{8}/config\.json$"#,
                                options: .regularExpression) != nil)
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try #require(UkagakaModuleABI.physicalPath(for: parent) == parent.path)
        let root = parent.appendingPathComponent(name, isDirectory: true)
        // Creation must succeed exclusively. Never reuse a profile or remove
        // an existing directory, even if a manifest is accidentally reused.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}

/// Explicit second opt-in for interpreting the original binaries. Permissions
/// are local to this test and no returned script is dispatched to the app.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_LYS_PE_TEST"] == "1"))
@MainActor
struct LostYouSomewherePETests {
    private func withInstalledModules(_ body: (URL, [String], [String]) throws -> Void) throws {
        let archive = try LostYouSomewhereFixture.archive()
        let root = try TestGhostFixture.makeRoot("ourin-lys-pe")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: root)
        }
        let result = try NarInstaller().installWithResult(fromNar: archive)
        // Foundation can shorten /private/var to /var when resolving symlinks.
        // Use the same physical path as the module picker and the launcher.
        let directory = try #require(UkagakaModuleABI.physicalPath(for: result.target.appendingPathComponent("ghost/master")))
        let master = URL(fileURLWithPath: directory, isDirectory: true)
        let saori = master.appendingPathComponent("saori")
        let texts = try FileManager.default.contentsOfDirectory(atPath: master.path).filter {
            ($0.lowercased().hasPrefix("dic") && $0.lowercased().hasSuffix(".txt")) ||
                ["satori_conf.txt", "satori_bootconf.txt"].contains($0)
        }.sorted()
        let libraries = try FileManager.default.contentsOfDirectory(atPath: saori.path).filter {
            $0.lowercased().hasSuffix(".aym") || $0 == "yaya.txt"
        }.sorted()
        try #require(texts.count == 68)
        try #require(libraries.count == 20)
        try body(master, texts, libraries)
    }

    @Test func originalCloseTranslationCanInitializeItsSaoriBeforeSaving() throws {
        try withInstalledModules { master, texts, libraries in
            let parent = master.appendingPathComponent("satori.dll")
            let resources = texts + libraries.map { "saori/" + $0 }
            var entry = try WindowsDLLPermissions.inspect(parent, role: .shiori, resourcePaths: resources,
                                                        dependencyPaths: ["saori/yaya.dll"], requirePrivateSaveAPI: true)
            entry.privateSaves = true
            let config = WindowsDLLConfiguration(modules: [entry], backend: .emulator)
            let dll = try #require(config.resolve("satori.dll", in: master, role: .shiori))
            let runtime = WindowsShioriRuntime(module: dll)
            let ghost = master.deletingLastPathComponent().deletingLastPathComponent()
            let manager = GhostManager(ghostURL: ghost)
            manager.shioriRuntime = runtime
            defer { _ = manager.shutdown() }
            try #require(runtime.load(context: .init(ghostURL: ghost, ghostRoot: master, moduleName: "satori.dll")))
            // On a fresh profile the closing script can be the first one to
            // trigger expensive initialization inside OnTranslate. Exercising
            // the puzzle before this request masks a lost save on quit.
            let boot = try #require(runtime.request(method: "GET", id: "OnFirstBoot", refs: ["0"], timeout: 4)?.value)
            _ = manager.translateForDisplay(boot, context: .init(eventID: "OnFirstBoot"))
            let all = try #require(runtime.request(method: "GET", id: "OnCloseAll", refs: ["user"], timeout: 4))
            try #require(all.status == 204)
            let close = try #require(runtime.request(method: "GET", id: "OnClose", refs: ["user"], timeout: 4)?.value)
            let translated = manager.translateForDisplay(close, context: .init(eventID: "OnClose", references: ["user"]))
            try #require(!translated.isEmpty && runtime.isLoaded)
            runtime.unload()
            let digest = Data(SHA256.hash(data: try WindowsDLLPermissions.snapshot(parent)))
            let saved = try WindowsDLLState(module: parent, digest: digest, kind: .satori)
            #expect(saved.saved?.isEmpty == false)
            #expect(!FileManager.default.fileExists(atPath: master.appendingPathComponent("satori_savedata.txt").path))
        }
    }

    @Test func originalShioriCallsTheApprovedSaoriInItsSubfolder() throws {
        try withInstalledModules { master, texts, libraries in
            let parent = master.appendingPathComponent("satori.dll")
            let child = master.appendingPathComponent("saori/yaya.dll")
            let paths = try WindowsDLLPermissions.dependencyPaths([child], for: parent)
            try #require(paths == ["saori/yaya.dll"])
            let resources = texts + libraries.map { "saori/" + $0 }
            var entry = try WindowsDLLPermissions.inspect(parent, role: .shiori, resourcePaths: resources,
                                                        dependencyPaths: paths, requirePrivateSaveAPI: true)
            entry.privateSaves = true
            let config = WindowsDLLConfiguration(modules: [entry], backend: .emulator)
            let dll = try #require(config.resolve("satori.dll", in: master, role: .shiori))
            try #require(dll.load())
            defer { dll.unload() }
            func answer(_ id: String, _ refs: [String] = []) throws -> String {
                let request = ShioriWireCodec.makeRequest(method: "GET", id: id, headers: [:], refs: refs)
                let data = try #require(dll.request(Data(request.utf8), timeout: 20))
                let text = try #require(String(data: data, encoding: .utf8))
                let reply = try #require(ShioriWireCodec.parseResponse(text))
                try #require(reply.status == 200)
                // SATORI can return status 200 with a failed SAORI call.
                let failure = reply.headers?.keys.contains { $0.lowercased() == "errordescription" }
                try #require(failure != true, "SHIORI diagnostics for \(id)")
                let script = try #require(reply.value)
                try #require(!script.isEmpty && !script.contains("（aya,"))
                return script
            }
            _ = try answer("OnFirstBoot")
            let menu = try answer("OnLightsoutStart")
            // Follow the embed returned by the ghost. Only accept references
            // from the local test. Do not dispatch arbitrary returned scripts.
            func choose(_ script: String, _ action: String, _ argument: String? = nil) throws -> String {
                let method = "lightsout." + action
                try #require(script.contains(method), "Missing action \(action)")
                let refs = [method] + (argument.map { [$0] } ?? [])
                let next = try answer("OnLightsoutCall", refs)
                let expected = #"\![embed,OnLightsoutEmbedCall,"# + refs.joined(separator: ",") + "]"
                try #require(next.contains(expected), "No embed for \(action)")
                return try answer("OnLightsoutEmbedCall", refs)
            }
            let list = try choose(menu, "initializeQuestionData", "0")
            let question = try choose(list, "selectQuestionData", "1")
            let board = try choose(question, "startPlayerAnswer")
            let changed = try choose(board, "selectcell", "1")
            // The ghost chooses a new expression in the accompanying hint
            // even when the board has returned to the same arrangement.
            func choices(_ script: String) -> [String] {
                script.components(separatedBy: #"\q["#).dropFirst().compactMap { segment in
                    guard let end = segment.firstIndex(of: "]") else { return nil }
                    return String(segment[..<end])
                }
            }
            let cells = choices(board).filter { $0.contains(",lightsout.selectcell,") }
            try #require(cells.count == 7)
            let changedCells = choices(changed).filter { $0.contains(",lightsout.selectcell,") }
            #expect(Array(changedCells.prefix(cells.count)) != cells)
            let reset = try choose(changed, "restart")
            #expect(choices(reset) == choices(board))
            let first = try choose(reset, "redisplayFirstMenu")
            #expect(choices(first) == choices(menu))
            _ = try answer("OnClose")
            dll.unload()
            let digest = Data(SHA256.hash(data: try WindowsDLLPermissions.snapshot(parent)))
            let state = try WindowsDLLState(module: parent, digest: digest, kind: .satori)
            try #require(state.saved?.isEmpty == false)
            try #require(dll.load())
            _ = try answer("OnBoot")
            #expect(try answer("OnLightsoutStart").contains("lightsout.initializeQuestionData"))
            _ = try answer("OnClose")
            dll.unload()
            #expect(!FileManager.default.fileExists(atPath: master.appendingPathComponent("satori_savedata.txt").path))
            let renewed = try WindowsDLLPermissions.inspect(parent, role: .shiori, resourcePaths: resources,
                                                            dependencyPaths: paths)
            #expect(renewed.dependencies == entry.dependencies && renewed.resources == entry.resources)
            print("LYS PE SATORI + nested YAYA: 88 resources, 6 embedded choices, restart and private save")
        }
    }

    @Test func distributedModulesRespondViaTheBundledEmulator() throws {
        try withInstalledModules(checkIndividualModules)
    }

    private func checkIndividualModules(master: URL, texts: [String], libraries: [String]) throws {
        let saori = master.appendingPathComponent("saori")
        var satori = try WindowsDLLPermissions.inspect(master.appendingPathComponent("satori.dll"),
                                                       role: .shiori, resourcePaths: texts)
        satori.privateSaves = true
        let yaya = try WindowsDLLPermissions.inspect(saori.appendingPathComponent("yaya.dll"),
                                                     role: .saori, resourcePaths: libraries)
        let config = WindowsDLLConfiguration(modules: [satori, yaya], backend: .emulator)
        let dll = try #require(config.resolve("satori.dll", in: master, role: .shiori))
        try #require(dll.load())
        defer { dll.unload() }
        func checkReply(_ id: String) throws {
            let wire = ShioriWireCodec.makeRequest(method: "GET", id: id, headers: [:], refs: [])
            let raw = try #require(dll.request(Data(wire.utf8), timeout: 20))
            let text = try #require(String(data: raw, encoding: .utf8))
            let reply = try #require(ShioriWireCodec.parseResponse(text))
            #expect(reply.status == 200)
            #expect(reply.value?.isEmpty == false)
        }
        for id in ["version", "OnFirstBoot", "OnBoot", "OnClose"] { try checkReply(id) }
        dll.unload()
        let digest = Data(SHA256.hash(data: try WindowsDLLPermissions.snapshot(dll.url)))
        func savedState() throws -> Data {
            let state = try WindowsDLLState(module: dll.url, digest: digest, kind: .satori)
            return try #require(state.saved)
        }
        let original = try savedState()
        try #require(dll.load())
        try checkReply("OnBoot")
        try checkReply("OnClose")
        dll.unload()
        let reopened = try savedState()
        // OSV1 has a 4-byte tag, a 5-byte slot header and a SHA-256 trailer.
        let payload = original.dropFirst(9).dropLast(32)
        #expect(reopened.count > original.count)
        #expect(reopened.dropLast(32).suffix(payload.count).elementsEqual(payload))
        for name in WindowsDLLState.Kind.satori.reservedNames {
            #expect(!FileManager.default.fileExists(atPath: master.appendingPathComponent(name).path))
        }

        let module = try #require(config.resolve("yaya.dll", in: saori, role: .saori))
        let loader = try SaoriLoader(windowsDLL: module)
        defer { loader.unload() }
        let handshake = try loader.send("GET Version SAORI/1.0\r\nCharset: UTF-8\r\nSender: Ourin\r\n\r\n")
        let version = try SaoriProtocol.parseResponse(handshake)
        try #require(version.statusCode == 200)
        loader.didReceiveVersion(version)
        let charset = try #require(loader.negotiatedCharset)
        #expect(charset == "Shift_JIS")
        func call(_ arguments: [String], using target: SaoriLoader? = nil) throws -> SaoriResponse {
            let encoding = target == nil ? charset : "UTF-8"
            var headers = ["Charset": encoding, "Sender": "Ourin", "SecurityLevel": "local"]
            for (index, value) in arguments.enumerated() { headers["Argument\(index)"] = value }
            let request = SaoriRequest(method: "EXECUTE", target: nil, version: "SAORI/1.0", headers: headers, body: nil)
            let wire = try (target ?? loader).send(SaoriProtocol.buildRequest(request), charset: encoding)
            return try SaoriProtocol.parseResponse(wire)
        }
        let text = try call(["erasesakurascript", #"\0\s[0]桜の鈴\e"#])
        #expect(text.statusCode == 200)
        #expect(text.headerValue("Result") == "桜の鈴")
        let parts = try call(["SPLIT", #"A,x\eB,y"#, #"\e"#])
        #expect(parts.statusCode == 200)
        #expect(parts.headerValue("Result") == "2")
        #expect(parts.headerValue("Value0") == "A,x")
        #expect(parts.headerValue("Value1") == "B,y")
        let formatted = try call(["STRFORM", "$02d/$s", "7", "星"])
        #expect(formatted.headerValue("Result") == "07/星")

        // Call the original SAORI directly. This exercises the real dictionary's
        // retained state without unlocking the story, editing flags or copying
        // any of the returned scripts into the test suite.
        let registry = SaoriRegistry(hostedUnder: master)
        defer { registry.unloadAll() }
        let builtin = try registry.loadModule(named: "saori/yaya.dll")
        let names = ["UTF-8", "UTF8", "utf_8", "utf8", "utf-8", "UTF8N", "cp65001",
                     "ShiftJIS", "sjis", "EUC-JP", "GB2312", "ISO-2022-JP", "default", "invalid"]
        let strings = [
            ["A", "0"], ["桜", "0"], ["日本語", "1"], ["桜", "2"], ["ｶﾅ", "2"],
            ["中文", "3"], ["中文", "4"], ["桜", "6"], ["A桜A鈴", "6"],
            ["ｶﾅ", "6"], ["日ｶﾅ本", "6"], ["桜", "125"]
        ]
        let probes = names.map { ["CHARSETTEXTTOID", $0] } + strings.map { ["GETSTRBYTES"] + $0 }
        for probe in probes {
            let expected = try #require(try call(probe).headerValue("Result"))
            let actual = try #require(try call(probe, using: builtin).headerValue("Result"))
            #expect(actual == expected, "SAORI encoding \(probe)")
        }
        let steps = [
            ["lightsout.displayFirstMenu", "0", "120", "9", "", "", "ライツアウト", "12"],
            ["lightsout.initializeQuestionData", "0"],
            ["lightsout.startPlayerAnswer"],
            ["lightsout.selectcell", "0"],
            ["lightsout.selectcell", "0"],
            ["lightsout.initializeQuestionData", "0"],
            ["lightsout.selectQuestionData", "1"],
            ["lightsout.startPlayerAnswer"],
            ["lightsout.selectcell", "1"],
            ["lightsout.redisplayFirstMenu"]
        ]
        var replies = [String]()
        for step in steps {
            let expected = try call(step)
            let actual = try call(step, using: builtin)
            try #require(expected.statusCode == 200 && actual.statusCode == 200)
            let reference = try #require(expected.headerValue("Result"))
            let script = try #require(actual.headerValue("Result"))
            try #require(!reference.isEmpty && script.utf8.elementsEqual(reference.utf8), "SAORI step \(step[0])")
            replies.append(script)
        }
        #expect(replies[0].contains("lightsout.initializeQuestionData"))
        #expect(replies[2].contains("lightsout.selectcell"))
        #expect(replies[3].contains("lightsout.restart"))
        #expect(replies[2] != replies[3] && replies[3] != replies[4])
        #expect(replies[1] == replies[5] && replies[2] != replies[7])
        #expect(replies[0] == replies[9])
    }
}
