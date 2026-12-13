import AppKit
import Testing
@testable import Ourin

@Suite(.serialized)
@MainActor
struct GamepadCompatibilityTests {
    @Test func aliasesRepeatAndDisconnectOrder() {
        let pad = KeyboardGamepad()
        let connect = pad.command(["gamepad", "keyassign", "space", "a"], security: .local)
        #expect(connect.first?.id == .OnGamepadConnected)
        #expect(connect.first?.params == ["Reference0": "4", "Reference1": "keyboard"])
        #expect(pad.command(["gamepad", "keyassign", "z", "A"], security: .local).isEmpty)
        let down = pad.key(32, down: true)
        #expect(down.first?.params == ["Reference0": "4", "Reference1": "A", "Reference2": "keyboard"])
        #expect(pad.key(32, down: true).isEmpty)
        #expect(pad.key(90, down: true).isEmpty)
        #expect(pad.key(32, down: false).isEmpty)
        let clear = pad.command(["gamepad", "keyclear"], security: .local)
        #expect(clear.map { $0.id } == [.OnGamepadButtonUp, .OnGamepadDisconnected])
        #expect(!pad.connected)
        #expect(pad.releaseAll().isEmpty)
    }

    @Test func oppositeKeysAndTriggers() {
        let pad = KeyboardGamepad()
        for (key, target) in [("W", "leftsticky+"), ("s", "LeftStickY-"), ("0", "RightTrigger+")] {
            _ = pad.command(["gamepad", "keyassign", key, target], security: .local)
        }
        let up = pad.key(87, down: true)
        #expect(up.first?.id == .OnGamepadAxisMove)
        #expect(up.first?.params == ["Reference0": "4", "Reference1": "LeftStickY", "Reference2": "32767",
                                    "Reference3": "1.0", "Reference4": "keyboard"])
        #expect(pad.key(83, down: true).first?.params["Reference2"] == "0")
        #expect(pad.key(87, down: false).first?.params["Reference2"] == "-32767")
        #expect(pad.isAssigned(48) && pad.isAssigned(96))
        #expect(pad.key(96, down: true).first?.params["Reference2"] == "255")
        let releases = pad.releaseAll()
        #expect(releases.count == 2)
        #expect(releases.allSatisfy { $0.params["Reference3"] == "0.0" })
        #expect(pad.connected)
        _ = pad.command(["gamepad", "keyunassign", "vk:96"], security: .local)
        #expect(pad.isAssigned(48) && !pad.isAssigned(96))
    }

    @Test func modifierOverrideAndReplacement() {
        let pad = KeyboardGamepad()
        _ = pad.command(["gamepad", "keyassign", "control", "LB"], security: .local)
        #expect(pad.key(162, down: true).first?.params["Reference1"] == "LB")
        let swap = pad.command(["gamepad", "keyassign", "control-left", "RB"], security: .local)
        #expect(swap.map { $0.id } == [.OnGamepadButtonUp, .OnGamepadButtonDown])
        #expect(swap.map { $0.params["Reference1"] ?? "" } == ["LB", "RB"])
        #expect(pad.key(163, down: true).first?.params["Reference1"] == "LB")
        #expect(pad.command(["gamepad", "keyunassign", "control-left"], security: .local).first?.id == .OnGamepadButtonUp)
        #expect(pad.key(163, down: false).isEmpty)
        #expect(pad.key(162, down: false).first?.id == .OnGamepadButtonUp)
    }

    @Test func rejectsUntrustedAndInvalidAssignments() {
        let pad = KeyboardGamepad()
        for key in ["alt", "alt-left", "f10", "f11", "printscreen", "vk:18", "vk:121", "vk:91", "nonsense"] {
            #expect(pad.command(["gamepad", "keyassign", key, "A"], security: .local).isEmpty)
        }
        for target in ["RightStickX", "LeftTrigger-", "A+", "invalid"] {
            #expect(pad.command(["gamepad", "keyassign", "a", target], security: .local).isEmpty)
        }
        #expect(pad.command(["gamepad", "keyassign", "space", "A"], security: .external()).isEmpty)
        #expect(!pad.connected)
        _ = pad.command(["gamepad", "keyassign", "space", "A"], security: .local)
        #expect(pad.command(["gamepad", "keyclear"], security: .external()).isEmpty)
        #expect(pad.isAssigned(32))
    }

    @Test func speedKeyConflictAndReleaseArePerGhost() {
        let pad = KeyboardGamepad()
        pad.trackSpeedKey(163, down: true)
        #expect(pad.speedsUpText)
        _ = pad.command(["gamepad", "keyassign", "control-left", "X"], security: .local)
        #expect(!pad.speedsUpText)
        _ = pad.releaseAll()
        _ = pad.command(["gamepad", "keyclear"], security: .local)
        #expect(!pad.speedsUpText)
        pad.trackSpeedKey(32, down: true, setting: "space")
        #expect(pad.speedsUpText)
        pad.trackSpeedKey(32, down: false, setting: "space")
        #expect(!pad.speedsUpText)
    }

    @Test func physicalPadReferencesAndDeadZone() {
        let down = GamepadEvent.button(index: 2, name: "DPadUp", down: true)
        #expect(down.params == ["Reference0": "2", "Reference1": "DPadUp", "Reference2": "xinput"])
        let axis = GamepadEvent.axis(index: 0, name: "RightStickX", raw: -32768)
        #expect(axis.params == ["Reference0": "0", "Reference1": "RightStickX", "Reference2": "-32768",
                                "Reference3": "-1.0", "Reference4": "xinput"])
        var filter = GamepadAxisFilter()
        #expect(filter.sample(0.03, trigger: false) == nil)
        #expect(filter.sample(-1, trigger: false) == -32768)
        #expect(filter.sample(-0.999, trigger: false) == nil)
        #expect(filter.sample(0, trigger: false) == 0)
        #expect(filter.sample(1, trigger: true) == 255)
    }

    private final class Runtime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var requests: [(String, [String])] = []
        var notifyScript: String?
        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func request(method: String, id: String, headers: [String: String], refs: [String], timeout: TimeInterval) -> ShioriRuntimeResponse? {
            requests.append((id, refs))
            if method == "NOTIFY", let notifyScript {
                return .init(ok: true, status: 200, headers: ["valuenotify": notifyScript])
            }
            return .init(ok: true, status: 204)
        }
        func unload() { isLoaded = false }
    }

    @Test func cacheRestoresBindingsOnlyToSameRuntime() {
        let pad = KeyboardGamepad()
        let runtime = Runtime()
        _ = pad.command(["gamepad", "keyassign", "space", "DPadUp"], security: .local)
        _ = pad.key(32, down: true)
        #expect(pad.releaseAll().first?.id == .OnGamepadButtonUp)
        pad.suspend(runtime: runtime)
        #expect(KeyboardGamepad.restore(runtime: Runtime()) == nil)
        let restored = KeyboardGamepad.restore(runtime: runtime)
        #expect(restored === pad)
        #expect(restored?.key(32, down: true).first?.params["Reference1"] == "DPadUp")
        #expect(KeyboardGamepad.restore(runtime: runtime) == nil)
    }

    @Test func appKitKeysPassThroughMonitorAndReleaseOnFocusLoss() throws {
        let bridge = EventBridge.shared
        let manager = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-gamepad-monitor"))
        let runtime = Runtime()
        manager.shioriRuntime = runtime
        manager.eventToken = bridge.register(runtime: runtime, ghostManager: manager)
        let center = NotificationCenter()
        let monitor = InputMonitor(center: center)
        monitor.startKeyboardMonitoring { bridge.dispatch($0) }
        defer { monitor.stop(); _ = manager.shutdown() }

        // AppKit window and events, but no activation, system-wide injection or real user typing.
        let window = GhostInputWindow(contentRect: NSRect(x: 0, y: 0, width: 32, height: 32),
                                      styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("GhostCharacterWindow_0")
        manager.characterWindows[0] = window
        let settings = NSWindow()
        func key(_ type: NSEvent.EventType, repeatKey: Bool = false, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, characters: "w", charactersIgnoringModifiers: "w",
                                          isARepeat: repeatKey, keyCode: 0x0D))
        }
        let down = try key(.keyDown)
        let repeated = try key(.keyDown, repeatKey: true)
        let up = try key(.keyUp)
        let shortcut = try key(.keyDown, flags: .command)
        #expect(down.window === window)
        manager.initializeKeyboardGamepad(.init(ok: true, status: 200, headers: [
            "ValueNotify": #"\![gamepad,keyassign,w,DPadUp]"#
        ]))
        var changes: [String] {
            runtime.requests.filter { $0.0.hasPrefix("OnGamepadButton") }.map { $0.0 }
        }
        #expect(monitor.handleLocalKeyEvent(down, activeWindow: nil) != nil)
        #expect(monitor.handleLocalKeyEvent(down, activeWindow: settings) != nil)
        #expect(monitor.handleLocalKeyEvent(shortcut, activeWindow: window) != nil)
        #expect(changes.isEmpty)
        #expect(monitor.handleLocalKeyEvent(down, activeWindow: window) == nil)
        #expect(monitor.handleLocalKeyEvent(repeated, activeWindow: window) == nil)
        #expect(changes == ["OnGamepadButtonDown"])
        #expect(runtime.requests.first { $0.0 == "OnGamepadButtonDown" }?.1 == ["4", "DPadUp", "keyboard"])
        #expect(monitor.handleLocalKeyEvent(up, activeWindow: window) == nil)
        #expect(changes == ["OnGamepadButtonDown", "OnGamepadButtonUp"])
        #expect(!runtime.requests.contains { $0.0 == "OnKeyPress" || $0.0.hasPrefix("OnMouse") })

        _ = monitor.handleLocalKeyEvent(down, activeWindow: window)
        center.post(name: NSWindow.didBecomeKeyNotification, object: settings)
        #expect(changes.count == 4 && changes.last == "OnGamepadButtonUp")
        _ = monitor.handleLocalKeyEvent(repeated, activeWindow: window)
        _ = monitor.handleLocalKeyEvent(up, activeWindow: window)
        #expect(changes.count == 4)
        _ = monitor.handleLocalKeyEvent(down, activeWindow: window)
        center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        #expect(changes.count == 6 && changes.last == "OnGamepadButtonUp")
        manager.initializeKeyboardGamepad(.init(ok: true, status: 200, headers: [
            "ValueNotify": #"\![gamepad,keyunassign,w]"#
        ]))
        #expect(monitor.handleLocalKeyEvent(down, activeWindow: window) != nil)
        #expect(runtime.requests.last?.0 == "OnKeyPress")
        #expect(Array(runtime.requests.last?.1.prefix(3) ?? []) == ["w", "87", "1"])
        #expect(changes.count == 6)
    }

    @Test func focusedGhostRoutesToEachRegisteredPadAndSuppressesOnlyAssignedKey() async throws {
        let bridge = EventBridge.shared
        let first = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-gamepad-first"))
        let second = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-gamepad-second"))
        let a = Runtime(), b = Runtime()
        first.shioriRuntime = a
        second.shioriRuntime = b
        first.eventToken = bridge.register(runtime: a, ghostManager: first)
        second.eventToken = bridge.register(runtime: b, ghostManager: second)
        defer { _ = first.shutdown(); _ = second.shutdown() }
        first.setupCharacterWindow(for: 0)
        let window = try #require(first.characterWindows[0])
        #expect(window.canBecomeKey)
        first.initializeKeyboardGamepad(.init(ok: true, status: 200, headers: ["ValueNotify": #"\![gamepad,keyassign,w,A]"#],
                                              value: #"\![gamepad,keyassign,w,X]"#))
        #expect(a.requests.last?.0 == "OnGamepadConnected")
        #expect(bridge.routeGamepadKey(87, down: true, window: window))
        #expect(a.requests.last?.1 == ["4", "A", "keyboard"])
        #expect(!b.requests.contains { $0.0 == "OnGamepadButtonDown" })
        bridge.dispatch(ShioriEvent(id: .OnKeyPress, params: ["Reference0": "w", "Reference1": "87"]))
        #expect(!a.requests.contains { $0.0 == "OnKeyPress" })
        #expect(b.requests.last?.0 == "OnKeyPress")
        _ = bridge.routeGamepadKey(87, down: false, window: window)
        #expect(a.requests.last?.0 == "OnGamepadButtonUp")
        second.runTranslatedScript(#"\![gamepad,keyassign,w,B]"#)
        let deadline = Date().addingTimeInterval(5)
        while !second.keyboardGamepad.connected, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(second.keyboardGamepad.connected)
        #expect(bridge.routeGamepadKey(87, down: true, window: window))
        #expect(b.requests.last?.1 == ["4", "B", "keyboard"])
        bridge.releaseGamepadKeys()
        #expect(b.requests.last?.0 == "OnGamepadButtonUp")
        #expect(!bridge.routeGamepadKey(87, down: true, window: NSWindow()))
        b.notifyScript = #"\![gamepad,keyclear]"#
        bridge.notify(.OnNotifySelfInfo, to: second, security: .external())
        #expect(second.keyboardGamepad.connected)
        bridge.notify(.OnNotifySelfInfo, to: second)
        #expect(b.requests.last?.0 == "OnGamepadDisconnected")
        #expect(!second.keyboardGamepad.connected)
        b.notifyScript = nil
        _ = second.keyboardGamepad.command(["gamepad", "keyassign", "q", "A"], security: .local)
        second.shioriRuntime = nil
        #expect(!second.keyboardGamepad.connected)
    }
}
