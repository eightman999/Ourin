import AppKit
import Testing
@testable import Ourin

struct InputMonitorRoutingTests {
    @Test func mouseEventsOutsideGhostWindowsAreNotDispatched() {
        for type: NSEvent.EventType in [.mouseMoved, .scrollWheel, .leftMouseDown, .leftMouseUp, .rightMouseDragged] {
            for identifier: String? in [nil, "settings", "GhostCharacterWindow", "OtherApp"] {
                #expect(!InputMonitor.shouldDispatchLocalEvent(type, windowIdentifier: identifier))
            }
        }
    }
    @Test func ghostAndBalloonMouseEventsKeepTheirRouting() {
        for type: NSEvent.EventType in [.mouseMoved, .scrollWheel, .leftMouseDown, .leftMouseUp, .rightMouseDragged] {
            for identifier in ["GhostCharacterWindow_0", "GhostCharacterWindow_1", "GhostBalloonWindow_0"] {
                #expect(InputMonitor.shouldDispatchLocalEvent(type, windowIdentifier: identifier))
            }
        }
    }
    @Test func localKeyboardAndModifierEventsKeepTheirRouting() {
        for type: NSEvent.EventType in [.keyDown, .keyUp, .flagsChanged] {
            #expect(InputMonitor.shouldDispatchLocalEvent(type, windowIdentifier: nil))
            #expect(InputMonitor.shouldDispatchLocalEvent(type, windowIdentifier: "settings"))
        }
    }
}

extension InputMonitorRoutingTests {
    @MainActor
    private final class MouseFixture {
        let monitor = InputMonitor(center: NotificationCenter())
        let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var events: [ShioriEvent] = []
        var timestamp: TimeInterval = 10

        init() {
            manager.animationEngine.loadAnimations(surfaceID: 0, content: """
                surface0
                {
                collision0,10,20,30,40,Head
                collision1,50,20,70,40,Hand
                }
                """)
            for scope in 0...1 {
                manager.characterWindows[scope] = makeWindow("GhostCharacterWindow_\(scope)")
                manager.characterViewModels[scope] = CharacterViewModel()
            }
            monitor.startKeyboardMonitoring { [weak self] event in self?.events.append(event) }
        }

        func makeWindow(_ identifier: String) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 100, height: 100),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.identifier = NSUserInterfaceItemIdentifier(identifier)
            window.isReleasedWhenClosed = false
            return window
        }

        func send(_ x: CGFloat, _ type: NSEvent.EventType = .mouseMoved, scope: Int = 0,
                  window: NSWindow? = nil, clicks: Int = 1, button: Int = 2, wheel: Int = 0) throws {
            let target = try #require(window ?? manager.characterWindows[scope])
            timestamp += 0.02
            if type == .otherMouseDown || type == .otherMouseUp || type == .scrollWheel {
                let point = NSPoint(x: x, y: 70)
                let event = try #require(TestGhostFixture.pointerEvent(in: target, at: point, timestamp: timestamp,
                                                                       type: type, button: button, wheel: wheel))
                try #require(event.window === target && event.locationInWindow == point)
                if type == .scrollWheel {
                    try #require(event.scrollingDeltaY == CGFloat(wheel))
                } else {
                    try #require(event.buttonNumber == button)
                }
                monitor.handleLocalMouseEvent(event, manager: manager)
                return
            }
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 70),
                                                       modifierFlags: [], timestamp: timestamp,
                                                       windowNumber: target.windowNumber, context: nil,
                                                       eventNumber: 1, clickCount: clicks, pressure: 1))
            #expect(event.window === target)
            monitor.handleLocalMouseEvent(event, manager: manager)
        }
    }

    @MainActor @Test func windowAndCollisionBoundariesAreIndependent() throws {
        let f = MouseFixture()
        defer { f.monitor.stop() }
        try f.send(1)
        try f.send(20)
        try f.send(21)
        try f.send(60)
        try f.send(80)
        try f.send(20, scope: 1)
        try f.send(22, scope: 1)
        try f.send(99, window: f.makeWindow("settings"))
        let edges = f.events.filter { $0.id != .OnMouseMove }
        #expect(edges.map(\.id) == [.OnMouseEnterAll, .OnMouseEnter, .OnMouseLeave, .OnMouseEnter,
                                  .OnMouseLeave, .OnMouseLeaveAll, .OnMouseEnterAll, .OnMouseEnter,
                                  .OnMouseLeave, .OnMouseLeaveAll])
        #expect(edges.map { $0.params["Reference4"] } == ["", "Head", "Head", "Hand", "Hand", "", "Head", "Head", "Head", "Head"])
        #expect(edges.allSatisfy { $0.params["Reference2"] == "0" && $0.params["Reference5"] == "0" && $0.params["Reference6"] == "mouse" })
        #expect(edges.last?.params["Reference0"] == "22")
        #expect(edges.last?.params["Reference1"] == "30")
        #expect(edges.last?.params["Reference3"] == "1")
        #expect(f.events.filter { $0.id == .OnMouseMove }.count == 7)
    }

    @MainActor @Test func draggingTheWindowKeepsDragEventsWithoutGeneratingAClick() throws {
        let f = MouseFixture()
        defer { f.monitor.stop() }
        let window = try #require(f.manager.characterWindows[0])
        try f.send(20, .leftMouseDown)
        try f.send(60, .leftMouseDragged)
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 40, y: window.frame.minY))
        try f.send(20, .leftMouseUp)
        let ids = f.events.map(\.id)
        #expect(ids.contains(.OnMouseDragStart) && ids.contains(.OnMouseDragEnd))
        #expect(!ids.contains(.OnMouseClick))
        try f.send(20, .leftMouseDown)
        try f.send(20, .leftMouseUp)
        #expect(f.events.filter { $0.id == .OnMouseClick }.count == 1)
    }

    @MainActor @Test func doubleClickUsesEventTimesAndTransformedCollision() throws {
        let f = MouseFixture()
        defer { f.monitor.stop() }
        f.manager.characterViewModels[0]?.scaleX = 2
        f.manager.characterViewModels[0]?.serikoMoveOffset = CGPoint(x: 5, y: 0)
        for count in 1...2 {
            try f.send(80, .leftMouseDown, clicks: count)
            try f.send(80, .leftMouseUp, clicks: count)
        }
        #expect(f.events.map(\.id) == [.OnMouseEnterAll, .OnMouseEnter, .OnMouseDown, .OnMouseUp,
                                     .OnMouseClick, .OnMouseDown, .OnMouseUp, .OnMouseClick, .OnMouseDoubleClick])
        let double = try #require(f.events.first { $0.id == .OnMouseDoubleClick })
        #expect((0...6).map { double.params["Reference\($0)"] } == ["80", "30", "0", "0", "Hand", "0", "mouse"])
        f.timestamp += NSEvent.doubleClickInterval + 1
        try f.send(80, .leftMouseDown)
        try f.send(80, .leftMouseUp)
        #expect(f.events.filter { $0.id == .OnMouseDoubleClick }.count == 1)
    }

    @MainActor @Test func middleClickUsesExtendedNamesBeforeLegacyButtonNumbers() throws {
        let f = MouseFixture()
        defer { f.monitor.stop() }
        try f.send(60, .otherMouseDown)
        try f.send(60, .otherMouseUp)
        let events = f.events.filter { $0.id != .OnMouseEnter && $0.id != .OnMouseEnterAll }
        #expect(events.map(\.id) == [.OnMouseDownEx, .OnMouseDown, .OnMouseUpEx, .OnMouseUp, .OnMouseClickEx, .OnMouseClick])
        #expect(events.map { $0.params["Reference5"] } == ["middle", "2", "middle", "2", "middle", "2"])
        #expect(events.allSatisfy { $0.params["Reference4"] == "Hand" && $0.params["Reference6"] == "mouse" })
    }

    @MainActor @Test func sideButtonsNeverTriggerAnOrdinaryClick() throws {
        let f = MouseFixture()
        defer { f.monitor.stop() }
        for button in [3, 4] {
            try f.send(60, .otherMouseDown, button: button)
            try f.send(60, .otherMouseUp, button: button)
        }
        try f.send(60, .otherMouseDown, button: 3)
        try f.send(60, .otherMouseUp, button: 4)
        let sent = Array(f.events.dropFirst(2))
        #expect(sent.map(\.id) == [.OnMouseDownEx, .OnMouseUpEx, .OnMouseClickEx,
                                  .OnMouseDownEx, .OnMouseUpEx, .OnMouseClickEx, .OnMouseDownEx, .OnMouseUpEx])
        #expect(sent.map { $0.params["Reference5"] } ==
                ["xbutton1", "xbutton1", "xbutton1", "xbutton2", "xbutton2", "xbutton2", "xbutton1", "xbutton2"])
    }

    @MainActor @Test func wheelDeltaAndExtendedClicksKeepTheirCollision() throws {
        let f = MouseFixture()
        defer { f.monitor.stop() }
        f.monitor.startInputMonitoring { [weak f] event in
            f?.events.append(event)
            return [.OnMouseDownEx, .OnMouseClickEx, .OnMouseMultipleClickEx].contains(event.id)
        }
        for delta in [-1, -1, 2] { try f.send(60, .scrollWheel, wheel: delta) }
        let wheel = f.events.filter { $0.id == .OnMouseWheel }
        #expect(wheel.map { $0.params["Reference2"] } == ["-1", "-1", "2"])
        #expect(wheel.allSatisfy { $0.params["Reference4"] == "Hand" && $0.params["Reference5"] == "0" })
        for _ in 0..<3 {
            try f.send(60, .otherMouseDown)
            try f.send(60, .otherMouseUp)
        }
        let clicks = f.events.filter { $0.id.rawValue.contains("Click") }
        #expect(clicks.map(\.id) == [.OnMouseClickEx, .OnMouseClickEx, .OnMouseDoubleClickEx, .OnMouseMultipleClickEx])
        #expect(clicks.allSatisfy { $0.params["Reference5"] == "middle" && $0.params["Reference4"] == "Hand" })
        #expect(clicks.last?.params["Reference7"] == "3")
    }

    @MainActor @Test func suppressedAndUnownedInputCannotPrimeClicksOrEnter() throws {
        let f = MouseFixture()
        defer { f.monitor.stop() }
        try f.send(20, window: f.makeWindow("GhostCharacterWindow_0"))
        f.manager.timeCriticalActive = true
        try f.send(20)
        try f.send(20, .leftMouseDown)
        try f.send(20, .leftMouseUp)
        #expect(f.events.isEmpty)
        f.manager.timeCriticalActive = false
        try f.send(20, .leftMouseDown)
        try f.send(20, .leftMouseUp)
        try f.send(20, .leftMouseDown, scope: 1)
        try f.send(20, .leftMouseUp, scope: 1)
        #expect(f.events.prefix(2).map(\.id) == [.OnMouseEnterAll, .OnMouseEnter])
        #expect(f.events.filter { $0.id == .OnMouseClick }.count == 2)
        #expect(!f.events.contains { $0.id == .OnMouseDoubleClick })
        let balloon = f.makeWindow("GhostBalloonWindow_1")
        f.manager.balloonWindows[1] = balloon
        try f.send(20, window: balloon)
        #expect(f.events.suffix(3).map(\.id) == [.OnMouseLeave, .OnMouseLeaveAll, .OnMouseMove])
        #expect(f.events.last?.params["Reference3"] == "1")
    }
}
