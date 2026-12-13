import AppKit
import Testing
@testable import Ourin

@MainActor
@Suite(.serialized, .eventBridgeIsolated)
struct GhostInteractionCompatibilityTests {
    @Test func plainAndFormattedMenuChoicesStayInTheBalloon() async throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        manager.runTranslatedScript(
            #"\0\![set,timerinterval,0]\__q[OnPick,open]\_l[5,10]開く\__q\__q[OnPick,change,1]変更\__q\q[戻る,OnBack]\e"#)
        try await waitUntil { !manager.hasPendingScriptPlayback && manager.inlineChoiceIndices.count == 3 }
        #expect(manager.inlineChoiceIndices == [0, 1, 2])
        let anchors = manager.getBalloonVM(for: 0).anchors
        #expect(anchors.map(\.text) == ["開く", "変更", "戻る"])
        #expect(anchors.map(\.choiceIndex) == [0, 1, 2])
        try #require(manager.pendingChoices.count == 3)
        guard case .event("OnPick", let refs) = manager.pendingChoices[1].action else {
            Issue.record("Lost the event for a text-only range")
            return
        }
        #expect(refs == ["change", "1"])
        manager.cancelInlineChoices()
    }

    @Test func appendedPluginRepliesKeepTheirOwnChoicesAndDeferredLinks() async throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        // Append both scripts before the first anchor has reached the screen.
        manager.runPluginScript(#"\0\_w[80]\_a[OnA]リンクA\_a\q[選択A,OnChoose]"#,
                                options: ["notranslate"], originPluginID: "first")
        manager.runPluginScript(#"\_a[OnB]リンクB\_a\__q[OnChoose]選択B\__q"#,
                                options: ["nobreak", "notranslate"], originPluginID: "second")
        try await waitUntil { !manager.hasPendingScriptPlayback && manager.inlineChoiceIndices.count == 2 }
        let vm = manager.getBalloonVM(for: 0)
        #expect(manager.pendingChoices.map(\.originPluginID) == ["first", "second"])
        #expect(vm.anchors.map(\.text) == ["リンクA", "選択A", "リンクB", "選択B"])
        #expect(vm.anchors.map(\.originPluginID) == ["first", "first", "second", "second"])
        vm.clearCharacters(1, start: 0)
        #expect(vm.anchors.map(\.originPluginID) == ["first", "first", "second", "second"])
        manager.runTranslatedScript(#"\0\q[通常の選択,OnChoose]"#)
        try await waitUntil { !manager.hasPendingScriptPlayback && manager.inlineChoiceIndices.count == 1 }
        let own = try #require(manager.pendingChoices.first)
        #expect(!own.pluginOrigin && own.originPluginID == nil)
    }

    private struct Call: Equatable {
        let method: String
        let id: String
        let refs: [String]
    }

    private final class Runtime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var calls: [Call] = []
        var displayEvents: [Call] = []
        var shellEvents: [(id: String, security: ShioriSecurityContext)] = []
        var inputEvents: [String] = []
        var mouseReplies: [String: ShioriRuntimeResponse] = [:]
        var choiceReply = ShioriRuntimeResponse(ok: true, status: 204)
        var timedReply: String?
        var timerCalls: [Call] = []
        var translated: [String] = []

        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() { isLoaded = false }

        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            if ["OnNotifyShellInfo", "OnNotifyDressupInfo", "OnShellChanged"].contains(id) {
                shellEvents.append((id, .init(level: headers["SecurityLevel"] ?? "", origin: headers["SecurityOrigin"])))
            }
            switch id {
            case "OnSecondChange", "OnMinuteChange", "OnHourTimeSignal", "OnIdle":
                timerCalls.append(Call(method: method, id: id, refs: refs))
                if let timedReply { return .init(ok: true, status: 200, value: timedReply) }
            case "hwnd", "uniqueid", "capability", "basewareversion", "OnNotifySelfInfo",
                 "OnNotifyShellInfo", "OnNotifyBalloonInfo", "OnChoiceSelectEx", "OnChoiceSelect":
                calls.append(Call(method: method, id: id, refs: refs))
            case "OnSurfaceChange", "OnSurfaceRestore", "OnWindowStateMinimize", "OnWindowStateRestore",
                 "OnDressupChanged", "OnNotifyDressupInfo", "OnSurfacesReloaded", "OnAnimationFinished":
                displayEvents.append(Call(method: method, id: id, refs: refs))
            case "OnKeyDown", "OnKeyPress", "OnKeyUp", "OnMouseEnterAll", "OnMouseMove", "OnMouseLeaveAll":
                inputEvents.append(id)
            case "OnMouseDown", "OnMouseDownEx", "OnMouseUp", "OnMouseUpEx", "OnMouseClick", "OnMouseClickEx":
                calls.append(Call(method: method, id: id, refs: refs))
                if let reply = mouseReplies[id] { return reply }
            case "OnTranslate":
                if let script = refs.first { translated.append(script) }
            default: break
            }
            if id == "OnChoiceSelectEx" { return choiceReply }
            return .init(ok: true, status: 204)
        }
    }

    private func withPair(_ check: (GhostManager, Runtime, Runtime, GhostManager) async throws -> Void) async throws {
        let suite = "Ourin.GhostInteraction.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func register(_ runtime: Runtime) throws -> GhostManager {
            let url = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let manager = GhostManager(ghostURL: url)
            manager.sessionDefaults = defaults
            manager.balloonSelectionDefaults = defaults
            manager.usageStore = RateOfUseStore(defaults: defaults)
            manager.resourceManager = ResourceManager(defaults: defaults)
            manager.shioriRuntime = runtime
            manager.eventToken = EventBridge.shared.register(runtime: runtime, ghostManager: manager)
            return manager
        }

        let own = Runtime(), other = Runtime()
        let manager = try register(own)
        defer { _ = manager.shutdown() }
        let second = try register(other)
        defer { _ = second.shutdown() }
        try await check(manager, own, other, second)
    }

    @Test func pointerAndKeyEventsUseTheWindowIdentityAcrossGhosts() async throws {
        try await withPair { manager, own, other, second in
            let monitor = InputMonitor(center: NotificationCenter())
            monitor.startKeyboardMonitoring { EventBridge.shared.dispatch($0) }
            defer { monitor.stop() }
            @MainActor func window(_ owner: GhostManager) -> GhostInputWindow {
                let window = GhostInputWindow(contentRect: NSRect(x: 0, y: 0, width: 48, height: 48),
                                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.identifier = NSUserInterfaceItemIdentifier("GhostCharacterWindow_0")
                owner.characterWindows[0] = window
                owner.characterViewModels[0] = CharacterViewModel()
                return window
            }
            let a = window(manager), b = window(second)
            for (owner, panel) in [(manager, a), (second, b)] {
                let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 4, y: 4),
                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 0, pressure: 0))
                monitor.handleLocalMouseEvent(event, manager: owner)
            }
            #expect(own.inputEvents == ["OnMouseEnterAll", "OnMouseMove", "OnMouseLeaveAll"])
            #expect(other.inputEvents == ["OnMouseEnterAll", "OnMouseMove"])
            let settings = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
            settings.isReleasedWhenClosed = false
            defer { settings.close() }
            for (source, focus) in [(settings, settings), (a, b), (a, a)] {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    let key = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                        timestamp: 0, windowNumber: source.windowNumber, context: nil,
                        characters: "m", charactersIgnoringModifiers: "m", isARepeat: false, keyCode: 0x2E))
                    _ = monitor.handleLocalKeyEvent(key, activeWindow: focus)
                }
            }
            #expect(own.inputEvents.filter { $0.hasPrefix("OnKey") } == ["OnKeyDown", "OnKeyPress", "OnKeyUp"])
            #expect(other.inputEvents == ["OnMouseEnterAll", "OnMouseMove"])
        }
    }

    @Test(arguments: ["OnMouseUpEx", "OnMouseUp", "OnMouseClickEx", "legacy", "error"])
    func onlyUnansweredMouseEventsFallBackOnTheOwner(_ answer: String) async throws {
        try await withPair { manager, own, other, _ in
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 100, height: 100),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.identifier = NSUserInterfaceItemIdentifier("GhostCharacterWindow_0")
            window.isReleasedWhenClosed = false
            manager.characterWindows[0] = window
            manager.characterViewModels[0] = CharacterViewModel()
            let monitor = InputMonitor(center: NotificationCenter())
            monitor.startInputMonitoring { EventBridge.shared.dispatchInput($0) }
            defer { monitor.stop() }
            let expectedLast: String
            if answer == "legacy" {
                own.mouseReplies["OnMouseClickEx"] = .init(ok: true, status: 200, value: "0")
                expectedLast = "OnMouseClick"
            } else if answer == "error" {
                own.mouseReplies["OnMouseUpEx"] = .init(ok: false, status: 500)
                expectedLast = "OnMouseUpEx"
            } else {
                own.mouseReplies[answer] = .init(ok: true, status: 200, value: #"\0\e"#)
                expectedLast = answer
            }
            for (index, type) in [NSEvent.EventType.otherMouseDown, .otherMouseUp].enumerated() {
                let event = try #require(TestGhostFixture.pointerEvent(in: window, at: NSPoint(x: 10, y: 80),
                                                                       timestamp: Double(index) / 10 + 1, type: type))
                _ = monitor.handleLocalMouseEvent(event, manager: manager)
            }
            let ids = ["OnMouseDownEx", "OnMouseDown", "OnMouseUpEx", "OnMouseUp", "OnMouseClickEx", "OnMouseClick"]
            let end = try #require(ids.firstIndex(of: expectedLast))
            #expect(own.calls == ids[...end].map { id in
                Call(method: "GET", id: id, refs: ["10", "20", "0", "0", "", id.hasSuffix("Ex") ? "middle" : "2", "mouse"])
            })
            #expect(other.calls.isEmpty)
        }
    }

    @Test func surfaceAndWindowEventsStayWithTheirOwner() async throws {
        try await withPair { manager, own, other, _ in
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 32, height: 32),
                                  styleMask: .borderless, backing: .buffered, defer: true)
            window.identifier = NSUserInterfaceItemIdentifier("GhostCharacterWindow_0")
            window.isReleasedWhenClosed = false
            manager.characterWindows[0] = window
            let vm = CharacterViewModel()
            vm.currentSurfaceID = 4
            manager.characterViewModels[0] = vm
            manager.characterViewModels[1] = CharacterViewModel()
            manager.characterViewModels[1]?.currentSurfaceID = 10
            manager.pendingWindowStateReasons[0] = "user"
            manager.characterWindowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
            manager.characterWindowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
            await withCheckedContinuation { continuation in
                manager.updateSurface(id: -1) { continuation.resume() }
            }
            #expect(manager.localEventTimers["surface-restore"] == nil)
            #expect(own.displayEvents == [
                Call(method: "NOTIFY", id: "OnWindowStateMinimize", refs: ["user", "GhostCharacterWindow_0"]),
                Call(method: "NOTIFY", id: "OnWindowStateRestore", refs: ["system", "GhostCharacterWindow_0"]),
                Call(method: "NOTIFY", id: "OnSurfaceChange", refs: ["-1", "10", "0,-1"])
            ])
            #expect(other.displayEvents.isEmpty)
        }
    }

    @Test func restoreIsPerTalkAfterTheLastBalloonAndUsesCurrentSurfaces() async throws {
        try await withPair { manager, own, other, _ in
            manager.characterViewModels[0] = CharacterViewModel()
            manager.characterViewModels[1] = CharacterViewModel()
            manager.runTranslatedScript(#"\0\![set,balloontimeout,3000]A\x[noclear]\1\![set,balloontimeout,8000]B\e"#)
            try await waitUntil { manager.pendingClick != nil }
            #expect(manager.localEventTimers["balloon-timeout-0"] == nil)
            #expect(manager.localEventTimers["surface-restore"] == nil)
            manager.onBalloonClicked(fromScope: 0)
            try await waitUntil { !manager.hasPendingScriptPlayback }
            let first = try #require(manager.localEventTimers["balloon-timeout-0"])
            let last = try #require(manager.localEventTimers["balloon-timeout-1"])
            let restore = try #require(manager.localEventTimers["surface-restore"])
            #expect(abs(last.fireDate.timeIntervalSince(first.fireDate) - 5) < 0.2)
            #expect(abs(restore.fireDate.timeIntervalSince(last.fireDate) - 15) < 0.2)
            first.fire()
            last.fire()
            #expect(own.displayEvents.isEmpty)
            manager.characterViewModels[0]?.currentSurfaceID = 5
            manager.characterViewModels[1]?.currentSurfaceID = 16
            restore.fire()
            restore.fire()
            #expect(own.displayEvents == [Call(method: "GET", id: "OnSurfaceRestore", refs: ["5", "16"])])
            #expect(other.displayEvents.isEmpty)
            #expect(manager.localEventTimers["surface-restore"] == nil)
        }
    }

    @Test func replacingTalkInvalidatesPendingRestoreAndChoicesRemainClickable() async throws {
        try await withPair { manager, own, other, _ in
            manager.runTranslatedScript(#"\0A\![set,balloontimeout,0]\e"#)
            try await waitUntil { !manager.hasPendingScriptPlayback }
            let old = try #require(manager.localEventTimers["surface-restore"])
            #expect(manager.localEventTimers["balloon-timeout-0"] == nil)
            #expect((12...15.1).contains(old.fireDate.timeIntervalSinceNow))
            manager.runTranslatedScript(#"\0B\q[Next,OnNext]\e"#)
            try await waitUntil { !manager.hasPendingScriptPlayback }
            #expect(!old.isValid)
            old.fire()
            #expect(manager.localEventTimers["surface-restore"] == nil)
            #expect(manager.localEventTimers["balloon-timeout-0"] == nil)
            #expect(manager.pendingChoices.count == 1)
            #expect(own.displayEvents.isEmpty && other.displayEvents.isEmpty)
        }
    }

    @Test func timeSignalsWaitForChoicesIndependentlyForEachGhost() async throws {
        try await withPair { manager, own, other, second in
            // An idle ghost may talk. A second ghost waiting for a choice must
            // continue receiving ticks with Reference3=0, even after \e.
            manager.runTranslatedScript(#"\0\![set,timerinterval,0]\q[設定,OnChoiceSelectEx,config]\e"#)
            try await waitUntil { manager.inlineChoiceIndices.count == 1 && !manager.hasPendingScriptPlayback }
            let choice = try #require(manager.getBalloonVM(for: 0).anchors.first)
            own.timedReply = #"\0\![set,timerinterval,0]interruption\e"#
            other.timedReply = #"\0\![set,timerinterval,0]tick\e"#
            EventBridge.shared.notify(.OnSecondChange, params: ["Reference0": "10"])
            try await waitUntil { second.getBalloonVM(for: 0).text == "tick" && !second.hasPendingScriptPlayback }
            let busy = try #require(own.timerCalls.first)
            let free = try #require(other.timerCalls.first)
            #expect(busy.method == "NOTIFY" && busy.refs.dropFirst(3).first == "0")
            #expect(free.method == "GET" && free.refs.dropFirst(3).first == "1")
            #expect(manager.getBalloonVM(for: 0).text == "設定")
            #expect(manager.inlineChoiceIndices == [0])
            manager.onBalloonAnchorClicked(choice, fromScope: 0)
            #expect(own.calls == [Call(method: "GET", id: "OnChoiceSelectEx", refs: ["config"])])
            #expect(other.calls.isEmpty)
            EventBridge.shared.notify(.OnMinuteChange, params: ["Reference0": "10"])
            try await waitUntil { manager.getBalloonVM(for: 0).text == "interruption" }
            #expect(own.timerCalls.last?.method == "GET")
        }
    }

    @Test(arguments: [false, true])
    func replacementScriptsRemoveInvisibleChoicesAndTheirDeadline(plugin: Bool) async throws {
        try await withPair { manager, _, _, _ in
            let menu = #"\0\![set,timerinterval,0]\q[設定,OnConfig]\e"#
            manager.runTranslatedScript(menu)
            try await waitUntil { !manager.hasPendingScriptPlayback && manager.inlineChoiceIndices == [0] }
            #expect(!manager.canPlayTalkNow())
            manager.runTranslatedNotifyScript(#"\1\e"#)
            try await waitUntil { !manager.hasPendingScriptPlayback }
            #expect(manager.choiceSourceScript == menu)
            #expect(manager.inlineChoiceIndices == [0])
            let next = #"\0\![set,timerinterval,0]new\e"#
            if plugin { manager.runPluginScript(next, options: []) }
            else { manager.runTranslatedNotifyScript(next) }
            try await waitUntil { !manager.hasPendingScriptPlayback }
            #expect(manager.getBalloonVM(for: 0).text == "new")
            #expect(manager.pendingChoices.isEmpty)
            #expect(manager.inlineChoiceIndices.isEmpty && manager.inlineChoiceTimer == nil)
            #expect(manager.canPlayTalkNow())
        }
    }

    @Test func queuedTimerReplyYieldsToNewPlaybackEvenWhenItHasAlreadyEnded() async throws {
        try await withPair { manager, own, _, _ in
            own.timedReply = #"\0\![set,timerinterval,0]late\e"#
            EventBridge.shared.notify(.OnMinuteChange, params: ["Reference0": "10"])
            #expect(own.timerCalls.first?.method == "GET")
            // A user action starts a new script before the queued request plays.
            manager.runTranslatedScript(#"\0\![set,timerinterval,0]user\e"#)
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { c.resume() }
            }
            try await waitUntil { !manager.hasPendingScriptPlayback }
            #expect(manager.getBalloonVM(for: 0).text == "user")
        }
    }

    @Test(arguments: [true, false])
    func dressupEventsStayWithTheirOwner(request: Bool) async throws {
        try await withPair { manager, own, other, _ in
            let vm = CharacterViewModel()
            vm.dressupBindings["head"] = ["ribbon": "1"]
            manager.characterViewModels[0] = vm
            manager.dressupConfigurations = [
                .init(category: "head", parts: [.init(partName: "ribbon", surfaceID: 1, x: 0, y: 0, overlay: true)])
            ]
            manager.notifyDressupChanged(category: "head", part: "ribbon", value: "1", scope: 0,
                                         source: "user", requestResponse: request)
            manager.notifyDressupInfo(scope: 0, requestResponse: request)
            try await waitUntil { own.displayEvents.count >= 2 }
            let method = request ? "GET" : "NOTIFY"
            #expect(own.displayEvents == [
                Call(method: method, id: "OnDressupChanged", refs: ["0", "ribbon", "1", "head", "user"]),
                Call(method: method, id: "OnNotifyDressupInfo", refs: [["0", "head", "ribbon", "", "1", ""].joined(separator: "\u{1}")])
            ])
            #expect(other.displayEvents.isEmpty)
        }
    }

    @Test func shellReloadReplacesTheOwnersPartsBeforeShellChanged() async throws {
        try await withPair { manager, own, other, _ in
            let shell = try TestGhostFixture.makeShell(in: manager.ghostURL)
            let security = ShioriSecurityContext.external(origin: "https://example.org")
            for part in ["猫耳", "リボン"] {
                try """
                charset,UTF-8
                name,服
                sakura.bindgroup10.name,頭,\(part),head
                sakura.bindoption0.group,頭,multiple
                """.write(to: shell.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
                own.shellEvents.removeAll()
                own.displayEvents.removeAll()
                try #require(manager.switchShell(named: "master", security: security))
                #expect(own.shellEvents.map(\.id) == ["OnNotifyShellInfo", "OnNotifyDressupInfo", "OnShellChanged"])
                #expect(own.shellEvents.allSatisfy { $0.security == security })
                let record = ["0", "頭", part, "multiple", "0", "head"].joined(separator: "\u{1}")
                #expect(own.displayEvents.filter { $0.id == "OnNotifyDressupInfo" } == [
                    Call(method: "NOTIFY", id: "OnNotifyDressupInfo", refs: [record])
                ])
            }
            #expect(other.shellEvents.isEmpty)
        }
    }

    @Test func initializationUsesDisplayNamesAndTargetsOnlyTheOwner() async throws {
        try await withPair { manager, own, other, _ in
            func descriptor(_ relativePath: String, _ text: String, files: [String] = []) throws -> URL {
                let directory = manager.ghostURL.appendingPathComponent(relativePath, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try "charset,UTF-8\n\(text)\n".write(to: directory.appendingPathComponent("descript.txt"),
                                                    atomically: true, encoding: .utf8)
                // The catalogs inspect names only. No image decoding or external assets.
                for file in files { try Data().write(to: directory.appendingPathComponent(file)) }
                return directory
            }
            let master = try descriptor("ghost/master", "name,テストの二人\nsakura.name,春\nkero.name,冬")
            let dict = try #require(LegacyDescriptor.readDictionary(from: master.appendingPathComponent("descript.txt")))
            let config = try #require(GhostConfiguration.parse(from: dict))
            let shell = try descriptor("shell/outfit", "name,青い服",
                                       files: ["surface22.png", "surface3.png", "surface3@2x.png", "surface8.txt"])
            let balloon = try descriptor("balloon/blue", "name,青い空",
                                         files: ["balloons12.png", "balloons2.png", "balloonk5.png", "balloonk5.pna",
                                                 "balloons3.txt", "balloonc4.png", "arrow0.png"])
            manager.activeShellName = "outfit"
            manager.parsedSurfaceDefs = [7: .init(surfaceID: 7, animations: [:])]
            try #require(manager.activateBalloonDirectory(balloon))
            manager.sendInitializationNotifies(config: config)
            #expect(own.shellEvents.map(\.id) == ["OnNotifyShellInfo", "OnNotifyDressupInfo"])
            #expect(other.shellEvents.isEmpty)

            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            let shellPath = shell.path + "/", balloonPath = balloon.path + "/"
            let expected: [String: [String]] = [
                "hwnd": ["", ""],
                "uniqueid": [manager.sstpUniqueID],
                "capability": ["response", "nobreak", "communicate", "lock", "notify"],
                "basewareversion": [version, "Ourin"],
                "OnNotifySelfInfo": ["テストの二人", "春", "冬", "青い服", shellPath, "青い空", balloonPath],
                "OnNotifyShellInfo": ["青い服", shellPath, "3,7,22"],
                "OnNotifyBalloonInfo": ["青い空", balloonPath, "0:2,12 1:5"]
            ]
            for (id, refs) in expected {
                let calls = own.calls.filter { $0.id == id }
                #expect(calls == [Call(method: "NOTIFY", id: id, refs: refs)])
            }
            #expect(other.calls.isEmpty)
        }
    }

    @Test func balloonSurfaceListPreservesSecondScopeWhenFirstIsAbsent() {
        let files = ["balloonk9.png", "balloonk09.png", "balloons0.pna", "balloonk1.PNG", "balloonk.png"]
        #expect(GhostManager.balloonSurfaceList(files: files) == "1:1,9")
    }

    @Test(arguments: ["script", "204", "0"])
    func extendedChoiceFallsBackOnlyWhenUnanswered(_ reply: String) async throws {
        try await withPair { manager, own, other, _ in
            let script = #"\0\e"#
            if reply != "204" {
                own.choiceReply = .init(ok: true, status: 200, value: reply == "script" ? script : "0")
            }
            manager.performChoiceSelection(.init(title: "次へ", action: .event(id: "next", references: ["左", "", "右"]),
                                                 pluginOrigin: false, originPluginID: nil))
            var expected = [Call(method: "GET", id: "OnChoiceSelectEx", refs: ["次へ", "next", "左", "", "右"])]
            if reply != "script" {
                expected.append(Call(method: "GET", id: "OnChoiceSelect", refs: ["next"]))
            }
            #expect(own.calls == expected)
            #expect(own.translated == (reply == "script" ? [script] : []))
            #expect(other.calls.isEmpty)
        }
    }
}
