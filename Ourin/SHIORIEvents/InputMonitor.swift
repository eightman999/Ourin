// InputMonitor.swift
// キーボード・マウス入力を監視して SHIORI イベントへ変換する
import AppKit

final class InputMonitor {
    static let shared = InputMonitor()
    private let center: NotificationCenter

    init(center: NotificationCenter = .default) {
        self.center = center
    }

    private var local: Any?
    private var global: Any?
    private var focusObservers: [NSObjectProtocol] = []
    private var handler: ((ShioriEvent) -> Bool)?
    /// Called when a right-click (non-gesture) is detected on a ghost character window.
    /// The parameter is the screen-space click location.
    var rightClickMenuHandler: ((NSPoint) -> Void)?
    /// Called before normal click events are delivered for a ghost/balloon window.
    /// Returning true consumes the click (used by a lifecycle gesture such as
    /// OnVanishButtonHold). The window is included so multi-ghost sessions can
    /// route the gesture to the owning GhostManager instead of the primary one.
    var ghostClickHandler: ((NSWindow, [String: String], Int) -> Bool)?

    // Track mouse down events to detect clicks
    private var mouseDownLocation: CGPoint?
    private var mouseDownScreenLocation: CGPoint?
    private var mouseDownTime: TimeInterval?
    private weak var mouseDownWindow: NSWindow?
    private var mouseDownButton: NSEvent.EventType?
    private var lastClickLocation: CGPoint?
    private var lastClickTime: TimeInterval?
    private weak var lastClickWindow: NSWindow?
    private var lastClickButton: String?
    private var clickStreak: Int = 0
    private var gestureStartLocation: CGPoint?
    private var gestureLastLocation: CGPoint?
    private var dragStarted = false
    private var dragButton: String?
    private weak var pointerWindow: NSWindow?
    private var pointerParams: [String: String] = [:]
    private var hoverTimer: Timer?
    private var hoverParams: [String: String] = [:]
    private var keyPressCounts: [UInt16: Int] = [:]

    // \\![enter,selectrect] / \\![enter,selectmode,rect] state.
    private(set) var selectionModeActive = false
    private var selectionModeScope = 0
    private var selectionModeName = "rect"
    private var selectionStart: NSPoint?
    private var currentSelectionRect: CGRect?

    /// Separate from NSEvent monitor installation so focus transitions can be
    /// handled without observing mouse events from other applications.
    func startKeyboardMonitoring(handler: @escaping (ShioriEvent) -> Void) {
        startInputMonitoring { event in
            handler(event)
            return false
        }
    }

    /// The handler returns true when the event was consumed. Button release
    /// and click fallbacks must use the reply from this very same window.
    func startInputMonitoring(handler: @escaping (ShioriEvent) -> Bool) {
        self.handler = handler
        guard focusObservers.isEmpty else { return }
        focusObservers.append(center.addObserver(forName: NSApplication.didResignActiveNotification,
                                                  object: nil, queue: .main) { _ in
            EventBridge.shared.releaseGamepadKeys()
        })
        focusObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                  object: nil, queue: .main) { note in
            if !(note.object is GhostInputWindow) { EventBridge.shared.releaseGamepadKeys() }
        })
        focusObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification,
                                                  object: nil, queue: .main) { note in
            guard note.object is GhostInputWindow else { return }
            // Do not release between two ghost windows in the same application.
            DispatchQueue.main.async {
                if !(NSApp.keyWindow is GhostInputWindow) { EventBridge.shared.releaseGamepadKeys() }
            }
        })
    }

    /// 監視を開始し、イベント発生時にハンドラへ通知する
    func start(handler: @escaping (ShioriEvent) -> Void) {
        startWithReply { event in
            handler(event)
            return false
        }
    }

    func startWithReply(handler: @escaping (ShioriEvent) -> Bool) {
        startInputMonitoring(handler: handler)
        local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]) { [weak self] ev in
            guard let self = self else { return ev }
            if ev.type == .keyDown || ev.type == .keyUp || ev.type == .flagsChanged {
                // A nonactivating panel can hold keyboard focus while the
                // menu bar still belongs to another app. Only accept events
                // delivered directly to the local panel which has that focus.
                let keyWindow = NSApp.keyWindow
                let focusedPanel = keyWindow is GhostInputWindow && keyWindow?.isKeyWindow == true
                return self.handleLocalKeyEvent(ev, activeWindow: NSApp.isActive || focusedPanel ? keyWindow : nil)
            }
            return self.handleLocalMouseEvent(ev)
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .scrollWheel]) { [weak self] _ in
            // Never forward another application's position or modifiers.
            self?.leavePointerWindow()
        }
    }

    /// Shared by the AppKit monitor and synthetic in-process events. Only resolve
    /// collisions against the manager that owns this particular window.
    @discardableResult
    func handleLocalMouseEvent(_ ev: NSEvent, manager: GhostManager? = nil) -> NSEvent? {
        guard ev.type != .keyDown, ev.type != .keyUp, ev.type != .flagsChanged else { return ev }
        guard let window = ev.window, let id = window.identifier?.rawValue,
              Self.shouldDispatchLocalEvent(ev.type, windowIdentifier: id),
              let scope = Int(id.split(separator: "_").last ?? ""), scope >= 0 else {
            leavePointerWindow()
            return ev
        }
        let character = id.hasPrefix("GhostCharacterWindow_")
        let owner = manager ?? AppDelegate.resolve()?.allGhostManagers.first { $0.ownsInputWindow(window) }
        guard let owner, (character ? owner.characterWindows[scope] : owner.balloonWindows[scope]) === window else {
            leavePointerWindow()
            return ev
        }
        if owner.timeCriticalActive {
            // EventBridge also filters these events. Do not cache a suppressed
            // entry, otherwise the first movement after playback loses Enter.
            leavePointerWindow(notify: false)
            resetMouseTracking()
            return ev
        }
        let params = mouseParams(for: ev, window: window, scope: scope, manager: character ? owner : nil)
        if character {
            updatePointerRegion(window: window, params: params)
        } else {
            leavePointerWindow()
        }
        if selectionModeActive, handleSelectionModeEvent(ev) { return ev }

        switch ev.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            mouseDownWindow = window
            mouseDownLocation = ev.locationInWindow
            mouseDownScreenLocation = mouseScreenLocation(for: ev)
            mouseDownTime = ev.timestamp
            mouseDownButton = ev.type
            dragStarted = false
            dragButton = mouseButtonName(for: ev)
            if ev.type == .rightMouseDown {
                gestureStartLocation = ev.locationInWindow
                gestureLastLocation = ev.locationInWindow
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            if mouseDownWindow === window { dispatchDragEndIfNeeded(params) }
            let handled = dispatch(ev, mouse: params)
            if mouseDownWindow === window, let downLoc = mouseDownLocation,
               let screenDown = mouseDownScreenLocation, let downTime = mouseDownTime, let downButton = mouseDownButton {
                let upLoc = ev.locationInWindow
                let screenUp = mouseScreenLocation(for: ev)
                let duration = ev.timestamp - downTime
                // A moving character can keep the same local grab point
                // throughout a drag. Check pointer travel on the desktop too.
                if hypot(upLoc.x - downLoc.x, upLoc.y - downLoc.y) < 5,
                   hypot(screenUp.x - screenDown.x, screenUp.y - screenDown.y) < 5,
                   (0..<1).contains(duration),
                   dragButton == mouseButtonName(for: ev),
                   (downButton == .leftMouseDown && ev.type == .leftMouseUp) ||
                   (downButton == .rightMouseDown && ev.type == .rightMouseUp) ||
                   (downButton == .otherMouseDown && ev.type == .otherMouseUp) {
                    dispatchClick(ev, params: params, releaseHandled: handled)
                    if ev.type == .rightMouseUp && character {
                        rightClickMenuHandler?(window.convertPoint(toScreen: upLoc))
                    }
                }
                if ev.type == .rightMouseUp { dispatchGestureIfNeeded(ev) }
            }
            resetMouseTracking(clearStreak: false)
            return ev
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if mouseDownWindow === window {
                if ev.type == .rightMouseDragged { gestureLastLocation = ev.locationInWindow }
                dispatchDragStartIfNeeded(params)
            }
        default: break
        }
        dispatch(ev, mouse: params)
        return ev
    }

    private func resetMouseTracking(clearStreak: Bool = true) {
        mouseDownWindow = nil
        mouseDownLocation = nil
        mouseDownScreenLocation = nil
        mouseDownTime = nil
        mouseDownButton = nil
        dragStarted = false
        dragButton = nil
        gestureStartLocation = nil
        gestureLastLocation = nil
        if clearStreak {
            lastClickWindow = nil
            lastClickTime = nil
            lastClickLocation = nil
            lastClickButton = nil
            clickStreak = 0
        }
    }

    /// Use the local monitor's focus snapshot. A key event must never synthesize
    /// mouse enter/leave, or restart a held button from an AppKit repeat.
    func handleLocalKeyEvent(_ event: NSEvent, activeWindow: NSWindow?) -> NSEvent? {
        // Settings, text entry dialogs and inactive panels may receive key
        // events in this process. Their contents do not belong to any SHIORI.
        guard let window = event.window as? GhostInputWindow, window === activeWindow else { return event }
        var consumed = false
        if let (vk, down) = Self.gamepadKey(event) {
            consumed = EventBridge.shared.routeGamepadKey(
                vk, down: down, window: window, isRepeat: event.type == .keyDown && event.isARepeat
            )
        }
        dispatch(event)
        return consumed ? nil : event
    }

    static func gamepadKey(_ event: NSEvent) -> (Int, Bool)? {
        if event.type == .flagsChanged {
            // NX_DEVICE{L,R}{SHIFT,CTL}KEYMASK distinguish simultaneous left and right presses.
            let flags = event.modifierFlags.rawValue
            switch event.keyCode {
            case 56: return (160, flags & 0x02 != 0)
            case 60: return (161, flags & 0x04 != 0)
            case 59: return (162, flags & 0x01 != 0)
            case 62: return (163, flags & 0x2000 != 0)
            default: return nil
            }
        }
        guard event.type == .keyDown || event.type == .keyUp,
              let vk = SspKeyMapping.virtualKeyCode(forKeyCode: event.keyCode) else { return nil }
        if event.type == .keyDown {
            guard !event.modifierFlags.contains(.command) else { return nil }
            if vk == 27, event.window?.styleMask.contains(.fullScreen) == true { return nil }
        }
        return (vk, event.type == .keyDown)
    }

    /// 窓を所有するゴーストを返す。複数ゴースト同時起動時に、当たり判定や右クリックメニューを
    /// 主ゴーストではなく窓の持ち主で処理するために使う。所有判定は `ghostClickHandler` と同じ
    /// `GhostManager.ownsInputWindow(_:)`。
    static func owningGhostManager(of window: NSWindow?, in managers: [GhostManager]) -> GhostManager? {
        guard let window else { return nil }
        return managers.first { $0.ownsInputWindow(window) }
    }

    private func owningGhostManager(of window: NSWindow?) -> GhostManager? {
        Self.owningGhostManager(of: window, in: AppDelegate.resolve()?.allGhostManagers ?? [])
    }

    /// 右クリックメニューを、右クリックされた窓を持つゴーストで表示する。
    /// 持ち主を解決できない場合だけ、従来の `rightClickMenuHandler` に任せる。
    func showRightClickMenu(from window: NSWindow?, at screenPoint: NSPoint) {
        if let owner = owningGhostManager(of: window) {
            DispatchQueue.main.async {
                owner.showOwnerDrawMenu(at: screenPoint)
            }
            return
        }
        rightClickMenuHandler?(screenPoint)
    }

    /// 監視を停止する
    func stop() {
        for token in focusObservers { center.removeObserver(token) }
        focusObservers.removeAll()
        EventBridge.shared.releaseGamepadKeys()
        if let l = local { NSEvent.removeMonitor(l); local = nil }
        if let g = global { NSEvent.removeMonitor(g); global = nil }
        hoverTimer?.invalidate()
        hoverTimer = nil
        pointerWindow = nil
        pointerParams = [:]
        resetMouseTracking()
        SerikoCursorController.shared.reset()
        SerikoTooltipController.shared.hide()
        keyPressCounts.removeAll()
        selectionModeActive = false
        selectionStart = nil
        currentSelectionRect = nil
        handler = nil
    }

    func beginSelectionMode(scope: Int, mode: String = "rect") {
        selectionModeActive = true
        selectionModeScope = scope
        selectionModeName = mode.isEmpty ? "rect" : mode
        selectionStart = nil
        currentSelectionRect = nil
    }

    @discardableResult
    func endSelectionMode() -> CGRect? {
        let result = currentSelectionRect
        selectionModeActive = false
        selectionStart = nil
        currentSelectionRect = nil
        return result
    }

    /// 意味ラベルで組み立てたイベントをハンドラへ配送する。
    ///
    /// `additionalParams` は `modifiers` のような Reference ではない補助ヘッダ、
    /// または既存互換用の値だけに限定する。位置引数の割り当ては
    /// `EventReferenceTable` に任せ、入力監視側で ReferenceN を再定義しない。
    @discardableResult
    private func emitEvent(
        _ id: EventID,
        from window: NSWindow?,
        refs: [String: String],
        additionalParams: [String: String] = [:]
    ) -> Bool {
        guard let window else { return true }
        var params = EventReferenceTable.params(forEvent: id.rawValue, refs: refs)
        params.merge(additionalParams, uniquingKeysWith: { _, new in new })
        return handler?(ShioriEvent(id: id, params: params, inputWindow: window)) ?? true
    }

    /// NSEvent を SHIORI イベントへ変換してハンドラに渡す
    static func shouldDispatchLocalEvent(_ type: NSEvent.EventType, windowIdentifier: String?) -> Bool {
        switch type {
        case .keyDown, .keyUp, .flagsChanged: return true
        default:
            guard let identifier = windowIdentifier else { return false }
            return identifier.hasPrefix("GhostCharacterWindow_") || identifier.hasPrefix("GhostBalloonWindow_")
        }
    }

    @discardableResult
    private func dispatch(_ ev: NSEvent, mouse: [String: String]? = nil) -> Bool {
        // NSEvent の種類に応じてイベント ID を決定
        let id: EventID
        switch ev.type {
        case .keyDown: id = .OnKeyDown
        case .keyUp: id = .OnKeyUp
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: id = .OnMouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: id = .OnMouseUp
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: id = .OnMouseMove
        case .scrollWheel: id = .OnMouseWheel
        default: return false
        }

        // SHIORI へ渡すパラメータを構築（UKADOC: ReferenceN 形式）
        var params: [String:String]
        var references: [String:String]
        if ev.type == .keyDown || ev.type == .keyUp {
            // OnKeyDown/OnKeyUp: Reference0=キー識別子
            params = [
                "Reference0": ev.characters ?? "",
                "Reference1": String(ev.keyCode),
                "modifiers": modifierString(for: ev)
            ]
            references = [
                "characters": ev.characters ?? "",
                "keyCode": String(ev.keyCode)
            ]
        } else {
            let includeButton = id == .OnMouseDown || id == .OnMouseUp
            guard let mouse else { return false }
            params = mouse
            if ev.type == .scrollWheel {
                // OnMouseWheel: Reference2=ホイール回転量
                params["Reference2"] = String(Int(ev.scrollingDeltaY))
            }
            references = Self.semanticMouseReferences(from: params, includeButton: includeButton)
            if !includeButton { references["Reference5"] = "0" }
        }
        if ev.type != .keyDown && ev.type != .keyUp { updateSerikoCursor(for: ev, params: params) }

        // 構築したイベントをハンドラに通知。ReferenceN の割り当ては
        // EventReferenceTable に集約し、発火側では意味ラベルだけを扱う。
        if id == .OnMouseDown || id == .OnMouseUp {
            return emitButton(id, extended: id == .OnMouseDown ? .OnMouseDownEx : .OnMouseUpEx,
                              event: ev, params: params)
        }
        let handled = emitEvent(id, from: ev.window, refs: references, additionalParams: ["modifiers": params["modifiers"] ?? ""])

        if ev.type == .keyDown {
            let count: Int
            if ev.isARepeat {
                count = (keyPressCounts[ev.keyCode] ?? 0) + 1
            } else {
                count = 1
            }
            keyPressCounts[ev.keyCode] = count

            // UKADOC: Reference0=キートップの文字, Reference1=Win32 仮想キーコード,
            // Reference2=押しっぱなしカウント, Reference3=窓ID, Reference4=修飾キー（"ctrl,alt" 形式）。
            emitEvent(.OnKeyPress, from: ev.window, refs: [
                "characters": SspKeyMapping.keyTop(
                    forKeyCode: ev.keyCode,
                    charactersIgnoringModifiers: ev.charactersIgnoringModifiers ?? ev.characters
                ),
                "keyCode": SspKeyMapping.virtualKey(forKeyCode: ev.keyCode),
                "keyRepeat": String(count),
                "windowID": ev.window.map { String($0.windowNumber) } ?? "",
                "modifiers": SspKeyMapping.modifiers(ev.modifierFlags)
            ], additionalParams: ["modifiers": modifierString(for: ev)])
        } else if ev.type == .keyUp {
            keyPressCounts.removeValue(forKey: ev.keyCode)
        }

        if ev.type == .mouseMoved || ev.type == .leftMouseDragged || ev.type == .rightMouseDragged || ev.type == .otherMouseDragged {
            scheduleHover(with: params)
        } else if ev.type == .leftMouseDown || ev.type == .rightMouseDown || ev.type == .otherMouseDown {
            hoverTimer?.invalidate()
            hoverTimer = nil
            SerikoTooltipController.shared.hide()
        }
        return handled
    }

    /// SSP's *Ex events use names. The older numeric middle button is a
    /// compatibility fallback only. Extra side buttons have no numeric form.
    @discardableResult
    private func emitButton(_ id: EventID, extended: EventID, event: NSEvent,
                            params: [String: String], count: Int? = nil) -> Bool {
        let button = mouseButtonName(for: event)
        let modifiers = ["modifiers": params["modifiers"] ?? ""]
        var refs = Self.semanticMouseReferences(from: params, includeButton: true)
        if let count { refs["clickCount"] = String(count) }
        if isExtendedButton(button) {
            refs["button"] = button
            let handled = emitEvent(extended, from: event.window, refs: refs, additionalParams: modifiers)
            guard !handled, button == "middle", id != .OnMouseDoubleClick, id != .OnMouseMultipleClick else {
                return handled
            }
            refs["button"] = "2"
        }
        return emitEvent(id, from: event.window, refs: refs, additionalParams: modifiers)
    }

    /// Dispatch OnMouseClick event
    private func dispatchClick(_ ev: NSEvent, params: [String: String], releaseHandled: Bool) {
        let button = mouseButtonName(for: ev)

        if lastClickWindow === ev.window, let previousTime = lastClickTime,
           let previousLoc = lastClickLocation,
           let previousButton = lastClickButton {
            let current = mouseScreenLocation(for: ev)
            let elapsed = ev.timestamp - previousTime
            let distance = hypot(current.x - previousLoc.x, current.y - previousLoc.y)
            if elapsed >= 0 && elapsed <= NSEvent.doubleClickInterval && distance < 5.0 && previousButton == button {
                clickStreak += 1
            } else {
                clickStreak = 1
            }
        } else {
            clickStreak = 1
        }

        let consumed = ev.window.map {
            ghostClickHandler?($0, params, clickStreak) ?? false
        } ?? false
        lastClickWindow = ev.window
        lastClickTime = ev.timestamp
        lastClickLocation = mouseScreenLocation(for: ev)
        lastClickButton = button
        if consumed || releaseHandled { return }
        if clickStreak >= 3,
           emitButton(.OnMouseMultipleClick, extended: .OnMouseMultipleClickEx, event: ev,
                      params: params, count: clickStreak) { return }
        emitButton(.OnMouseClick, extended: .OnMouseClickEx, event: ev, params: params)
        if clickStreak.isMultiple(of: 2) {
            emitButton(.OnMouseDoubleClick, extended: .OnMouseDoubleClickEx, event: ev, params: params)
        }
    }

    private func dispatchGestureIfNeeded(_ ev: NSEvent) {
        guard let start = gestureStartLocation, let end = gestureLastLocation else { return }
        let dx = end.x - start.x
        let dy = end.y - start.y
        guard hypot(dx, dy) >= 20 else { return }

        let direction: String
        if abs(dx) > abs(dy) {
            direction = dx >= 0 ? "right" : "left"
        } else {
            direction = dy >= 0 ? "up" : "down"
        }
        emitEvent(.OnMouseGesture, from: ev.window, refs: [
            "direction": direction,
            "startPosition": "\(Int(start.x)),\(Int(start.y))",
            "endPosition": "\(Int(end.x)),\(Int(end.y))"
        ])
    }

    private func emitPointer(_ id: EventID, _ params: [String: String], from window: NSWindow?) {
        let refs = Self.pointerEventReferences(from: params, for: id)
        emitEvent(id, from: window, refs: refs, additionalParams: ["modifiers": params["modifiers"] ?? ""])
    }

    // UKADOC: *All tracks the character window, Enter/Leave a named collision.
    private func updatePointerRegion(window: NSWindow, params: [String: String]) {
        let entering = pointerWindow !== window
        if entering { leavePointerWindow() }
        let old = pointerParams["Reference4"] ?? ""
        let new = params["Reference4"] ?? ""
        pointerWindow = window
        pointerParams = params
        if entering { emitPointer(.OnMouseEnterAll, params, from: window) }
        if old != new {
            if !old.isEmpty {
                var leaving = params
                leaving["Reference4"] = old
                emitPointer(.OnMouseLeave, leaving, from: window)
            }
            if !new.isEmpty { emitPointer(.OnMouseEnter, params, from: window) }
        }
        if entering || old != new { scheduleHover(with: params) }
    }

    private func leavePointerWindow(notify: Bool = true) {
        guard !pointerParams.isEmpty else { return }
        let previous = pointerParams
        let previousWindow = pointerWindow
        pointerWindow = nil
        pointerParams = [:]
        hoverTimer?.invalidate()
        hoverTimer = nil
        if notify {
            if previous["Reference4"]?.isEmpty == false { emitPointer(.OnMouseLeave, previous, from: previousWindow) }
            emitPointer(.OnMouseLeaveAll, previous, from: previousWindow)
        }
        SerikoCursorController.shared.reset()
        SerikoTooltipController.shared.hide()
    }

    private func dispatchDragStartIfNeeded(_ mouse: [String: String]) {
        guard !dragStarted else { return }
        dragStarted = true
        var params = mouse
        if let dragButton {
            params["Reference5"] = buttonReference(for: dragButton)
        }
        emitEvent(.OnMouseDragStart, from: mouseDownWindow,
                  refs: Self.semanticMouseReferences(from: params, includeButton: true),
                  additionalParams: ["modifiers": params["modifiers"] ?? ""])
    }

    private func dispatchDragEndIfNeeded(_ mouse: [String: String]) {
        guard dragStarted else { return }
        dragStarted = false
        var params = mouse
        if let dragButton {
            params["Reference5"] = buttonReference(for: dragButton)
        }
        emitEvent(.OnMouseDragEnd, from: mouseDownWindow,
                  refs: Self.semanticMouseReferences(from: params, includeButton: true),
                  additionalParams: ["modifiers": params["modifiers"] ?? ""])
    }

    private func scheduleHover(with params: [String: String]) {
        guard pointerWindow != nil else { return }
        hoverParams = params
        SerikoTooltipController.shared.hide()
        hoverTimer?.invalidate()
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            guard let self, self.pointerWindow != nil else { return }
            self.emitPointer(.OnMouseHover, self.hoverParams, from: self.pointerWindow)
            if let scopeStr = self.hoverParams["Reference3"], let scope = Int(scopeStr),
               let region = self.hoverParams["Reference4"], !region.isEmpty {
                SerikoCursorController.shared.update(scope: scope, region: region, kind: .hover)
                SerikoTooltipController.shared.show(scope: scope, region: region, at: NSEvent.mouseLocation)
            }
        }
    }

    private func mouseScreenLocation(for ev: NSEvent) -> NSPoint {
        let loc = ev.locationInWindow
        if let w = ev.window {
            return w.convertToScreen(NSRect(origin: loc, size: .zero)).origin
        }
        return loc
    }

    private func handleSelectionModeEvent(_ ev: NSEvent) -> Bool {
        let isDown = ev.type == .leftMouseDown
        let isUp = ev.type == .leftMouseUp
        let isDrag = ev.type == .leftMouseDragged
        guard isDown || isUp || isDrag else { return false }

        let point = mouseScreenLocation(for: ev)
        let params = [
            "scopeID": String(selectionModeScope),
            "mode": selectionModeName,
            "position": "\(Int(point.x)),\(Int(point.y))"
        ]

        if isDown {
            selectionStart = point
            currentSelectionRect = .zero
            emitEvent(.OnSelectModeMouseDown, from: ev.window, refs: params)
        } else if isDrag, let start = selectionStart {
            currentSelectionRect = selectionRect(from: start, to: point)
        } else if isUp {
            if let start = selectionStart {
                currentSelectionRect = selectionRect(from: start, to: point)
            }
            emitEvent(.OnSelectModeMouseUp, from: ev.window, refs: params)
        }
        return true
    }

    private func selectionRect(from start: NSPoint, to end: NSPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    private func mouseButtonName(for ev: NSEvent) -> String {
        switch ev.type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            return "left"
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged:
            return "right"
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            return buttonNameFromNumber(ev.buttonNumber)
        default:
            return "left"
        }
    }

    private func buttonNameFromNumber(_ number: Int) -> String {
        switch number {
        case 2: return "middle"
        case 3: return "xbutton1"
        case 4: return "xbutton2"
        default: return "button\(number)"
        }
    }

    private func isExtendedButton(_ button: String) -> Bool {
        button != "left" && button != "right"
    }

    private func modifierString(for ev: NSEvent) -> String {
        let mod = ev.modifierFlags
        return [
            mod.contains(.command) ? "Command" : nil,
            mod.contains(.option) ? "Option" : nil,
            mod.contains(.shift) ? "Shift" : nil,
            mod.contains(.control) ? "Control" : nil,
            mod.contains(.capsLock) ? "CapsLock" : nil,
            mod.contains(.function) ? "Function" : nil
        ].compactMap { $0 }.joined(separator: "|")
    }

    /// UKADOC のボタン識別子（Reference5）。0=左 1=右 2=中央、拡張ボタンは名前のまま
    private func buttonReference(for name: String) -> String {
        switch name {
        case "left": return "0"
        case "right": return "1"
        case "middle": return "2"
        default: return name
        }
    }

    /// AppKit のウィンドウ座標（左下原点）を、SERIKO のサーフェス座標（左上原点）へ変換する。
    static func surfacePoint(fromWindowPoint point: CGPoint, windowHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: windowHeight - point.y)
    }

    /// マウス系イベントの ReferenceN パラメータを構築する（UKADOC list_shiori_event 準拠）。
    /// Reference0=X座標 Reference1=Y座標 Reference2=ホイール回転量
    /// Reference3=キャラクターID Reference4=当たり判定識別子 Reference5=ボタン Reference6=デバイス種別
    private func mouseParams(for ev: NSEvent, window: NSWindow, scope: Int, manager: GhostManager?) -> [String: String] {
        let size = window.contentView?.bounds.size ?? window.frame.size
        let local = Self.surfacePoint(fromWindowPoint: ev.locationInWindow, windowHeight: size.height)
        // Match CharacterHitTestingHostingView's inverse transform for hit testing.
        // Reference0/1 remain local window coordinates.
        var point = local
        if let vm = manager?.characterViewModels[scope] {
            let sx = CGFloat(vm.scaleX), sy = CGFloat(vm.scaleY)
            if abs(sx) > .ulpOfOne, abs(sy) > .ulpOfOne {
                point.x = (point.x - size.width / 2) / sx + size.width / 2
                point.y = (point.y - size.height / 2) / sy + size.height / 2
            }
            point.x -= vm.serikoMoveOffset.x
            point.y -= vm.serikoMoveOffset.y
        }
        let region = manager?.collisionRegionName(at: point, scope: scope) ?? ""
        var params: [String: String] = [
            "Reference0": String(Int(local.x)),
            "Reference1": String(Int(local.y)),
            "Reference2": "0",
            "Reference3": String(scope),
            "Reference4": region,
            "Reference6": "mouse",
            // 補助情報（位置引数には混入しない）
            "modifiers": modifierString(for: ev)
        ]
        if ev.type != .mouseMoved && ev.type != .scrollWheel {
            params["Reference5"] = buttonReference(for: mouseButtonName(for: ev))
        }
        return params
    }

    /// 既存の `mouseParams` が作った位置引数を、表駆動発火用の意味ラベルへ戻す。
    ///
    /// 入力座標・当たり判定は AppKit のイベントからしか得られないため、値の生成は
    /// ここで行い、ReferenceN への変換だけを `emitEvent` に集約する。
    static func semanticMouseReferences(
        from params: [String: String],
        includeButton: Bool,
        includeDeviceType: Bool = true
    ) -> [String: String] {
        var refs: [String: String] = [
            "x": params["Reference0"] ?? "",
            "y": params["Reference1"] ?? "",
            "wheelDelta": params["Reference2"] ?? "",
            "scopeID": params["Reference3"] ?? "",
            "collisionID": params["Reference4"] ?? ""
        ]
        if includeDeviceType {
            refs["deviceType"] = params["Reference6"] ?? ""
        }
        if includeButton, let button = params["Reference5"] {
            refs["button"] = button
        }
        return refs
    }

    /// 入退場・hover イベント用の意味参照を作る。
    ///
    /// 入退場のボタン・ホイール量は、起点になった入力の種類によらず常に 0。
    static func pointerEventReferences(from params: [String: String], for id: EventID = .OnMouseEnter) -> [String: String] {
        var refs = semanticMouseReferences(from: params, includeButton: false)
        refs["wheelDelta"] = "0"
        if id == .OnMouseHover {
            // The legacy hover table ends at R4.
            refs["Reference5"] = "0"
            let device = refs.removeValue(forKey: "deviceType")
            refs["Reference6"] = device
        } else {
            refs["button"] = "0"
        }
        return refs
    }

    /// `Reference3`(scope)/`Reference4`(当たり判定領域) を元に SERIKO カーソルを更新する。
    /// 領域が未解決（キャラクターウィンドウ外、または当たり判定なし）の場合は標準カーソルへ戻す。
    private func updateSerikoCursor(for ev: NSEvent, params: [String: String]) {
        guard let scopeStr = params["Reference3"], let scope = Int(scopeStr),
              let region = params["Reference4"], !region.isEmpty else {
            SerikoCursorController.shared.reset()
            return
        }
        let kind: SerikoCursorController.Kind
        switch ev.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            kind = .down
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            kind = .up
        case .scrollWheel:
            kind = .wheel
        default:
            kind = .up
        }
        SerikoCursorController.shared.update(scope: scope, region: region, kind: kind)
    }
}
