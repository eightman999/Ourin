// InputMonitor.swift
// キーボード・マウス入力を監視して SHIORI イベントへ変換する
import AppKit

final class InputMonitor {
    static let shared = InputMonitor()
    private init() {}

    private var local: Any?
    private var global: Any?
    private var handler: ((ShioriEvent)->Void)?
    /// Fallback called when a right-click (non-gesture) is detected on a ghost character
    /// window whose owning GhostManager cannot be resolved. Normally the menu is routed
    /// to the owner of the clicked window by `showRightClickMenu(from:at:)`.
    /// The parameter is the screen-space click location.
    var rightClickMenuHandler: ((NSPoint) -> Void)?
    /// Called before normal click events are delivered for a ghost/balloon window.
    /// Returning true consumes the click (used by a lifecycle gesture such as
    /// OnVanishButtonHold). The window is included so multi-ghost sessions can
    /// route the gesture to the owning GhostManager instead of the primary one.
    var ghostClickHandler: ((NSWindow, [String: String], Int) -> Bool)?

    // Track mouse down events to detect clicks
    private var mouseDownLocation: CGPoint?
    private var mouseDownTime: Date?
    private var mouseDownButton: NSEvent.EventType?
    private var lastClickLocation: CGPoint?
    private var lastClickTime: Date?
    private var lastClickButton: String?
    private var clickStreak: Int = 0
    private var gestureStartLocation: CGPoint?
    private var gestureLastLocation: CGPoint?
    private var dragStarted = false
    private var dragButton: String?
    private var isPointerInsideGhostArea = false
    private var hoverTimer: Timer?
    private var hoverParams: [String: String] = [:]
    private var keyPressCounts: [UInt16: Int] = [:]

    // \\![enter,selectrect] / \\![enter,selectmode,rect] state.
    private(set) var selectionModeActive = false
    private var selectionModeScope = 0
    private var selectionModeName = "rect"
    private var selectionStart: NSPoint?
    private var currentSelectionRect: CGRect?

    /// 監視を開始し、イベント発生時にハンドラへ通知する
    func start(handler: @escaping (ShioriEvent)->Void) {
        self.handler = handler
        local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]) { [weak self] ev in
            guard let self = self else { return ev }
            self.updatePointerRegion(for: ev)
            guard Self.shouldDispatchLocalEvent(ev.type, windowIdentifier: ev.window?.identifier?.rawValue) else { return ev }

            // Selection mode owns mouse gestures while it is active. The event is
            // still returned to AppKit so normal window tracking remains intact,
            // but ordinary click/drag SHIORI events are not synthesized twice.
            if self.selectionModeActive, self.handleSelectionModeEvent(ev) {
                return ev
            }

            // マウスダウン・アップイベントの場合、ゴースト/バルーンウィンドウかどうかを判定する
            if ev.type == .leftMouseDown || ev.type == .rightMouseDown || ev.type == .otherMouseDown ||
               ev.type == .leftMouseUp || ev.type == .rightMouseUp || ev.type == .otherMouseUp {
                if let window = ev.window {
                    let windowId = window.identifier?.rawValue ?? ""
                    NSLog("[InputMonitor] Click at (%f, %f) in window: %@", ev.locationInWindow.x, ev.locationInWindow.y, windowId)

                    // ゴーストキャラクターウィンドウまたはバルーンウィンドウの場合、SHIORIに送信する
                    if windowId.hasPrefix("GhostCharacterWindow") || windowId.hasPrefix("GhostBalloonWindow") {
                        NSLog("[InputMonitor] Ghost/Balloon window clicked, dispatching to SHIORI")

                        // Track mouse down for click detection
                        if ev.type == .leftMouseDown || ev.type == .rightMouseDown || ev.type == .otherMouseDown {
                            self.mouseDownLocation = ev.locationInWindow
                            self.mouseDownTime = Date()
                            self.mouseDownButton = ev.type
                            self.dragStarted = false
                            self.dragButton = self.mouseButtonName(for: ev)
                            if ev.type == .rightMouseDown {
                                self.gestureStartLocation = ev.locationInWindow
                                self.gestureLastLocation = ev.locationInWindow
                            }
                        }

                        // Detect click on mouse up
                        if ev.type == .leftMouseUp || ev.type == .rightMouseUp || ev.type == .otherMouseUp {
                            self.dispatchDragEndIfNeeded(ev)
                            if let downLoc = self.mouseDownLocation,
                               let downTime = self.mouseDownTime,
                               let downButton = self.mouseDownButton {
                                let upLoc = ev.locationInWindow
                                let distance = hypot(upLoc.x - downLoc.x, upLoc.y - downLoc.y)
                                let duration = Date().timeIntervalSince(downTime)

                                // Check if it's a click (small movement, short duration, matching button)
                                let isClick = distance < 5.0 && duration < 1.0 &&
                                    ((downButton == .leftMouseDown && ev.type == .leftMouseUp) ||
                                     (downButton == .rightMouseDown && ev.type == .rightMouseUp) ||
                                     (downButton == .otherMouseDown && ev.type == .otherMouseUp))

                                if isClick {
                                    NSLog("[InputMonitor] Click detected, dispatching OnMouseClick")
                                    self.dispatchClick(ev)

                                    if ev.type == .rightMouseUp && windowId.hasPrefix("GhostCharacterWindow") {
                                        let screenPoint = ev.window?.convertPoint(toScreen: ev.locationInWindow) ?? ev.locationInWindow
                                        self.showRightClickMenu(from: ev.window, at: screenPoint)
                                    }
                                }

                                // Reset tracking
                                self.mouseDownLocation = nil
                                self.mouseDownTime = nil
                                self.mouseDownButton = nil
                                self.dragButton = nil

                                if ev.type == .rightMouseUp {
                                    self.dispatchGestureIfNeeded(ev)
                                    self.gestureStartLocation = nil
                                    self.gestureLastLocation = nil
                                }
                            }
                        }

                        if ev.type == .rightMouseDragged {
                            self.gestureLastLocation = ev.locationInWindow
                        }
                        if ev.type == .leftMouseDragged || ev.type == .rightMouseDragged || ev.type == .otherMouseDragged {
                            self.dispatchDragStartIfNeeded(ev)
                        }

                        self.dispatch(ev)
                        return ev
                    }

                    // その他のウィンドウの場合、hitTestでクリック位置にUI要素があるかチェック
                    let hitView = window.contentView?.hitTest(ev.locationInWindow)
                    if hitView != nil {
                        // UI要素上のクリックなので、SHIORIイベントは送らずに通常のイベント処理に任せる
                        NSLog("[InputMonitor] UI element clicked, passing to SwiftUI")
                        return ev
                    }
                    NSLog("[InputMonitor] Background clicked, dispatching to SHIORI")
                }
            }

            // 背景クリック、またはマウスダウン以外のイベントは通常通りディスパッチする
            if ev.type == .leftMouseDragged || ev.type == .rightMouseDragged || ev.type == .otherMouseDragged {
                self.dispatchDragStartIfNeeded(ev)
            }
            if ev.type == .leftMouseUp || ev.type == .rightMouseUp || ev.type == .otherMouseUp {
                self.dispatchDragEndIfNeeded(ev)
            }
            self.dispatch(ev)
            return ev
        }
        global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .scrollWheel]) { [weak self] ev in
            self?.updatePointerRegion(for: ev)
            // Global events belong to another application. They can end a
            // ghost hover, but are never ghost-local movement or scrolling.
        }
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
        if let l = local { NSEvent.removeMonitor(l); local = nil }
        if let g = global { NSEvent.removeMonitor(g); global = nil }
        hoverTimer?.invalidate()
        hoverTimer = nil
        isPointerInsideGhostArea = false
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
    private func emitEvent(
        _ id: EventID,
        refs: [String: String],
        additionalParams: [String: String] = [:]
    ) {
        var params = EventReferenceTable.params(forEvent: id.rawValue, refs: refs)
        params.merge(additionalParams, uniquingKeysWith: { _, new in new })
        handler?(ShioriEvent(id: id, params: params))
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

    private func dispatch(_ ev: NSEvent) {
        // NSEvent の種類に応じてイベント ID を決定
        let id: EventID
        switch ev.type {
        case .keyDown: id = .OnKeyDown
        case .keyUp: id = .OnKeyUp
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: id = .OnMouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: id = .OnMouseUp
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: id = .OnMouseMove
        case .scrollWheel: id = .OnMouseWheel
        default: return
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
            let includeButton = ev.type != .mouseMoved && ev.type != .scrollWheel
            params = mouseParams(for: ev, includeButton: includeButton)
            if ev.type == .scrollWheel {
                // OnMouseWheel: Reference2=ホイール回転量
                params["Reference2"] = String(Int(ev.scrollingDeltaY))
            }
            references = Self.semanticMouseReferences(from: params, includeButton: includeButton)
        }
        updateSerikoCursor(for: ev, params: params)

        // 構築したイベントをハンドラに通知。ReferenceN の割り当ては
        // EventReferenceTable に集約し、発火側では意味ラベルだけを扱う。
        emitEvent(id, refs: references, additionalParams: ["modifiers": params["modifiers"] ?? ""])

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
            emitEvent(.OnKeyPress, refs: [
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

        if ev.type == .otherMouseDown {
            emitEvent(.OnMouseDownEx,
                      refs: Self.semanticMouseReferences(from: params, includeButton: true),
                      additionalParams: ["modifiers": params["modifiers"] ?? ""])
        } else if ev.type == .otherMouseUp {
            emitEvent(.OnMouseUpEx,
                      refs: Self.semanticMouseReferences(from: params, includeButton: true),
                      additionalParams: ["modifiers": params["modifiers"] ?? ""])
        }

        if ev.type == .mouseMoved || ev.type == .leftMouseDragged || ev.type == .rightMouseDragged || ev.type == .otherMouseDragged {
            scheduleHover(with: params)
        } else if ev.type == .leftMouseDown || ev.type == .rightMouseDown || ev.type == .otherMouseDown {
            hoverTimer?.invalidate()
            hoverTimer = nil
            SerikoTooltipController.shared.hide()
        }
    }

    /// Dispatch OnMouseClick event
    private func dispatchClick(_ ev: NSEvent) {
        let params = mouseParams(for: ev, includeButton: true)
        let button = mouseButtonName(for: ev)
        let isExButton = isExtendedButton(button)

        if let previousTime = lastClickTime,
           let previousLoc = lastClickLocation,
           let previousButton = lastClickButton {
            let current = mouseScreenLocation(for: ev)
            let elapsed = Date().timeIntervalSince(previousTime)
            let distance = hypot(current.x - previousLoc.x, current.y - previousLoc.y)
            if elapsed <= 0.35 && distance < 5.0 && previousButton == button {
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
        if consumed {
            lastClickTime = Date()
            lastClickLocation = mouseScreenLocation(for: ev)
            lastClickButton = button
            return
        }

        let references = Self.semanticMouseReferences(from: params, includeButton: true)
        emitEvent(.OnMouseClick,
                  refs: references,
                  additionalParams: ["modifiers": params["modifiers"] ?? ""])
        if isExButton {
            emitEvent(.OnMouseClickEx,
                      refs: references,
                      additionalParams: ["modifiers": params["modifiers"] ?? ""])
        }

        if clickStreak >= 2 {
            if isExButton {
                emitEvent(.OnMouseDoubleClickEx,
                          refs: references,
                          additionalParams: ["modifiers": params["modifiers"] ?? ""])
            } else {
                emitEvent(.OnMouseDoubleClick,
                          refs: references,
                          additionalParams: ["modifiers": params["modifiers"] ?? ""])
            }
        }
        if clickStreak >= 3 {
            var multipleReferences = references
            // OnMouseMultipleClick: Reference7 = 連続クリック回数（UKADOC 準拠の位置引数）
            multipleReferences["clickCount"] = String(clickStreak)
            if isExButton {
                emitEvent(.OnMouseMultipleClickEx,
                          refs: multipleReferences,
                          additionalParams: ["modifiers": params["modifiers"] ?? ""])
            } else {
                emitEvent(.OnMouseMultipleClick,
                          refs: multipleReferences,
                          additionalParams: ["modifiers": params["modifiers"] ?? ""])
            }
        }
        lastClickTime = Date()
        lastClickLocation = mouseScreenLocation(for: ev)
        lastClickButton = button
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
        handler?(ShioriEvent(id: .OnMouseGesture, refs: [
            "direction": direction,
            "startPosition": "\(Int(start.x)),\(Int(start.y))",
            "endPosition": "\(Int(end.x)),\(Int(end.y))"
        ]))
    }

    private func updatePointerRegion(for ev: NSEvent) {
        let inside = isGhostOrBalloonWindow(ev.window)
        guard inside != isPointerInsideGhostArea else { return }
        isPointerInsideGhostArea = inside

        if inside {
            let params = mouseParams(for: ev, includeButton: false)
            let references = Self.pointerEventReferences(from: params)
            emitEvent(.OnMouseEnter,
                      refs: references,
                      additionalParams: ["modifiers": params["modifiers"] ?? ""])
            emitEvent(.OnMouseEnterAll,
                      refs: references,
                      additionalParams: ["modifiers": params["modifiers"] ?? ""])
            scheduleHover(with: params)
        } else {
            hoverTimer?.invalidate()
            hoverTimer = nil
            let params = mouseParams(for: ev, includeButton: false)
            let references = Self.pointerEventReferences(from: params)
            emitEvent(.OnMouseLeave,
                      refs: references,
                      additionalParams: ["modifiers": params["modifiers"] ?? ""])
            emitEvent(.OnMouseLeaveAll,
                      refs: references,
                      additionalParams: ["modifiers": params["modifiers"] ?? ""])
            SerikoCursorController.shared.reset()
            SerikoTooltipController.shared.hide()
        }
    }

    private func dispatchDragStartIfNeeded(_ ev: NSEvent) {
        guard !dragStarted else { return }
        guard isGhostOrBalloonWindow(ev.window) else { return }
        dragStarted = true
        var params = mouseParams(for: ev, includeButton: true)
        if let dragButton {
            params["Reference5"] = buttonReference(for: dragButton)
        }
        emitEvent(.OnMouseDragStart,
                  refs: Self.semanticMouseReferences(from: params, includeButton: true),
                  additionalParams: ["modifiers": params["modifiers"] ?? ""])
    }

    private func dispatchDragEndIfNeeded(_ ev: NSEvent) {
        guard dragStarted else { return }
        dragStarted = false
        var params = mouseParams(for: ev, includeButton: true)
        if let dragButton {
            params["Reference5"] = buttonReference(for: dragButton)
        }
        emitEvent(.OnMouseDragEnd,
                  refs: Self.semanticMouseReferences(from: params, includeButton: true),
                  additionalParams: ["modifiers": params["modifiers"] ?? ""])
    }

    private func scheduleHover(with params: [String: String]) {
        guard isPointerInsideGhostArea else { return }
        hoverParams = params
        SerikoTooltipController.shared.hide()
        hoverTimer?.invalidate()
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            guard let self, self.isPointerInsideGhostArea else { return }
            let references = Self.pointerEventReferences(from: self.hoverParams)
            self.emitEvent(.OnMouseHover,
                           refs: references,
                           additionalParams: ["modifiers": self.hoverParams["modifiers"] ?? ""])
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
            emitEvent(.OnSelectModeMouseDown, refs: params)
        } else if isDrag, let start = selectionStart {
            currentSelectionRect = selectionRect(from: start, to: point)
        } else if isUp {
            if let start = selectionStart {
                currentSelectionRect = selectionRect(from: start, to: point)
            }
            emitEvent(.OnSelectModeMouseUp, refs: params)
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
        case 2: return "wheel"
        case 3: return "x1"
        case 4: return "x2"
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
        case "wheel": return "2"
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
    private func mouseParams(for ev: NSEvent, includeButton: Bool) -> [String: String] {
        // ローカル座標（キャラクターウィンドウ内なら左上原点に変換）、それ以外はスクリーン座標
        var x: Int
        var y: Int
        var scope = 0
        var region = ""
        if let window = ev.window, isGhostOrBalloonWindow(window) {
            let point = ev.locationInWindow
            x = Int(point.x)
            // AppKit は左下原点なので、SSP 互換の左上原点に反転する
            y = Int(window.frame.height - point.y)
            if let id = window.identifier?.rawValue, id.hasPrefix("GhostCharacterWindow_") {
                if let last = id.split(separator: "_").last, let s = Int(last) {
                    scope = s
                    // 当たり判定は左上原点のサーフェス座標で定義されるため、AppKit の左下原点から変換して渡す。
                    let surfacePoint = Self.surfacePoint(fromWindowPoint: point, windowHeight: window.frame.height)
                    // 追加ゴーストの窓でも主ゴーストの表を引かないよう、窓の持ち主で判定する。
                    // 持ち主を解決できない場合だけ従来どおり主ゴーストを使う。
                    if let gm = owningGhostManager(of: window) ?? AppDelegate.resolve()?.ghostManager,
                       let r = gm.collisionRegionName(at: surfacePoint, scope: s), !r.isEmpty {
                        region = r
                    }
                }
            }
        } else {
            let screen = mouseScreenLocation(for: ev)
            x = Int(screen.x)
            y = Int(screen.y)
        }

        var params: [String: String] = [
            "Reference0": String(x),
            "Reference1": String(y),
            "Reference2": "0",
            "Reference3": String(scope),
            "Reference4": region,
            "Reference6": "mouse",
            // 補助情報（位置引数には混入しない）
            "modifiers": modifierString(for: ev)
        ]
        if includeButton {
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
    /// UKADOC の固定仕様は R0..R4 だが、従来の InputMonitor は互換拡張として
    /// `Reference6=mouse` も付与していた。表駆動化後もその wire 値を変えないため、
    /// R6 だけは明示的な raw Reference として通過させる。
    static func pointerEventReferences(from params: [String: String]) -> [String: String] {
        var refs = semanticMouseReferences(
            from: params,
            includeButton: false,
            includeDeviceType: false
        )
        if let deviceType = params["Reference6"] {
            refs["Reference6"] = deviceType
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

    private func isGhostOrBalloonWindow(_ window: NSWindow?) -> Bool {
        guard let id = window?.identifier?.rawValue else { return false }
        return id.hasPrefix("GhostCharacterWindow") || id.hasPrefix("GhostBalloonWindow")
    }
}
