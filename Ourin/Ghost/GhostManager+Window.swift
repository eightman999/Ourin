import SwiftUI
import AppKit
import CoreImage
import Combine
import UserNotifications


// MARK: - Window Setup and Position Control

/// Ourin resource limits, shared by SakuraScript and SSTP. Keep desktop
/// coordinates within single-pixel precision even on Float rendering paths.
/// Reject excessive waits before replacing a running move or blocking playback.
enum WindowMoveLimits {
    static let coordinates = -8_388_608...8_388_608
    static let milliseconds = 0...3_600_000
    static let scopes = 0...Int(Int32.max)

    static func parse(_ token: String, in range: ClosedRange<Int>) -> Int? {
        guard let value = Int(token), range.contains(value) else { return nil }
        return value
    }

    static func isValid(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite &&
            abs(point.x) <= CGFloat(coordinates.upperBound) && abs(point.y) <= CGFloat(coordinates.upperBound)
    }
}

extension GhostManager {
    private struct WindowCommandStorage {
        static var lastOwnerDrawMenuPoint: NSPoint?
        static var lastOwnerDrawMenuTime: TimeInterval?
    }

    // One identity per move. Replacing a move must neither finish the new
    // move nor resume its script on the old timer's next tick.
    final class WindowMove {
        let id = UUID()
        let scope: Int
        let target: CGPoint
        let started = ProcessInfo.processInfo.systemUptime
        let event: String
        let asynchronous: Bool
        let ignoreSticky: Bool
        let forceOverlap: Bool
        let security: ShioriSecurityContext
        var timer: Timer?

        init(scope: Int, target: CGPoint, event: String, asynchronous: Bool,
             ignoreSticky: Bool, forceOverlap: Bool, security: ShioriSecurityContext) {
            self.scope = scope
            self.target = target
            self.event = event
            self.asynchronous = asynchronous
            self.ignoreSticky = ignoreSticky
            self.forceOverlap = forceOverlap
            self.security = security
        }

        deinit { timer?.invalidate() }
    }

    private struct MoveCommandSpec {
        var x: Int?
        var y: Int?
        var time: Int = 0
        var method: String = "linear"
        var scopeID: Int?
        var base: String?
        var baseOffset: String?
        var moveOffset: String?
        var ignoreStickyWindow: Bool = false
        var event = ""
        var forceOverlap = false
    }

    private struct ResizeCommandSpec {
        var width: Int?
        var height: Int?
        var time: Int = 0
        var scopeID: Int?
    }

    // Note: This extension uses the following properties declared in the main GhostManager class:
    // - stickyWindowRelationships
    // - stickyWindowOffsets
    // - windowZOrderScopes


    // MARK: - Window Setup

    func setupWindows() {
        Log.debug("[GhostManager] Setting up windows")
        // よく使う scope 0(本体)/1(相方) のみ先行生成する。
        // 追加キャラ（\p[N] / scope>=2）は参照時に ensureCharacterWindow で遅延生成し、
        // 多数キャラ・複数ゴーストでも起動コストとメモリを抑える（大量表示対応）。
        for scope in 0..<2 {
            setupCharacterWindow(for: scope)
        }
    }

    /// 指定スコープのキャラウィンドウが未生成なら生成して返す（遅延生成・大量キャラ対応）。
    /// NSWindow を扱うため必ずメインスレッドで呼ぶこと。冪等。
    @discardableResult
    func ensureCharacterWindow(for scope: Int) -> NSWindow? {
        if let existing = characterWindows[scope] { return existing }
        guard scope >= 0 else { return nil }
        Log.debug("[GhostManager] Lazily creating character window for scope \(scope)")
        setupCharacterWindow(for: scope)
        return characterWindows[scope]
    }

    func setupCharacterWindow(for scope: Int) {
        let dragDropHandler: (ShioriEvent) -> Void = { [weak self] event in
            guard let self else {
                EventBridge.shared.dispatch(event)
                return
            }

            // URLドロップは対象キャラクターのゴーストだけへ問い合わせ、
            // 応答が無い場合に限って標準のダウンロード生命周期へ進む。
            if event.id == .OnURLDrop {
                self.handleURLDropEvent(event)
                return
            }

            EventBridge.shared.dispatch(event)
        }

        let vm = CharacterViewModel()
        characterViewModels[scope] = vm

        let characterView = CharacterView(viewModel: vm, scopeID: scope, onDragDropEvent: dragDropHandler)
        let hostingController = NSViewController()
        hostingController.view = CharacterHitTestingHostingView(rootView: characterView, viewModel: vm)

        let window = GhostInputWindow(ghostContent: hostingController)
        window.isOpaque = false
        window.backgroundColor = .clear
        // SSP のキャラクター窓には OS の影が無い。影があると窓の縁に明るい線が出て、
        // 複数スコープを隙間なく並べるシェルで境界が見える。
        window.hasShadow = false
        window.ignoresMouseEvents = false
        // Character panels float above normal windows and below balloons.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)))

        // CharacterHitTestingHostingView limits window dragging to visible surface pixels.
        window.isMovableByWindowBackground = false
        window.isMovable = true

        // Position character windows
        let characterWidth: CGFloat = 300
        let characterHeight: CGFloat = 400

        // Try to restore saved position first
        var didRestore = false
        if let (savedX, savedY) = characterPlacement(scope: scope) {
            // 解像度・ディスプレイ構成が変わると保存位置が画面外になり得るため可視領域へ収める
            let restored = Self.clampToVisibleScreens(
                NSRect(x: CGFloat(savedX), y: CGFloat(savedY), width: characterWidth, height: characterHeight),
                visibleFrames: NSScreen.screens.map(\.visibleFrame)
            )
            window.setFrame(restored, display: true)
            Log.debug("[GhostManager] Scope \(scope) window restored to saved position (\(savedX), \(savedY))")
            didRestore = true
        }

        // Otherwise use default positions
        if !didRestore {
            if let screen = NSScreen.main {
                let frame = Self.defaultCharacterFrame(
                    scope: scope,
                    size: NSSize(width: characterWidth, height: characterHeight),
                    visibleFrame: screen.visibleFrame,
                    previousLeftEdge: scope > 0 ? characterWindows[scope - 1]?.frame.minX : nil
                )
                window.setFrame(frame, display: true)
                defaultLayoutLeftEdges[scope] = frame.minX
                Log.debug("[GhostManager] Scope \(scope) window at default position (\(frame.origin.x), \(frame.origin.y))")
            } else {
                // Fallback positioning
                let x: CGFloat = 200 + (CGFloat(scope) * 320)
                window.setFrame(.init(x: x, y: 200, width: characterWidth, height: characterHeight), display: true)
            }
        }

        window.identifier = NSUserInterfaceItemIdentifier("GhostCharacterWindow_\(scope)")
        window.acceptsMouseMovedEvents = true

        // サーフェス画像がロードされるまで、全スコープの窓を表示しない。
        // 起動時に scope 1 を先に表示すると、ベース画像がまだ無い窓へ SERIKO の
        // オーバーレイだけが描画され、目元などの顔パーツが単体で浮いて見える。
        // updateSurface が実画像を設定した時だけ orderFront する。
        window.orderOut(nil)
        Log.debug("[GhostManager] Scope \(scope) window created hidden until a surface is loaded")

        // Keep window visible and prevent auto-hiding
        window.isReleasedWhenClosed = false

        characterWindows[scope] = window
        setDesktopAlignment(desktopAlignment(for: scope), for: scope)
        if let snapshot = DisplayObserver.snapshot(for: window) {
            displayHandoverStates[scope] = snapshot
        }

        // Reapply a previously requested z-order when a lazily-created scope appears.
        if let scopes = windowZOrderScopes {
            applyWindowZOrder(scopes: scopes)
        }

        // Track window movement/resize
        NotificationCenter.default.addObserver(self, selector: #selector(characterWindowDidChangeFrame(_:)), name: NSWindow.didMoveNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(characterWindowDidChangeFrame(_:)), name: NSWindow.didResizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(characterWindowDidMiniaturize(_:)), name: NSWindow.didMiniaturizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(characterWindowDidDeminiaturize(_:)), name: NSWindow.didDeminiaturizeNotification, object: window)

        // Additional scopes can be created lazily after the SHIORI runtime is
        // already registered.  Their initial monitor state must still be
        // observable as OnDisplayHandover(init).
        if eventToken != nil {
            emitInitialDisplayHandover(for: scope)
        }
    }

    /// Emit the startup form of OnDisplayHandover once for each character
    /// window.  The event is targeted to this ghost because Reference1 is the
    /// scope number within the ghost, not a global window identifier.
    func emitInitialDisplayHandoverEvents() {
        for scope in characterWindows.keys.sorted() {
            emitInitialDisplayHandover(for: scope)
        }
    }

    private func emitInitialDisplayHandover(for scope: Int) {
        guard eventToken != nil,
              !sentInitialDisplayHandoverScopes.contains(scope),
              let window = characterWindows[scope],
              let snapshot = DisplayObserver.snapshot(for: window) else {
            return
        }
        displayHandoverStates[scope] = snapshot
        let sent = EventBridge.shared.notify(
            .OnDisplayHandover,
            refs: [
                "state": "init",
                "scopeID": String(scope),
                "previousDisplay": "",
                "currentDisplay": snapshot.wireValue
            ],
            to: self,
            ignoreResponseScript: true
        )
        if sent {
            sentInitialDisplayHandoverScopes.insert(scope)
        }
    }

    /// Detect a real monitor transition for a character window.  Resize and
    /// desktop-coordinate changes on the same monitor do not count as a
    /// handover; the display ID is the authoritative transition key.
    func updateDisplayHandover(for window: NSWindow, scope: Int) {
        guard let current = DisplayObserver.snapshot(for: window) else { return }
        let previous = displayHandoverStates[scope]
        displayHandoverStates[scope] = current
        guard let previous,
              previous.displayID != current.displayID,
              eventToken != nil else {
            return
        }
        _ = EventBridge.shared.request(
            .OnDisplayHandover,
            refs: [
                "state": "update",
                "scopeID": String(scope),
                "previousDisplay": previous.wireValue,
                "currentDisplay": current.wireValue
            ],
            to: self
        )
    }

    // MARK: - Right-Click Menu

    func setupRightClickMenu() {
        InputMonitor.shared.rightClickMenuHandler = { [weak self] screenPoint in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.showOwnerDrawMenu(at: screenPoint)
            }
        }
    }

    func showOwnerDrawMenu(at screenPoint: NSPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if let lastTime = WindowCommandStorage.lastOwnerDrawMenuTime,
           let lastPoint = WindowCommandStorage.lastOwnerDrawMenuPoint,
           now - lastTime < 0.35,
           hypot(screenPoint.x - lastPoint.x, screenPoint.y - lastPoint.y) < 24 {
            return
        }
        WindowCommandStorage.lastOwnerDrawMenuTime = now
        WindowCommandStorage.lastOwnerDrawMenuPoint = screenPoint

        let bridge = ResourceBridge.shared
        let shellBase = ghostURL.appendingPathComponent("shell/\(activeShellName)", isDirectory: true)
        let config = bridge.ownerDrawMenuConfig(base: shellBase)
        var items = baseMenuItems()
        if bridge.boolValue(for: "dictationbutton.visible") != false {
            let title = bridge.menuItem(for: "dictationbutton.caption")?.title ?? "音声認識"
            items.append(OwnerDrawMenuItem(type: .button(action: "menu_dictation"), caption: title))
        }
        appendPluginMenu(to: &items)

        OwnerDrawMenuCoordinator.shared.showMenu(at: screenPoint, config: config, items: items) { [weak self] action in
            self?.handleMenuAction(action)
        }
    }

    /// The dictation palette uses the same translated captions and visible choices.
    func baseMenuItems() -> [OwnerDrawMenuItem] {
        let items = ResourceBridge.shared.menuItems()
        return items.isEmpty ? defaultMenuItems() : items
    }

    private func appendPluginMenu(to items: inout [OwnerDrawMenuItem]) {
        let entries = AppDelegate.resolve()?.pluginRegistry?.pluginMenuEntries() ?? []
        var pluginItems = [OwnerDrawMenuItem(type: .button(action: "menu_plugin_browser"), caption: "プラグインを探す・管理…")]
        pluginItems += entries.map { entry in
            var item = OwnerDrawMenuItem(type: .button(action: entry.actionIdentifier), caption: entry.title)
            item.enabled = entry.canDispatchRequests
            return item
        }
        items.append(OwnerDrawMenuItem(type: .submenu(items: pluginItems, action: nil), caption: NSLocalizedString("プラグイン(P)", comment: "Owner-draw menu")))
    }

    private func defaultMenuItems() -> [OwnerDrawMenuItem] {
        var items: [OwnerDrawMenuItem] = []

        let ghosts = NarRegistry.shared.installedItems(ofType: "ghost").map(\.name).sorted()
        if !ghosts.isEmpty {
            let ghostItems = ghosts.map { name in
                let safe = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? name
                return OwnerDrawMenuItem(type: .button(action: "switch_ghost:\(safe)"), caption: name)
            }
            items.append(OwnerDrawMenuItem(type: .submenu(items: ghostItems, action: nil), caption: NSLocalizedString("ゴースト(G)", comment: "Owner-draw menu")))
        }

        let shellRoot = ghostURL.appendingPathComponent("shell", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(at: shellRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let shells = entries.filter(\.hasDirectoryPath).map(\.lastPathComponent).sorted()
            if shells.count > 1 {
                let shellItems = shells.map { name in
                    let safe = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? name
                    return OwnerDrawMenuItem(type: .button(action: "switch_shell:\(safe)"), caption: name)
                }
                items.append(OwnerDrawMenuItem(type: .submenu(items: shellItems, action: nil), caption: NSLocalizedString("シェル(S)", comment: "Owner-draw menu")))
            }
        }

        let balloons = NarRegistry.shared.installedItems(ofType: "balloon").map(\.name).sorted()
        if !balloons.isEmpty {
            let balloonItems = balloons.map { name in
                let safe = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? name
                return OwnerDrawMenuItem(type: .button(action: "switch_balloon:\(safe)"), caption: name)
            }
            items.append(OwnerDrawMenuItem(type: .submenu(items: balloonItems, action: nil), caption: NSLocalizedString("バルーン(B)", comment: "Owner-draw menu")))
        }

        let scope = currentScope
        let dressupEntries = dressupMenuEntries(for: scope)
        if !dressupEntries.isEmpty {
            let dressupItems = dressupEntries.map { entry in
                let enabled = isDressupBindGroupEnabled(scope: scope, bindGroupID: entry.bindGroupID)
                let prefix = enabled ? "✓ " : ""
                return OwnerDrawMenuItem(type: .button(action: "dressup_bindgroup:\(scope):\(entry.bindGroupID)"), caption: "\(prefix)\(entry.category) / \(entry.part)")
            }
            items.append(OwnerDrawMenuItem(type: .submenu(items: dressupItems, action: nil), caption: NSLocalizedString("着せ替え(D)", comment: "Owner-draw menu")))
        }

        items.append(OwnerDrawMenuItem(type: .separator, caption: ""))
        items.append(OwnerDrawMenuItem(type: .button(action: "menu_ghost_info"), caption: NSLocalizedString("情報(I)", comment: "Owner-draw menu")))
        items.append(OwnerDrawMenuItem(type: .button(action: "menu_communicate"), caption: NSLocalizedString("話しかける(T)", comment: "Owner-draw menu")))
        items.append(OwnerDrawMenuItem(type: .separator, caption: ""))
        items.append(OwnerDrawMenuItem(type: .button(action: "menu_reload"), caption: NSLocalizedString("再読み込み(R)", comment: "Owner-draw menu")))
        items.append(OwnerDrawMenuItem(type: .button(action: "menu_settings"), caption: NSLocalizedString("設定(O)", comment: "Owner-draw menu")))
        items.append(OwnerDrawMenuItem(type: .separator, caption: ""))
        items.append(OwnerDrawMenuItem(type: .button(action: "menu_quit"), caption: NSLocalizedString("終了(Q)", comment: "Owner-draw menu")))

        return items
    }

    // MARK: - Window Position and Display Control

    /// Move window to back (behind other windows)
    func moveWindowToBack(scope: Int) {
        Log.debug("[GhostManager] Moving scope \(scope) window to back")
        DispatchQueue.main.async {
            if let window = self.characterWindows[scope] {
                guard self.characterWindowHasLoadedSurface(window) else {
                    window.orderOut(nil)
                    return
                }
                window.orderBack(nil)
                window.level = .normal
                Log.info("[GhostManager] Moved scope \(scope) to background")
            }
        }
    }

    @objc func characterWindowDidMiniaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = window.identifier?.rawValue,
              let scope = characterWindows.first(where: { $0.value === window })?.key else { return }
        let reason = pendingWindowStateReasons.removeValue(forKey: scope) ?? "system"
        EventBridge.shared.notify(.OnWindowStateMinimize, refs: ["reason": reason, "windowID": id], to: self)
    }

    @objc func characterWindowDidDeminiaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = window.identifier?.rawValue,
              let scope = characterWindows.first(where: { $0.value === window })?.key else { return }
        let reason = pendingWindowStateReasons.removeValue(forKey: scope) ?? "system"
        EventBridge.shared.notify(.OnWindowStateRestore, refs: ["reason": reason, "windowID": id], to: self)
    }
    
    /// Move window to front (above other windows)
    func moveWindowToFront(scope: Int) {
        Log.debug("[GhostManager] Moving scope \(scope) window to front")
        DispatchQueue.main.async {
            if let window = self.characterWindows[scope] {
                guard self.orderCharacterWindowIfLoaded(window) else { return }
                window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)))
                Log.info("[GhostManager] Moved scope \(scope) to foreground")
            }
        }
    }
    
    /// \4 - 相方キャラクターから離れる方向へ水平移動する（UKADOC）
    func moveAwayFromPartner(scope: Int) {
        DispatchQueue.main.async {
            guard let window = self.characterWindows[scope],
                  let partner = self.partnerWindow(for: scope) else { return }
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            let step: CGFloat = 120
            var frame = window.frame
            // 相方より左に居るなら更に左へ、右に居るなら更に右へ
            if frame.midX <= partner.frame.midX {
                frame.origin.x = max(screen.minX, frame.origin.x - step)
            } else {
                frame.origin.x = min(screen.maxX - frame.width, frame.origin.x + step)
            }
            window.setFrame(frame, display: true, animate: true)
            Log.info("[GhostManager] \\4 moved scope \(scope) away from partner")
        }
    }

    /// \5 - 相方キャラクターと接触する距離まで水平移動する（UKADOC）
    func moveTowardPartner(scope: Int) {
        DispatchQueue.main.async {
            guard let window = self.characterWindows[scope],
                  let partner = self.partnerWindow(for: scope) else { return }
            var frame = window.frame
            // 相方の左右どちら側に居るかを保ち、辺が接する位置へ移動する
            if frame.midX <= partner.frame.midX {
                frame.origin.x = partner.frame.minX - frame.width
            } else {
                frame.origin.x = partner.frame.maxX
            }
            window.setFrame(frame, display: true, animate: true)
            Log.info("[GhostManager] \\5 moved scope \(scope) adjacent to partner")
        }
    }

    /// 相方キャラクターのウィンドウ（scope 0 ↔ 1、その他のスコープは scope 0 を相方とみなす）
    private func partnerWindow(for scope: Int) -> NSWindow? {
        let partnerScope = (scope == 0) ? 1 : 0
        return characterWindows[partnerScope]
    }

    /// The original Ourin SSTP positional form supplies Cocoa coordinates.
    func moveWindowAsync(scope: Int, x: Int, y: Int, time: Int, method: String, ignoreStickyWindow: Bool = false) {
        startMove(scope: scope, target: CGPoint(x: x, y: y), time: time, method: method,
                  asynchronous: true, ignoreSticky: ignoreStickyWindow)
    }

    private func startMove(scope: Int, target: CGPoint, time: Int, method: String, asynchronous: Bool,
                           ignoreSticky: Bool, event: String = "", forceOverlap: Bool = false,
                           security: ShioriSecurityContext = .local) {
        guard !didShutdown, WindowMoveLimits.scopes.contains(scope),
              WindowMoveLimits.milliseconds.contains(time), WindowMoveLimits.isValid(target) else { return }
        if let frame = characterWindows[scope]?.frame, !WindowMoveLimits.isValid(frame.origin) { return }
        cancelMoveWindowAsync(scope: scope)
        guard !didShutdown else { return }
        let move = WindowMove(scope: scope, target: target, event: event, asynchronous: asynchronous,
                              ignoreSticky: ignoreSticky, forceOverlap: forceOverlap, security: security)
        windowMoves[scope] = move
        guard let window = characterWindows[scope] else {
            finishMove(move, canceled: true)
            return
        }
        let start = window.frame.origin
        if time <= 0 || start == target {
            if asynchronous {
                DispatchQueue.main.async { [weak self, weak move] in
                    guard let self, let move, self.windowMoves[scope] === move else { return }
                    self.characterWindows[scope]?.setFrameOrigin(target)
                    self.finishMove(move, canceled: false)
                }
            } else {
                window.setFrameOrigin(target)
                finishMove(move, canceled: false)
            }
            return
        }

        if !asynchronous {
            playbackQueue.prepend(.waitForMove(scope: scope, id: move.id))
        }
        let duration = TimeInterval(time) / 1000
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak move] timer in
            guard let self, let move, self.windowMoves[scope] === move else {
                timer.invalidate()
                return
            }
            guard let window = self.characterWindows[scope] else {
                self.finishMove(move, canceled: true)
                return
            }
            let progress = (ProcessInfo.processInfo.systemUptime - move.started) / duration
            let t = Self.moveAnimationProgress(progress, method: method)
            window.setFrameOrigin(CGPoint(x: start.x + (target.x - start.x) * t,
                                          y: start.y + (target.y - start.y) * t))
            EventBridge.shared.checkMovingWindows()
            if progress >= 1 { self.finishMove(move, canceled: false) }
        }
        move.timer = timer
        EventBridge.shared.checkMovingWindows()
        RunLoop.main.add(timer, forMode: .common)
    }

    static func moveAnimationProgress(_ progress: Double, method: String) -> Double {
        let t = min(1, max(0, progress))
        switch method.lowercased() {
        case "in", "easein", "ease-in": return t * t
        case "out", "easeout", "ease-out": return 1 - (1 - t) * (1 - t)
        case "inout", "ease", "easeinout", "ease-in-out": return t * t * (3 - 2 * t)
        default: return t
        }
    }

    private func finishMove(_ move: WindowMove, canceled: Bool, notify: Bool = true) {
        let scope = move.scope
        guard windowMoves[scope] === move else { return }
        windowMoves.removeValue(forKey: scope)
        move.timer?.invalidate()
        guard notify else { return }

        let frame = characterWindows[scope]?.frame
        if let frame, let x = Int(exactly: frame.minX.rounded(.towardZero)),
           let y = Int(exactly: frame.minY.rounded(.towardZero)) {
            rememberCharacterPosition(x: x, y: y, scope: scope)
        }
        guard !move.event.isEmpty else { return }
        let event = move.event.hasPrefix("On") ? move.event : EventID.OnMoveComplete.rawValue
        let elapsed = Int(exactly: ((ProcessInfo.processInfo.systemUptime - move.started) * 1000).rounded(.down)) ?? 0
        var refs = [move.event, String(scope), canceled || frame == nil ? "canceled" : "complete",
                    "", "", "", "", String(elapsed)]
        if let frame {
            func pixel(_ value: CGFloat) -> String {
                Int(exactly: value.rounded()).map(String.init) ?? ""
            }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            refs[3] = pixel(frame.minX)
            refs[4] = pixel(top - frame.maxY)
            refs[5] = canceled ? pixel(move.target.x - frame.minX) : "0"
            refs[6] = canceled ? pixel(frame.minY - move.target.y) : "0"
        }
        let params = Dictionary(uniqueKeysWithValues: refs.enumerated().map { ("Reference\($0.offset)", $0.element) })
        if move.asynchronous {
            let epoch = moveEpoch
            // A GET response may replace playback. Never reenter the script
            // currently installing a replacement move.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.moveEpoch == epoch else { return }
                EventBridge.shared.requestCustom(event, params: params, to: self, security: move.security)
            }
        } else {
            EventBridge.shared.notifyCustom(event, params: params, to: self,
                                            ignoreResponseScript: true, security: move.security)
        }
    }

    func cancelMoveWindowAsync(scope: Int?) {
        if let scope {
            if let move = windowMoves[scope] { finishMove(move, canceled: true) }
        } else {
            for move in windowMoves.values { finishMove(move, canceled: true) }
        }
    }

    func discardWindowMoves() {
        moveEpoch &+= 1
        for move in windowMoves.values { finishMove(move, canceled: true, notify: false) }
    }

    func executeMoveCommand(args: [String], async: Bool, security: ShioriSecurityContext = .local) {
        guard let spec = parseMoveCommand(args: args) else { return }
        if args.first?.lowercased() == "cancel" {
            cancelMoveWindowAsync(scope: spec.scopeID)
            return
        }
        let scope = spec.scopeID ?? currentScope
        let target = resolveMoveTarget(scope: scope, spec: spec) ?? .zero
        startMove(scope: scope, target: target, time: spec.time, method: spec.method, asynchronous: async,
                  ignoreSticky: spec.ignoreStickyWindow, event: spec.event, forceOverlap: spec.forceOverlap,
                  security: security)
    }

    func resizeWindow(scope: Int, width: Int?, height: Int?, time: Int) {
        DispatchQueue.main.async {
            guard let window = self.characterWindows[scope] else {
                Log.info("[GhostManager] No window found for resize scope \(scope)")
                return
            }
            let newWidth = max(1, width ?? Int(window.frame.width))
            let newHeight = max(1, height ?? Int(window.frame.height))
            let targetFrame = NSRect(
                x: window.frame.origin.x,
                y: window.frame.origin.y,
                width: CGFloat(newWidth),
                height: CGFloat(newHeight)
            )
            if time > 0 {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = TimeInterval(time) / 1000.0
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    window.animator().setFrame(targetFrame, display: true)
                }
            } else {
                window.setFrame(targetFrame, display: true)
            }
            Log.debug("[GhostManager] Resized scope \(scope) to \(newWidth)x\(newHeight)")
        }
    }

    func executeResizeCommand(args: [String]) {
        guard let spec = parseResizeCommand(args: args) else { return }
        let scopeID = spec.scopeID ?? currentScope
        resizeWindow(scope: scopeID, width: spec.width, height: spec.height, time: spec.time)
    }

    private func parseMoveCommand(args: [String]) -> MoveCommandSpec? {
        var spec = MoveCommandSpec()
        guard !args.isEmpty else { return nil }

        if args.first?.lowercased() == "cancel" {
            spec.method = "cancel"
            if args.count >= 2 {
                guard let scope = WindowMoveLimits.parse(args[1], in: WindowMoveLimits.scopes) else { return nil }
                spec.scopeID = scope
            }
            return spec
        }

        if args.contains(where: { $0.hasPrefix("--") }) {
            // --option is repeatable. Do not collapse arguments into a dictionary.
            for arg in args where arg.hasPrefix("--") {
                let parts = arg.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let value = String(parts[1])
                switch parts[0].lowercased() {
                case "x", "y":
                    guard let axis = parseLegacyMoveAxis(value) else { return nil }
                    if parts[0].lowercased() == "x" { spec.x = axis.value } else { spec.y = axis.value }
                case "time":
                    guard let time = WindowMoveLimits.parse(value, in: WindowMoveLimits.milliseconds) else { return nil }
                    spec.time = time
                case "base": spec.base = value
                case "base-offset": spec.baseOffset = value
                case "move-offset": spec.moveOffset = value
                case "method", "ease": spec.method = value
                case "event", "async":
                    guard !value.contains(where: { $0.isNewline || $0.isASCII && $0.asciiValue == 0 }) else { return nil }
                    spec.event = value
                case "scope", "scopeid":
                    guard let scope = WindowMoveLimits.parse(value, in: WindowMoveLimits.scopes) else { return nil }
                    spec.scopeID = scope
                case "option":
                    if value.lowercased() == "ignore-sticky-window" { spec.ignoreStickyWindow = true }
                    if value.lowercased() == "force-overlap-events" { spec.forceOverlap = true }
                default: break
                }
            }
            return spec
        }

        guard args.count >= 2,
              let xAxis = parseLegacyMoveAxis(args[0]),
              let yAxis = parseLegacyMoveAxis(args[1]) else { return nil }
        // Legacy SSP syntax allows "fix" for either axis to retain its
        // current coordinate. Keep nil here so resolveMoveTarget can use the
        // current frame instead of rejecting the whole command.
        spec.x = xAxis.value
        spec.y = yAxis.value
        if args.count >= 3, !args[2].isEmpty {
            guard let time = WindowMoveLimits.parse(args[2], in: WindowMoveLimits.milliseconds) else { return nil }
            spec.time = time
        }
        if args.count >= 4 {
            let base = args[3].lowercased()
            if ["screen", "primaryscreen", "global", "me"].contains(base) || Int(base) != nil || base.contains("/") {
                spec.base = args[3]
                if args.count >= 5 { spec.baseOffset = args[4] }
                if args.count >= 6 { spec.moveOffset = args[5] }
            } else {
                // Legacy Ourin method,scope extension.
                spec.method = base
                if args.count >= 5, !args[4].isEmpty {
                    guard let scope = WindowMoveLimits.parse(args[4], in: WindowMoveLimits.scopes) else { return nil }
                    spec.scopeID = scope
                }
            }
        }
        return spec
    }

    private func parseResizeCommand(args: [String]) -> ResizeCommandSpec? {
        var spec = ResizeCommandSpec()
        guard !args.isEmpty else { return nil }

        if args.contains(where: { $0.hasPrefix("--") }) {
            for arg in args where arg.hasPrefix("--") {
                let parts = arg.dropFirst(2).split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                let key = parts[0].lowercased()
                let value = parts[1]
                switch key {
                case "width", "w":
                    spec.width = Int(value)
                case "height", "h":
                    spec.height = Int(value)
                case "time":
                    spec.time = Int(value) ?? 0
                case "scope", "scopeid":
                    spec.scopeID = Int(value)
                default:
                    break
                }
            }
            return spec.width != nil || spec.height != nil ? spec : nil
        }

        guard let width = Int(args[0]) else { return nil }
        spec.width = width
        if args.count >= 2 {
            spec.height = Int(args[1])
        }
        if args.count >= 3 {
            spec.time = Int(args[2]) ?? 0
        }
        if args.count >= 4 {
            spec.scopeID = Int(args[3])
        }
        return spec
    }

    private func resolveMoveTarget(scope: Int, spec: MoveCommandSpec) -> CGPoint? {
        guard let window = characterWindows[scope] else { return nil }
        let currentFrame = window.frame

        // SSP 互換: --base 省略時は screen（キャラがいるモニタの左上原点）。
        let baseRect = resolveMoveBaseRect(scope: scope, spec: spec, window: window) ?? currentFrame
        let origin = Self.moveTargetOrigin(
            current: currentFrame,
            base: baseRect,
            baseOffset: spec.baseOffset,
            moveOffset: spec.moveOffset,
            x: spec.x,
            y: spec.y
        )
        return CGPoint(x: origin.x.rounded(), y: origin.y.rounded())
    }

    /// SSP の `\![move]` 座標を Cocoa のウィンドウ原点へ変換する。
    /// UKADOC: X/Y は基準の左上を原点とし、+Y は下向き（`--Y=-400` は上方向）。
    /// `--base-offset` は基準矩形上の点、`--move-offset` は移動するウィンドウ上の点（いずれも既定 left.top）で、
    /// 「ウィンドウの move-offset 点を、基準の base-offset 点から (X, Y) 離れた位置へ置く」。
    /// 省略した軸（"fix"）は現在の位置を保つ。
    static func moveTargetOrigin(current: CGRect, base: CGRect, baseOffset: String?, moveOffset: String?, x: Int?, y: Int?) -> CGPoint {
        // 下向き座標 v = -cocoaY で計算する（矩形の上辺 v = -maxY）
        let baseAnchor = topDownAnchor(token: baseOffset, rect: base)
        let moveAnchor = topDownAnchor(token: moveOffset, rect: current)
        let moveDX = moveAnchor.x - current.minX
        let moveDV = moveAnchor.y - (-current.maxY)
        let left = x.map { baseAnchor.x + CGFloat($0) - moveDX } ?? current.minX
        let topV = y.map { baseAnchor.y + CGFloat($0) - moveDV } ?? -current.maxY
        return CGPoint(x: left, y: -topV - current.height)
    }

    /// `left.top` 形式の点を、x は Cocoa のまま、y を下向き座標（-cocoaY）で返す。不明・省略は left/top。
    private static func topDownAnchor(token: String?, rect: CGRect) -> CGPoint {
        let parts = (token ?? "").lowercased().split(separator: ".", maxSplits: 1).map(String.init)
        let horizontal = parts.first ?? "left"
        let vertical = parts.count == 2 ? parts[1] : "top"
        let x: CGFloat
        switch horizontal {
        case "right": x = rect.maxX
        case "center", "middle": x = rect.midX
        default: x = rect.minX
        }
        let v: CGFloat
        switch vertical {
        case "bottom": v = -rect.minY
        case "center", "middle": v = -rect.midY
        default: v = -rect.maxY
        }
        return CGPoint(x: x, y: v)
    }

    private func resolveMoveBaseRect(scope: Int, spec: MoveCommandSpec, window: NSWindow) -> CGRect? {
        let base = spec.base?.lowercased() ?? "screen"
        switch base {
        case "screen":
            // キャラクターウィンドウがあるモニタ（の全体矩形）の左上が原点
            return (window.screen ?? NSScreen.main)?.frame
        case "primaryscreen", "global":
            return NSScreen.screens.first?.frame
        case "me", "window", "current":
            return characterWindows[scope]?.frame
        default:
            if let separator = base.lastIndex(of: "/"), let id = Int(base[base.index(after: separator)...]) {
                return EventBridge.shared.moveBaseFrame(sakuraName: String(base[..<separator]), scope: id)
            }
            if let value = Int(base) {
                return characterWindows[value]?.frame
            }
            if base.hasPrefix("scope"), let value = Int(base.replacingOccurrences(of: "scope", with: "")) {
                return characterWindows[value]?.frame
            }
            if base.hasPrefix("p["), base.hasSuffix("]"), let value = Int(base.dropFirst(2).dropLast()) {
                return characterWindows[value]?.frame
            }
            return nil
        }
    }

    private func parseLongOptions(_ args: [String]) -> (named: [String: String], positional: [String]) {
        var named: [String: String] = [:]
        var positional: [String] = []
        for arg in args {
            guard arg.hasPrefix("--") else {
                positional.append(arg)
                continue
            }
            let body = String(arg.dropFirst(2))
            let parts = body.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                named[parts[0].lowercased()] = parts[1]
            } else {
                named[parts[0].lowercased()] = "true"
            }
        }
        return (named, positional)
    }

    private func parseWaitFlag(_ named: [String: String], fallback: String?) -> Bool {
        if let wait = named["wait"]?.lowercased() {
            return wait == "1" || wait == "true" || wait == "yes"
        }
        guard let fallback = fallback?.lowercased() else { return false }
        return fallback == "wait" || fallback == "--wait" || fallback == "true"
    }

    private func parseLegacyMoveAxis(_ token: String) -> (value: Int?, fixed: Bool)? {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty || normalized.lowercased() == "fix" {
            return (nil, true)
        }
        guard let value = WindowMoveLimits.parse(normalized, in: WindowMoveLimits.coordinates) else { return nil }
        return (value, false)
    }

    func executeSetScalingCommand(args: [String], enqueueWaitAtFront: Bool = false) {
        guard args.count >= 3 else { return }
        let params = Array(args.dropFirst(2))
        let parsed = parseLongOptions(params)

        let xPercent: Double?
        let yPercent: Double?
        let timeMs: Double
        let wait: Bool

        if !parsed.named.isEmpty {
            xPercent = Double(parsed.named["x"] ?? parsed.named["scaling"] ?? parsed.positional.first ?? "")
            yPercent = Double(parsed.named["y"] ?? parsed.positional.dropFirst().first ?? "")
            timeMs = Double(parsed.named["time"] ?? parsed.positional.dropFirst(2).first ?? "0") ?? 0
            wait = parseWaitFlag(parsed.named, fallback: parsed.positional.dropFirst(3).first)
        } else {
            xPercent = Double(params[0])
            yPercent = params.count >= 2 ? Double(params[1]) : nil
            timeMs = params.count >= 3 ? (Double(params[2]) ?? 0) : 0
            wait = params.count >= 4 ? parseWaitFlag([:], fallback: params[3]) : false
        }

        guard let xPercent else { return }
        let targetScaleX = xPercent / 100.0
        let targetScaleY = (yPercent ?? xPercent) / 100.0
        let scope = currentScope
        let animationKey = "scaling:\(scope)"

        if Thread.isMainThread {
            animateUserScaling(
                scope: scope,
                targetX: targetScaleX,
                targetY: targetScaleY,
                duration: timeMs / 1000.0
            )
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.animateUserScaling(
                    scope: scope,
                    targetX: targetScaleX,
                    targetY: targetScaleY,
                    duration: timeMs / 1000.0
                )
            }
        }

        if wait && timeMs > 0 {
            let waitUnit: GhostManager.PlaybackUnit = .waitForVisualEffect(animationKey)
            if enqueueWaitAtFront {
                playbackQueue.prepend(waitUnit)
            } else {
                playbackQueue.append(waitUnit)
            }
        }
    }

    func executeSetAlphaCommand(args: [String], enqueueWaitAtFront: Bool = false) {
        guard args.count >= 3 else { return }
        let params = Array(args.dropFirst(2))
        let parsed = parseLongOptions(params)

        let alphaPercent: Double?
        let timeMs: Double
        let wait: Bool

        if !parsed.named.isEmpty {
            alphaPercent = Double(parsed.named["value"] ?? parsed.named["alpha"] ?? parsed.positional.first ?? "")
            timeMs = Double(parsed.named["time"] ?? parsed.positional.dropFirst().first ?? "0") ?? 0
            wait = parseWaitFlag(parsed.named, fallback: parsed.positional.dropFirst(2).first)
        } else {
            alphaPercent = Double(params[0])
            timeMs = params.count >= 2 ? (Double(params[1]) ?? 0) : 0
            wait = params.count >= 3 ? parseWaitFlag([:], fallback: params[2]) : false
        }

        guard let alphaPercent else { return }
        let scope = currentScope

        // UKADOC: negative values leave the current alpha unchanged and only
        // request a redraw.  Do not clamp them to zero (which would make the
        // character disappear).
        if alphaPercent < 0 {
            let redraw = { [weak self] in
                guard let self, let viewModel = self.characterViewModels[scope] else { return }
                viewModel.objectWillChange.send()
                Log.debug("[GhostManager] Redrew scope (scope) without changing alpha")
            }
            if Thread.isMainThread {
                redraw()
            } else {
                DispatchQueue.main.async(execute: redraw)
            }
            return
        }

        let targetAlpha = min(max(alphaPercent / 100.0, 0.0), 1.0)
        let animationKey = "alpha:\(scope)"

        if Thread.isMainThread {
            animateCharacterAlpha(
                scope: scope,
                target: targetAlpha,
                duration: timeMs / 1000.0
            )
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.animateCharacterAlpha(
                    scope: scope,
                    target: targetAlpha,
                    duration: timeMs / 1000.0
                )
            }
        }

        if wait && timeMs > 0 {
            let waitUnit: GhostManager.PlaybackUnit = .waitForVisualEffect(animationKey)
            if enqueueWaitAtFront {
                playbackQueue.prepend(waitUnit)
            } else {
                playbackQueue.append(waitUnit)
            }
        }
    }

    /// `set,scaling` の変化時間を SwiftUI の View 更新へ実際に反映する。
    /// `NSAnimationContext` は `@Published` の Double 代入を補間しないため、
    /// メイン RunLoop 上で値そのものを更新する。イベントは最終値に到達した時だけ発火する。
    private func animateUserScaling(scope: Int, targetX: Double, targetY: Double, duration: TimeInterval) {
        let key = "scaling:\(scope)"
        cancelVisualEffectAnimation(key: key)
        guard let viewModel = characterViewModels[scope] else { return }
        guard duration > 0 else {
            setUserScaling(scope: scope, x: targetX, y: targetY)
            return
        }

        let startX = viewModel.userScaleX
        let startY = viewModel.userScaleY
        let startBalloonX = balloonViewModels[scope]?.scaleX
        let startBalloonY = balloonViewModels[scope]?.scaleY
        let startDate = Date()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self, self.characterViewModels[scope] != nil else {
                timer.invalidate()
                return
            }
            let progress = min(1.0, max(0.0, Date().timeIntervalSince(startDate) / duration))
            let eased = Self.easeInOut(progress)
            let x = startX + (targetX - startX) * eased
            let y = startY + (targetY - startY) * eased
            let finished = progress >= 1.0
            self.setUserScaling(
                scope: scope,
                x: finished ? targetX : x,
                y: finished ? targetY : y,
                emitEvent: finished,
                eventBeforeXPercent: finished ? startX * 100.0 : nil,
                eventBeforeYPercent: finished ? startY * 100.0 : nil,
                eventBeforeBalloonX: finished ? startBalloonX : nil,
                eventBeforeBalloonY: finished ? startBalloonY : nil
            )
            if finished {
                timer.invalidate()
                self.visualEffectAnimationTimers.removeValue(forKey: key)
            }
        }
        visualEffectAnimationTimers[key] = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// `set,alpha` の時間変化を実値へ反映する。透明度はSHIORIイベントを持たないため、
    /// タイマー各フレームで ViewModel を更新し、最後のフレームで目標値を厳密に設定する。
    private func animateCharacterAlpha(scope: Int, target: Double, duration: TimeInterval) {
        let key = "alpha:\(scope)"
        cancelVisualEffectAnimation(key: key)
        guard let viewModel = characterViewModels[scope] else { return }
        guard duration > 0 else {
            viewModel.alpha = target
            return
        }

        let start = viewModel.alpha
        let startDate = Date()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self, let viewModel = self.characterViewModels[scope] else {
                timer.invalidate()
                return
            }
            let progress = min(1.0, max(0.0, Date().timeIntervalSince(startDate) / duration))
            let eased = Self.easeInOut(progress)
            viewModel.alpha = progress >= 1.0 ? target : start + (target - start) * eased
            if progress >= 1.0 {
                timer.invalidate()
                self.visualEffectAnimationTimers.removeValue(forKey: key)
            }
        }
        visualEffectAnimationTimers[key] = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelVisualEffectAnimation(key: String) {
        visualEffectAnimationTimers[key]?.invalidate()
        visualEffectAnimationTimers.removeValue(forKey: key)
    }

    private static func easeInOut(_ progress: Double) -> Double {
        let clamped = min(1.0, max(0.0, progress))
        return clamped * clamped * (3.0 - 2.0 * clamped)
    }

    private func parseScopeTokenList(_ tokens: [String]) -> [Int] {
        var result: [Int] = []
        for token in tokens {
            let lowered = token.lowercased()
            if lowered == "current" {
                result.append(currentScope)
                continue
            }
            if lowered == "all" {
                result.append(contentsOf: characterWindows.keys.sorted())
                continue
            }
            let split = token.split { [",", ";", "|", "/"].contains($0) }.map(String.init)
            for part in split {
                if let id = Int(part.trimmingCharacters(in: .whitespaces)) {
                    result.append(id)
                }
            }
        }
        var deduped: [Int] = []
        for id in result where !deduped.contains(id) {
            deduped.append(id)
        }
        return deduped
    }

    func executeSetZOrderCommand(args: [String]) {
        guard args.count >= 3 else { return }
        let tokens = Array(args.dropFirst(2))
        let parsed = parseLongOptions(tokens)
        let targetTokens = parsed.named["order"]?.split(separator: ",").map(String.init) ?? tokens
        let scopes = parseScopeTokenList(targetTokens)
        guard !scopes.isEmpty else { return }
        setWindowZOrder(scopes: scopes)
    }

    func executeSetStickyWindowCommand(args: [String]) {
        guard args.count >= 3 else { return }
        let tokens = Array(args.dropFirst(2))
        let parsed = parseLongOptions(tokens)
        var groups: [[Int]] = []

        if let groupSpec = parsed.named["group"] {
            let rawGroups = groupSpec.split(separator: "|").map(String.init)
            for raw in rawGroups {
                let ids = parseScopeTokenList([raw])
                if ids.count >= 2 { groups.append(ids) }
            }
        } else {
            let ids = parseScopeTokenList(tokens)
            if ids.count >= 2 { groups.append(ids) }
        }

        guard !groups.isEmpty else { return }
        resetStickyWindow()
        for group in groups {
            let master = group[0]
            let followers = Array(group.dropFirst())
            setStickyWindow(masterScope: master, followerScopes: followers)
        }
    }
    
    /// Even without a saved position, honor the ghost's own free-layout defaults.
    private func characterPlacement(scope: Int) -> (Int, Int)? {
        if resourceManager.remembersWindowPositions {
            guard let x = resourceManager.getCharDefaultLeft(scope: scope),
                  let y = resourceManager.getCharDefaultTop(scope: scope) else { return nil }
            return (x, y)
        }
        guard let config = ghostConfig else { return nil }
        switch scope {
        case 0 where (config.sakuraAlignment ?? config.alignmentToDesktop) == .free:
            if let x = config.sakuraDefaultLeft, let y = config.sakuraDefaultTop { return (x, y) }
        case 1 where (config.keroAlignment ?? config.alignmentToDesktop) == .free:
            if let x = config.keroDefaultLeft, let y = config.keroDefaultTop { return (x, y) }
        default:
            if let x = config.charDefaultLeft[scope], let y = config.charDefaultTop[scope] { return (x, y) }
        }
        return nil
    }

    /// Set window position for specific scope
    func setWindowPosition(x: Int, y: Int, scopeID: Int) {
        Log.debug("[GhostManager] Setting window position for scope \(scopeID) to (\(x), \(y))")
        DispatchQueue.main.async {
            guard let window = self.characterWindows[scopeID] else {
                Log.info("[GhostManager] No window found for scope \(scopeID)")
                return
            }
            
            let newFrame = NSRect(x: CGFloat(x), y: CGFloat(y), width: window.frame.width, height: window.frame.height)
            window.setFrame(newFrame, display: true)
            
            // Lock window position (prevent user dragging)
            window.isMovable = false
            
            // Save position
            self.rememberCharacterPosition(x: x, y: y, scope: scopeID)
            
            Log.info("[GhostManager] Scope \(scopeID) position locked to (\(x), \(y))")
        }
    }
    
    /// Reset window position to default (allow user movement)
    func resetWindowPosition() {
        Log.debug("[GhostManager] Resetting window positions")
        DispatchQueue.main.async {
            for (scope, window) in self.characterWindows {
                // Unlock window movement
                window.isMovable = true
                
                // Restore default position if available
                if let (x, y) = self.characterPlacement(scope: scope), x != 0 || y != 0 {
                    let newFrame = Self.clampToVisibleScreens(
                        NSRect(x: CGFloat(x), y: CGFloat(y), width: window.frame.width, height: window.frame.height),
                        visibleFrames: NSScreen.screens.map(\.visibleFrame)
                    )
                    window.setFrame(newFrame, display: true)
                }
                
                Log.info("[GhostManager] Scope \(scope) position unlocked")
            }
        }
    }
    
    /// Set Z-order (window layering)
    func setWindowZOrder(scopes: [Int]) {
        Log.debug("[GhostManager] Setting Z-order: \(scopes)")
        DispatchQueue.main.async {
            self.windowZOrderScopes = scopes
            self.applyWindowZOrder(scopes: scopes)
            Log.info("[GhostManager] Z-order set successfully")
        }
    }

    private func applyWindowZOrder(scopes: [Int]) {
        // Order windows from back to front based on scopes array.
        for (index, scope) in scopes.enumerated() {
            guard let window = characterWindows[scope] else { continue }
            guard characterWindowHasLoadedSurface(window) else {
                window.orderOut(nil)
                continue
            }
            if index == scopes.count - 1 {
                _ = orderCharacterWindowIfLoaded(window)
            } else if let nextWindow = characterWindows[scopes[index + 1]] {
                if characterWindowHasLoadedSurface(nextWindow) {
                    window.order(.below, relativeTo: nextWindow.windowNumber)
                } else {
                    _ = orderCharacterWindowIfLoaded(window)
                }
            }
        }
    }
    
    /// Reset Z-order to default
    func resetWindowZOrder() {
        Log.debug("[GhostManager] Resetting Z-order to default")
        DispatchQueue.main.async {
            self.windowZOrderScopes = nil
            // Restore default floating window level for all
            for (scope, window) in self.characterWindows {
                window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)))
                _ = self.orderCharacterWindowIfLoaded(window)
                Log.info("[GhostManager] Scope \(scope) Z-order reset")
            }
        }
    }
    
    /// Set sticky window (window follows another window)
    func setStickyWindow(masterScope: Int, followerScopes: [Int]) {
        Log.debug("[GhostManager] Setting sticky windows: \(followerScopes) follow scope \(masterScope)")
        DispatchQueue.main.async {
            // Store relationships
            self.stickyWindowRelationships[masterScope] = Set(followerScopes)
            self.captureStickyWindowOffsets(masterScope: masterScope)
            
            // Add observer for master window movement
            // 同じ親窓の購読が重ならないよう、前回分を外してから登録し直す。
            if let previous = self.stickyWindowObservers.removeValue(forKey: masterScope) {
                NotificationCenter.default.removeObserver(previous)
            }
            if let masterWindow = self.characterWindows[masterScope] {
                // queue: nil なので、従来のセレクタ購読と同じく通知を投げたスレッド上で同期的に呼ばれる。
                self.stickyWindowObservers[masterScope] = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification,
                    object: masterWindow,
                    queue: nil
                ) { [weak self] notification in
                    self?.stickyMasterWindowMoved(notification)
                }
                Log.info("[GhostManager] Sticky window relationships established")
            }
        }
    }
    
    @objc func stickyMasterWindowMoved(_ notification: Notification) {
        guard let masterWindow = notification.object as? NSWindow,
              let masterScope = characterWindows.first(where: { $0.value == masterWindow })?.key,
              let followers = stickyWindowRelationships[masterScope] else {
            return
        }

        if windowMoves[masterScope]?.ignoreSticky == true {
            return
        }
        
        let masterFrame = masterWindow.frame
        
        // Move all follower windows using the relative positions captured when the
        // sticky relationship was established. A missing offset means that the
        // follower did not have a window yet; do not invent a position for it.
        for followerScope in followers {
            guard let followerWindow = characterWindows[followerScope],
                  let offset = stickyWindowOffsets[masterScope]?[followerScope] else { continue }
            let origin = Self.stickyFollowerOrigin(masterOrigin: masterFrame.origin, offset: offset)
            var newFrame = followerWindow.frame
            newFrame.origin = origin
            followerWindow.setFrame(newFrame, display: true)
        }
    }

    private func captureStickyWindowOffsets(masterScope: Int) {
        guard let masterWindow = characterWindows[masterScope] else {
            stickyWindowOffsets[masterScope] = [:]
            return
        }

        let masterOrigin = masterWindow.frame.origin
        stickyWindowOffsets[masterScope] = Dictionary(
            uniqueKeysWithValues: (stickyWindowRelationships[masterScope] ?? []).compactMap { followerScope in
                guard let followerWindow = characterWindows[followerScope] else { return nil }
                return (followerScope, Self.stickyOffset(masterOrigin: masterOrigin, followerOrigin: followerWindow.frame.origin))
            }
        )
    }

    static func stickyOffset(masterOrigin: CGPoint, followerOrigin: CGPoint) -> CGPoint {
        CGPoint(x: followerOrigin.x - masterOrigin.x, y: followerOrigin.y - masterOrigin.y)
    }

    static func stickyFollowerOrigin(masterOrigin: CGPoint, offset: CGPoint) -> CGPoint {
        CGPoint(x: masterOrigin.x + offset.x, y: masterOrigin.y + offset.y)
    }
    
    /// sticky 窓の親窓移動の observer をすべて解除する（block observer は `removeObserver(self)` では外れない）。
    func removeStickyWindowObservers() {
        for observer in stickyWindowObservers.values {
            NotificationCenter.default.removeObserver(observer)
        }
        stickyWindowObservers.removeAll()
    }

    /// Reset sticky window relationships
    func resetStickyWindow() {
        Log.debug("[GhostManager] Resetting sticky window relationships")
        DispatchQueue.main.async {
            // sticky 用の observer だけを外す。窓位置の保存・バルーン追従
            // （characterWindowDidChangeFrame）の didMove 購読は残す。
            self.removeStickyWindowObservers()
            
            // Clear relationships
            self.stickyWindowRelationships.removeAll()
            self.stickyWindowOffsets.removeAll()
            
            Log.info("[GhostManager] All sticky window relationships removed")
        }
    }
    
    /// Reset all window positions to default
    func executeResetWindowPos() {
        Log.debug("[GhostManager] Executing window position reset")

        // SSP互換: 位置初期化メニュー相当の操作では先にイベントをGETで発火し、
        // 応答スクリプトが返らない場合だけ標準の位置リセットを実行する。
        // EventBridge.request は未登録ゴースト／204応答を false として返すため、
        // イベント処理が利用できない場合も従来どおり既定処理へフォールバックする。
        guard !EventBridge.shared.request(.OnResetWindowPos, to: self) else { return }

        DispatchQueue.main.async {
            // 保存位置は移動のたびに上書きされる「現在位置」なので、それへ戻しても
            // リセットにならない。起動時と同じ既定配置へ並べ直す（移動後の位置は
            // characterWindowDidChangeFrame が保存する）。
            // まだ窓が無いスコープの保存位置も消し、次に生成されたとき既定配置になるようにする。
            for scope in self.resourceManager.savedExtraCharacterPositionScopes()
            where self.characterWindows[scope] == nil {
                self.resourceManager.setCharDefaultLeft(scope: scope, value: nil)
                self.resourceManager.setCharDefaultTop(scope: scope, value: nil)
            }
            for scope in self.characterWindows.keys.sorted() {
                guard let window = self.characterWindows[scope] else { continue }
                self.positionWindowAtDefault(scope: scope, window: window)
                
                // Unlock window
                window.isMovable = true
            }
            
            Log.info("[GhostManager] All window positions reset")
        }
    }
    
    /// 起動時の既定配置: 可視領域の右下から scope 0（さくら）を置き、scope 1 以降を
    /// 左へ重ならないように並べる。下端は Dock を除いた可視領域の下端（Dock の直上）。
    /// `previousLeftEdge` は 1 つ前のスコープの窓の左端。分かっていればその左隣へ置く。
    /// 左側に収まらない場合は可視領域の左端へ寄せ、遅延生成した盤面なども操作できるようにする。
    static func defaultCharacterFrame(
        scope: Int,
        size: NSSize,
        visibleFrame: NSRect,
        previousLeftEdge: CGFloat? = nil
    ) -> NSRect {
        let margin: CGFloat = 10
        let x: CGFloat
        if scope > 0, let previousLeftEdge {
            x = previousLeftEdge - margin - size.width
        } else {
            let baseX = visibleFrame.maxX - size.width - 20
            x = baseX - CGFloat(scope) * (size.width + margin)
        }
        let frame = NSRect(x: x, y: visibleFrame.minY, width: size.width, height: size.height)
        return clampToVisibleScreens(frame, visibleFrames: [visibleFrame])
    }

    /// Position window at default location based on scope
    func positionWindowAtDefault(scope: Int, window: NSWindow) {
        guard let screen = NSScreen.main else { return }
        let frame = Self.defaultCharacterFrame(
            scope: scope,
            size: window.frame.size,
            visibleFrame: screen.visibleFrame,
            previousLeftEdge: scope > 0 ? characterWindows[scope - 1]?.frame.minX : nil
        )
        isApplyingDefaultLayout = true
        window.setFrame(frame, display: true)
        isApplyingDefaultLayout = false
        defaultLayoutLeftEdges[scope] = frame.minX
    }

    /// 既定配置にあるスコープを、現在の窓の幅（＝サーフェスの幅）で並べ直す。
    /// サーフェス読み込みで窓の大きさが変わった後に呼ぶ。y は変えない（デスクトップ整列に任せる）。
    func relayoutDefaultCharacterWindows() {
        guard !defaultLayoutLeftEdges.isEmpty, let screen = NSScreen.main else { return }
        for scope in characterWindows.keys.sorted() {
            guard defaultLayoutLeftEdges[scope] != nil, let window = characterWindows[scope],
                  osuwariTracker?.ownsPosition(of: scope) != true else { continue }
            let target = Self.defaultCharacterFrame(
                scope: scope,
                size: window.frame.size,
                visibleFrame: screen.visibleFrame,
                previousLeftEdge: scope > 0 ? characterWindows[scope - 1]?.frame.minX : nil
            )
            defaultLayoutLeftEdges[scope] = target.minX
            guard window.frame.minX != target.minX else { continue }
            isApplyingDefaultLayout = true
            window.setFrameOrigin(NSPoint(x: target.minX, y: window.frame.minY))
            isApplyingDefaultLayout = false
        }
    }
    
    // MARK: - Display Settings Commands
    
    /// Set window state (stayontop, minimize, etc.)
    func setWindowState(state: String) {
        Log.debug("[GhostManager] Setting window state: \(state)")
        DispatchQueue.main.async {
            guard let window = self.characterWindows[self.currentScope] else { return }
            
            let stateLC = state.lowercased()
            if stateLC == "stayontop" || stateLC == "topmost" {
                window.level = .floating
                self.explicitStayOnTopScopes.insert(self.currentScope)
                self.osuwariTracker?.noteLevel(window.level, for: self.currentScope)
                Log.info("[GhostManager] Window set to stay on top")
            } else if stateLC == "!stayontop" || stateLC == "normal" {
                window.level = .normal
                self.explicitStayOnTopScopes.remove(self.currentScope)
                self.osuwariTracker?.noteLevel(window.level, for: self.currentScope)
                Log.info("[GhostManager] Window stay on top disabled")
            } else if stateLC == "minimize" {
                if !window.isMiniaturized {
                    if let scope = self.characterWindows.first(where: { $0.value === window })?.key {
                        self.pendingWindowStateReasons[scope] = "script"
                    }
                    window.miniaturize(nil)
                }
                Log.info("[GhostManager] Window minimized")
            } else if stateLC == "maximize" {
                guard self.orderCharacterWindowIfLoaded(window, makeKey: true) else { return }
                if !window.isZoomed {
                    window.zoom(nil)
                }
                Log.info("[GhostManager] Window maximized")
            } else if stateLC == "restore" {
                guard self.orderCharacterWindowIfLoaded(window) else { return }
                if window.isMiniaturized {
                    if let scope = self.characterWindows.first(where: { $0.value === window })?.key {
                        self.pendingWindowStateReasons[scope] = "script"
                    }
                    window.deminiaturize(nil)
                }
                if window.isZoomed {
                    window.zoom(nil)
                }
                Log.info("[GhostManager] Window restored")
            } else if stateLC == "hide" {
                window.orderOut(nil)
                Log.info("[GhostManager] Window hidden")
            } else if stateLC == "show" {
                guard self.orderCharacterWindowIfLoaded(window) else { return }
                Log.info("[GhostManager] Window shown")
            } else if stateLC == "focus" || stateLC == "activate" {
                guard self.orderCharacterWindowIfLoaded(window, makeKey: true) else { return }
                NSApp.activate(ignoringOtherApps: true)
                Log.info("[GhostManager] Window focused")
            }
        }
    }

    func setCurrentWindowHidden(_ hidden: Bool) {
        DispatchQueue.main.async {
            guard let window = self.characterWindows[self.currentScope] else { return }
            if hidden {
                window.orderOut(nil)
            } else {
                _ = self.orderCharacterWindowIfLoaded(window)
            }
        }
    }

    func focusCurrentWindow() {
        DispatchQueue.main.async {
            guard let window = self.characterWindows[self.currentScope] else { return }
            guard self.orderCharacterWindowIfLoaded(window, makeKey: true) else { return }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func maximizeCurrentWindow() {
        DispatchQueue.main.async {
            guard let window = self.characterWindows[self.currentScope] else { return }
            guard self.orderCharacterWindowIfLoaded(window, makeKey: true) else { return }
            if !window.isZoomed {
                window.zoom(nil)
            }
        }
    }

    /// 画像未ロードのキャラクター窓は、z-order や表示コマンドからも表示しない。
    ///
    /// 起動直後や `\p[N]` で先に作られた窓に SERIKO オーバーレイだけが入ると、
    /// 目元などの画像片が単独で浮いて見える。サーフェス画像の設定は
    /// `GhostManager+Surface.updateSurface` だけが表示を許可するため、その他の
    /// order-front 経路もここで同じ条件に揃える。
    @discardableResult
    private func orderCharacterWindowIfLoaded(
        _ window: NSWindow,
        makeKey: Bool = false
    ) -> Bool {
        guard characterWindowHasLoadedSurface(window) else {
            window.orderOut(nil)
            return false
        }

        if makeKey {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        return true
    }

    private func characterWindowHasLoadedSurface(_ window: NSWindow) -> Bool {
        guard let scope = characterWindows.first(where: { $0.value === window })?.key else {
            return false
        }
        return characterViewModels[scope]?.image != nil
    }

    // MARK: - 見切れ / 重なり 判定 (UKADOC OnSecondChange Reference1 / Reference2)

    /// 見切れ（screen cutoff）状態のスコープ ID リストを返す。
    /// キャラクターウィンドウが所属スクリーンの可視フレーム外にはみ出している場合に見切れと判定する。
    /// - Returns: 該当スコープ ID を数値順にカンマ区切りした文字列（none → 空文字列）
    func mikireScopes() -> String {
        guard !UserDefaults.standard.bool(forKey: "ghost.nomikire") else { return "" }
        let scopes = collectVisibleCharacterFrames()
        var hit: [Int] = []
        for (scope, frame, screenFrame) in scopes {
            // 可視フレームに完全に含まれていなければ見切れ
            if !screenFrame.contains(frame) {
                hit.append(scope)
            }
        }
        return hit.sorted().map(String.init).joined(separator: ",")
    }

    /// 重なり（overlap with another character window）状態のスコープ ID リストを返す。
    /// 同一ゴーストの他キャラウィンドウと矩形が交差している場合に重なりと判定する。
    /// - Returns: 該当スコープ ID を数値順にカンマ区切りした文字列（none → 空文字列）
    func kasanariScopes() -> String {
        guard !UserDefaults.standard.bool(forKey: "ghost.nokasanari") else { return "" }
        let scopes = collectVisibleCharacterFrames()
        var hit: Set<Int> = []
        for i in 0..<scopes.count {
            let (a, fa, _) = scopes[i]
            for j in (i+1)..<scopes.count {
                let (b, fb, _) = scopes[j]
                if fa.intersects(fb) {
                    hit.insert(a)
                    hit.insert(b)
                }
            }
        }
        return hit.sorted().map(String.init).joined(separator: ",")
    }

    func overlapRatio(scope: Int) -> Int {
        let prefix = scope == 0 ? "sakura" : scope == 1 ? "kero" : "char\(scope)"
        let shared = "seriko.overlap.ratio"
        let key = "\(prefix).\(shared)"
        return shellOverlapRatios[key] ?? shellOverlapRatios[shared]
            ?? ghostConfig?.overlapRatios[key] ?? ghostConfig?.overlapRatios[shared] ?? 80
    }

    // Cache the nontransparent, top-left-relative bounds by image identity.
    // Window movement must not rescan every surface on every 100ms check.
    func opaqueBounds(_ image: NSImage) -> CGRect {
        if let cached = overlapImageBounds.object(forKey: image) { return cached.rectValue }
        let full = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width > 0, cg.height > 0, cg.width <= 16_777_216 / cg.height,
              let bitmap = CGContext(data: nil, width: cg.width, height: cg.height,
                                     bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = bitmap.data else { return full }
        bitmap.setBlendMode(.copy)
        bitmap.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var left = cg.width, right = -1, top = cg.height, bottom = -1
        for row in 0..<cg.height {
            let alpha = bytes.advanced(by: row * bitmap.bytesPerRow + 3)
            var x = 0
            while x < cg.width && alpha[x * 4] == 0 { x += 1 }
            if x == cg.width { continue }
            left = min(left, x)
            var r = cg.width - 1
            while r > x && alpha[r * 4] == 0 { r -= 1 }
            right = max(right, r)
            top = min(top, row)
            bottom = row
        }
        let bounds: CGRect
        if bottom >= top {
            let sx = full.width / CGFloat(cg.width), sy = full.height / CGFloat(cg.height)
            bounds = CGRect(x: CGFloat(left) * sx, y: CGFloat(top) * sy,
                            width: CGFloat(right - left + 1) * sx, height: CGFloat(bottom - top + 1) * sy)
        } else {
            bounds = .null
        }
        overlapImageBounds.setObject(NSValue(rect: bounds), forKey: image)
        return bounds
    }

    func overlapFrame(scope: Int, windowFrame: CGRect) -> CGRect {
        var frame = windowFrame
        if let vm = characterViewModels[scope], let image = vm.image, image.size.width > 0, image.size.height > 0 {
            var bounds = opaqueBounds(image)
            if bounds.isNull || bounds.width < 50 || bounds.height < 50 {
                for layer in vm.overlays where layer.alpha > 0 {
                    let layerBounds = opaqueBounds(layer.image)
                    if !layerBounds.isNull {
                        bounds = bounds.union(layerBounds.offsetBy(dx: layer.offset.x, dy: layer.offset.y))
                    }
                }
            }
            guard !bounds.isNull else { return .null }
            let sx = frame.width / image.size.width, sy = frame.height / image.size.height
            frame = CGRect(x: frame.minX + (bounds.minX + vm.serikoMoveOffset.x) * sx,
                           y: frame.maxY - (bounds.maxY + vm.serikoMoveOffset.y) * sy,
                           width: bounds.width * sx, height: bounds.height * sy)
        }
        let inset = (100 - CGFloat(overlapRatio(scope: scope))) / 200
        return frame.insetBy(dx: frame.width * inset, dy: frame.height * inset)
    }

    var movingScopeIDs: [Int: String] {
        var ids = windowMoves.mapValues(\.event)
        for (scope, move) in windowMoves where !move.ignoreSticky {
            for follower in stickyWindowRelationships[scope] ?? [] where ids[follower] == nil {
                if stickyWindowOffsets[scope]?[follower] != nil { ids[follower] = move.event }
            }
        }
        return ids
    }

    func allowsOverlapEvent(_ id: EventID, defaults: UserDefaults = .standard) -> Bool {
        let key = (id == .OnOffscreen || id == .OnOtherOffscreen) ? "ghost.nomikire" : "ghost.nokasanari"
        return !defaults.bool(forKey: key) || windowMoves.values.contains(where: \.forceOverlap)
    }

    /// Keep empty ID slots so Reference3 stays parallel to Reference2. A
    /// Sakura name can contain hyphens, so never split the label on "-".
    static func overlapReferences(current: String, previous: String, pairs: Bool,
                                  moving: [(label: String, event: String)]) -> [String: String] {
        let entries = (current + "\u{1}" + previous).split(separator: "\u{1}")
        let matched = moving.filter { label, _ in
            entries.contains { entry in
                pairs ? entry.hasPrefix(label + "-") || entry.hasSuffix("-" + label) : entry == label
            }
        }
        return ["Reference0": current, "Reference1": previous,
                "Reference2": matched.map(\.label).joined(separator: "\u{1}"),
                "Reference3": matched.map(\.event).joined(separator: "\u{1}")]
    }

    /// 表示中のキャラウィンドウについて (scope, ウィンドウ矩形, 所属スクリーンの可視矩形) を集める。
    /// 非表示／ミニ化中／所属スクリーン不明のウィンドウは除外する。
    private func collectVisibleCharacterFrames() -> [(scope: Int, frame: CGRect, screenVisible: CGRect)] {
        var result: [(scope: Int, frame: CGRect, screenVisible: CGRect)] = []
        for (scope, window) in characterWindows {
            guard window.isVisible, !window.isMiniaturized else { continue }
            let frame = overlapFrame(scope: scope, windowFrame: window.frame)
            guard !frame.isNull, frame.width > 0, frame.height > 0 else { continue }
            let screenVisible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            guard screenVisible.width > 0, screenVisible.height > 0 else { continue }
            result.append((scope, frame, screenVisible))
        }
        return result
    }

    // MARK: - OnOffscreen / OnOverlap（UKADOC: 状態遷移時に逐次通知、Reference0=現在 / Reference1=直前）

    /// OnOtherOffscreen / OnOtherOverlap 用に自ゴーストのキャラ矩形スナップショットを公開する。
    func characterFrameList() -> [(scope: Int, frame: CGRect, screenVisible: CGRect)] {
        collectVisibleCharacterFrames()
    }

    /// OnOffscreen Reference0: 見切れ中スコープ ID を \x01 区切りで昇順に並べる（該当なし → 空文字列）。
    static func offscreenRef0(frames: [(scope: Int, frame: CGRect, screenVisible: CGRect)]) -> String {
        frames.filter { !$0.screenVisible.contains($0.frame) }
            .map { $0.scope }
            .sorted()
            .map(String.init)
            .joined(separator: "\u{01}")
    }

    /// OnOverlap Reference0: 重なっているスコープ ID ペア（"小-大"）を \x01 区切りで並べる（該当なし → 空文字列）。
    static func overlapRef0(frames: [(scope: Int, frame: CGRect, screenVisible: CGRect)]) -> String {
        var pairs: [(Int, Int)] = []
        for i in 0..<frames.count {
            for j in (i + 1)..<frames.count {
                if frames[i].frame.intersects(frames[j].frame) {
                    let a = min(frames[i].scope, frames[j].scope)
                    let b = max(frames[i].scope, frames[j].scope)
                    pairs.append((a, b))
                }
            }
        }
        return pairs.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
            .map { "\($0.0)-\($0.1)" }
            .joined(separator: "\u{01}")
    }

    /// 見切れ／重なり状態の遷移を検出し、発火すべきイベントを返す（毎秒 tick から呼ばれる）。
    /// 初回はベースラインのみ確立してイベントを返さない。
    func overlapTransitionEvents() -> [(id: EventID, params: [String: String])] {
        let frames = collectVisibleCharacterFrames()
        let offscreen = Self.offscreenRef0(frames: frames)
        let overlap = Self.overlapRef0(frames: frames)
        var events: [(id: EventID, params: [String: String])] = []

        let moving = movingScopeIDs.sorted { $0.key < $1.key }.map { (label: String($0.key), event: $0.value) }
        if let prev = lastOffscreenRef0, prev != offscreen, allowsOverlapEvent(.OnOffscreen) {
            events.append((.OnOffscreen, Self.overlapReferences(current: offscreen, previous: prev,
                                                               pairs: false, moving: moving)))
        }
        lastOffscreenRef0 = offscreen
        if let prev = lastOverlapRef0, prev != overlap, allowsOverlapEvent(.OnOverlap) {
            events.append((.OnOverlap, Self.overlapReferences(current: overlap, previous: prev,
                                                             pairs: true, moving: moving)))
        }
        lastOverlapRef0 = overlap
        return events
    }
}

extension GhostManager {
    /// 保存位置から復元する窓を、いずれかの画面の可視領域（メニューバー・Dock を除く）へ収める。
    /// 最も重なる画面（重ならなければ先頭＝メイン画面）を選び、窓が収まるよう原点だけを動かす。
    /// 画面より大きい窓は左下を可視領域に合わせる。
    static func clampToVisibleScreens(_ frame: NSRect, visibleFrames: [NSRect]) -> NSRect {
        guard let first = visibleFrames.first else { return frame }
        let area: (NSRect) -> CGFloat = { r in
            let i = r.intersection(frame)
            return i.isNull ? 0 : i.width * i.height
        }
        let screen = visibleFrames.max { area($0) < area($1) }.flatMap { area($0) > 0 ? $0 : nil } ?? first
        var clamped = frame
        clamped.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
        clamped.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
        return clamped
    }
}
