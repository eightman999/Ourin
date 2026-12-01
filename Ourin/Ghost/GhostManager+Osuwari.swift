import AppKit
import CoreGraphics

final class OsuwariTracker {
    private struct Seat {
        let options: OsuwariOptions
        var position = OsuwariPosition()
        var nextUpdate: TimeInterval = 0
        var lastActive: Int?
        var followingWindow: Int?
    }

    private struct DesktopWindow {
        let id: Int
        let owner: pid_t
        let title: String?
        let layer: Int
        let bounds: CGRect
        let ownedPanel: Bool
    }

    private weak var manager: GhostManager?
    private var seats: [Int: Seat] = [:]
    private var originalLevels: [Int: NSWindow.Level] = [:]
    private var timer: Timer?

    init(manager: GhostManager) {
        self.manager = manager
    }

    deinit { timer?.invalidate() }

    func set(_ options: OsuwariOptions?, for scope: Int) {
        guard options != nil || seats[scope] != nil else { return }
        seats[scope] = options.map { Seat(options: $0) }
        if seats.isEmpty { stop() }
        else { update(scope: scope) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        seats.removeAll()
        if let manager { restoreLevels(in: manager) }
    }

    /// Temporary positioning includes the children which a seated parent moves.
    func ownsPosition(of scope: Int) -> Bool {
        guard let relationships = manager?.stickyWindowRelationships else { return false }
        var checked: Set<Int> = []
        var pending = [scope]
        while let current = pending.popLast() {
            guard checked.insert(current).inserted else { continue }
            let parents = relationships.compactMap { $0.value.contains(current) ? $0.key : nil }
            if parents.isEmpty && seats[current] != nil { return true }
            pending.append(contentsOf: parents)
        }
        return false
    }

    func noteLevel(_ level: NSWindow.Level, for scope: Int) {
        if originalLevels[scope] != nil { originalLevels[scope] = level }
    }

    func update(scope forceScope: Int? = nil) {
        guard let manager, !manager.didShutdown else {
            stop()
            return
        }
        timer?.invalidate()
        timer = nil
        if seats.isEmpty { return }

        let now = ProcessInfo.processInfo.systemUptime
        let screens = NSScreen.screens
        if let first = screens.first {
            let top = first.frame.maxY
            let displayBounds = screens.map { Self.flip($0.frame, top: top) }.reduce(CGRect.null) { $0.union($1) }
            let followers = Set(manager.stickyWindowRelationships.values.flatMap { $0 })
            let wantsSnapshot = seats.contains { scope, seat in
                seat.options.target != .fixed && manager.characterWindows[scope]?.isVisible == true
                    && !followers.contains(scope)
            }
            let desktopWindows = wantsSnapshot ? Self.onscreenWindows() : []
            let activeProcess = wantsSnapshot ? Self.activeApplicationPID() : nil

            for scope in seats.keys.sorted() {
                guard var seat = seats[scope], forceScope == scope || seat.nextUpdate <= now else { continue }
                seat.nextUpdate = now + TimeInterval(seat.options.intervalMilliseconds) / 1000
                if let window = manager.characterWindows[scope], let view = manager.characterViewModels[scope],
                   let image = view.image, window.isVisible, !window.isMiniaturized, !followers.contains(scope) {
                    let target = chooseTarget(for: &seat, windows: desktopWindows,
                                              activeProcess: activeProcess, excluding: window.windowNumber)
                    let screen = referenceScreen(for: window, target: target, screens: screens, top: top)
                    let area = seat.options.area == .desktop ? screen.frame : screen.visibleFrame
                    let fallback = seat.options.fallbackRectangle(for: Self.flip(area, top: top))
                    let frame = Self.flip(window.frame, top: top)
                    let definition = manager.parsedSurfaceDefs[view.currentSurfaceID]
                    let (base, sitting) = Self.points(definition, image: image.size, frame: frame.size,
                                                     scale: CGPoint(x: view.scaleX, y: view.scaleY))
                    let placement = seat.position.place(frame: frame, base: base, seat: sitting, target: target?.bounds,
                                                        fallback: fallback, displays: displayBounds, options: seat.options)
                    let origin = Self.flip(placement.frame, top: top).origin
                    if window.frame.origin != origin {
                        window.setFrameOrigin(origin)
                    }
                    seat.position.didPlace(frame: Self.flip(window.frame, top: top), relativeTo: placement.reference)
                    seat.followingWindow = placement.usesTarget ? target?.id : nil
                } else {
                    seat.position.lastFrame = nil
                    seat.followingWindow = nil
                }
                seats[scope] = seat
            }
            updateWindowOrder(in: manager, desktopWindows: desktopWindows, excluding: followers)
        }

        let earliest = seats.values.map(\.nextUpdate).min() ?? now
        let delay = max(0.010, screens.isEmpty ? 0.1 : earliest - ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.update() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func chooseTarget(for seat: inout Seat, windows: [DesktopWindow], activeProcess: pid_t?,
                              excluding selfID: Int) -> DesktopWindow? {
        let eligible = windows.filter { $0.id != selfID && !$0.ownedPanel }
        switch seat.options.target {
        case .fixed:
            return nil
        case .number(let id):
            return eligible.first { $0.id == id }
        case .title(let name):
            return eligible.first { $0.title?.range(of: name, options: [.caseInsensitive]) != nil }
        case .active:
            if let activeProcess, activeProcess != ProcessInfo.processInfo.processIdentifier,
               let first = eligible.first(where: {
                   $0.owner == activeProcess && ($0.layer == NSWindow.Level.normal.rawValue
                                                 || $0.layer == NSWindow.Level.floating.rawValue)
               }) {
                seat.lastActive = first.id
                return first
            }
            return eligible.first { $0.id == seat.lastActive }
        }
    }

    private func referenceScreen(for window: NSWindow, target: DesktopWindow?, screens: [NSScreen],
                                 top: CGFloat) -> NSScreen {
        if let target {
            let rect = Self.flip(target.bounds, top: top)
            let host = screens.max { lhs, rhs in
                func intersectionArea(_ screen: NSScreen) -> CGFloat {
                    let overlap = screen.frame.intersection(rect)
                    return overlap.isNull ? 0 : overlap.width * overlap.height
                }
                return intersectionArea(lhs) < intersectionArea(rhs)
            }
            if let host, host.frame.intersects(rect) { return host }
        } else if NSEvent.pressedMouseButtons & 1 != 0,
                  window.frame.contains(NSEvent.mouseLocation),
                  let cursorScreen = screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            return cursorScreen
        }
        return window.screen ?? screens[0]
    }

    private static func flip(_ rect: CGRect, top: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func activeApplicationPID() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              !["com.apple.dock", "com.apple.systemuiserver", "com.apple.WindowManager"]
                  .contains(app.bundleIdentifier ?? "") else { return nil }
        return app.processIdentifier
    }

    private static func points(_ definition: SerikoSurfaceDefinition?, image: CGSize, frame: CGSize,
                               scale: CGPoint) -> (CGPoint, CGPoint) {
        func coordinate(_ raw: Int?, extent: CGFloat, size: CGFloat, multiplier: CGFloat,
                        defaultValue: CGFloat) -> CGFloat {
            guard let raw else { return defaultValue }
            let scaled = (CGFloat(raw) - extent / 2) * multiplier + size / 2
            return scaled.isFinite ? scaled : defaultValue
        }
        let base = CGPoint(
            x: coordinate(definition?.basePositionX, extent: image.width, size: frame.width,
                          multiplier: scale.x, defaultValue: frame.width / 2),
            y: coordinate(definition?.basePositionY, extent: image.height, size: frame.height,
                          multiplier: scale.y, defaultValue: frame.height)
        )
        let sitting = CGPoint(
            x: coordinate(definition?.osuwariPositionX, extent: image.width, size: frame.width,
                          multiplier: scale.x, defaultValue: base.x),
            y: coordinate(definition?.osuwariPositionY, extent: image.height, size: frame.height,
                          multiplier: scale.y, defaultValue: base.y)
        )
        return (base, sitting)
    }

    private static func onscreenWindows() -> [DesktopWindow] {
        let descriptions = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let ownWindows = Dictionary((NSApp?.windows ?? []).filter { $0.windowNumber > 0 }
            .map { ($0.windowNumber, $0) }, uniquingKeysWith: { first, _ in first })
        return descriptions.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? Int,
                  let owner = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let rect = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary), !bounds.isEmpty,
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            let own = ownWindows[id]
            return DesktopWindow(id: id, owner: owner,
                                 title: (entry[kCGWindowName as String] as? String) ?? own?.title,
                                 layer: layer, bounds: bounds, ownedPanel: own?.parent != nil || own?.isSheet == true)
        }
    }

    private func updateWindowOrder(in manager: GhostManager, desktopWindows: [DesktopWindow], excluding followers: Set<Int>) {
        let driver = seats.keys.sorted().compactMap { scope -> Seat? in
            guard !followers.contains(scope), manager.characterWindows[scope]?.isVisible == true,
                  let seat = seats[scope], seat.followingWindow != nil else { return nil }
            return seat
        }.first
        guard let driver, let id = driver.followingWindow,
              let targetIndex = desktopWindows.firstIndex(where: { $0.id == id }) else {
            restoreLevels(in: manager)
            return
        }
        let target = desktopWindows[targetIndex]
        let windows = manager.characterWindows.sorted { $0.key < $1.key }.filter {
            $0.value.isVisible && $0.value.windowNumber > 0 && $0.value.windowNumber != target.id
        }
        let trackedIDs = Set(windows.filter {
            !manager.explicitStayOnTopScopes.contains($0.key) || target.layer >= NSWindow.Level.floating.rawValue
        }.map { $0.value.windowNumber })
        let behind = Set(desktopWindows.dropFirst(targetIndex + 1).prefix(trackedIDs.count).map(\.id))
        let inFront = Set(desktopWindows.prefix(targetIndex).map(\.id))

        for (scope, window) in windows.reversed() {
            if originalLevels[scope] == nil { originalLevels[scope] = window.level }
            let stayOnTop = manager.explicitStayOnTopScopes.contains(scope)
            let level = stayOnTop ? max(target.layer, NSWindow.Level.floating.rawValue) : target.layer
            let restoringLevel = window.level.rawValue != level
            if restoringLevel { window.level = NSWindow.Level(rawValue: level) }
            guard level == target.layer else { continue }
            if driver.options.zOrder == .front {
                if restoringLevel || !inFront.contains(window.windowNumber) {
                    window.order(.above, relativeTo: target.id)
                }
            } else if restoringLevel || trackedIDs != behind {
                window.order(.below, relativeTo: target.id)
            }
        }
    }

    private func restoreLevels(in manager: GhostManager) {
        for (scope, level) in originalLevels {
            if let window = manager.characterWindows[scope], window.level != level {
                window.level = level
            }
        }
        originalLevels.removeAll()
    }
}

extension GhostManager {
    func rememberCharacterPosition(x: Int, y: Int, scope: Int) {
        guard osuwariTracker?.ownsPosition(of: scope) != true else { return }
        resourceManager.setCharDefaultLeft(scope: scope, value: x)
        resourceManager.setCharDefaultTop(scope: scope, value: y)
    }
}
