import AppKit
import CryptoKit
import Testing
@testable import Ourin

/// The author's NAR and compiled event code stay outside the repository.
/// Use an empty OURIN_TEST_BASE_DIR so background runtime discovery sees the same installation.
@Suite(.serialized, .eventBridgeIsolated, .enabled(if: ProcessInfo.processInfo.environment["OURIN_HAINE_NAR"] != nil))
@MainActor
struct HaineTests {
    @Test func firstBootRestartAndDoubleClick() async throws {
        let env = ProcessInfo.processInfo.environment
        let nar = URL(fileURLWithPath: try #require(env["OURIN_HAINE_NAR"]))
        let plugin = URL(fileURLWithPath: try #require(env["OURIN_HAINE_PLUGIN"]))
        try #require(env["OURIN_TEST_BASE_DIR"]?.isEmpty == false)
        try #require(env["OURIN_SHIORI_ENGINE_PLUGINS"] == nil)
        let hash = SHA256.hash(data: try Data(contentsOf: nar)).map { String(format: "%02x", $0) }.joined()
        try #require(hash == "1d3dfc305411539b226196376466db1114db27609c0658d17d293bfab7e74b2f")
        let base = try OurinPaths.baseDirectory()
        let fm = FileManager.default
        for name in ["ghost/Haine", "balloon/kirinokougai", "shiori-engines/haine.plugin"] {
            try #require(!fm.fileExists(atPath: base.appendingPathComponent(name).path))
        }
        let installed = try ShioriEnginePlugins.install(from: plugin)
        try #require(installed.id == "haine")
        let result = try NarInstaller().installWithResult(fromNar: nar)
        let master = result.target.appendingPathComponent("ghost/master")
        let dll = master.appendingPathComponent("haine.dll")
        let original = try Data(contentsOf: dll)
        let suite = "Ourin.Haine.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let usage = RateOfUseStore(defaults: defaults)
        func newSession() -> GhostManager {
            let ghost = GhostManager(ghostURL: result.target)
            ghost.balloonSelectionDefaults = defaults
            ghost.sessionDefaults = defaults
            ghost.usageStore = usage
            return ghost
        }
        func capture(_ window: NSWindow?, _ name: String) throws {
            guard let output = env["OURIN_HAINE_CAPTURES"] else { return }
            let window = try #require(window)
            let view = try #require(window.contentView)
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
        }
        func bootCount() throws -> Int? {
            let save = try Data(contentsOf: master.appendingPathComponent("vars.json"))
            return (try JSONSerialization.jsonObject(with: save) as? [String: Any])?["total_boot_count"] as? Int
        }
        var ghost = newSession()
        defer { _ = ghost.shutdown() }
        var boot: GhostBootResult?
        ghost.start { _, result in boot = result }
        try await waitUntil { ghost.pendingClick != nil || boot != nil }
        try #require(ghost.shioriRuntime?.kind == .shiolink)
        try #require(ghost.pendingClick != nil)
        #expect(ghost.activeBalloonDirectoryURL?.lastPathComponent == "kirinokougai")
        #expect(ghost.balloonWindows[1]?.isVisible == true)
        let page = ghost.getBalloonVM(for: 1).text
        try #require(!page.isEmpty)
        #expect(ghost.getBalloonVM(for: 1).textStyle(at: 0).embeddedFont != nil)
        try capture(ghost.balloonWindows[1], "opening")
        // Preserve every page break and command. Compress only the remaining
        // explicit pauses (over six minutes) in this test's playback queue.
        func shortenPauses() {
            let remaining = ghost.playbackQueue
            ghost.playbackQueue.removeAll()
            for unit in remaining {
                if case .wait(let duration) = unit {
                    ghost.playbackQueue.append(.wait(min(duration, 0.01)))
                } else {
                    ghost.playbackQueue.append(unit)
                }
            }
        }
        shortenPauses()
        ghost.keyboardGamepad.trackSpeedKey(162, down: true)
        var clicks = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 300
        while boot == nil && ProcessInfo.processInfo.systemUptime < deadline {
            if ghost.pendingClick != nil {
                try #require(clicks < 23)
                clicks += 1
                ghost.onBalloonClicked(fromScope: ghost.currentScope)
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        try #require(boot?.succeeded == true && boot?.eventID == "OnBoot")
        #expect(clicks == 23)
        #expect(ghost.getBalloonVM(for: 1).text != page)
        #expect(ghost.characterViewModels[0]?.currentSurfaceID == 1000100)
        try await waitUntil { ghost.characterViewModels[0]?.overlays.contains { $0.animationID == 132000 } == true }
        try #require(ghost.characterViewModels[0]?.overlays.contains { $0.animationID == 132000 } == true)
        try capture(ghost.characterWindows[0], "first-boot-end")
        _ = ghost.shutdown()
        try #require(try bootCount() == 1)

        ghost = newSession()
        boot = nil
        ghost.start { _, result in boot = result }
        try await waitUntil(timeoutNanoseconds: 60_000_000_000) { boot != nil && !ghost.hasPendingScriptPlayback }
        try #require(boot?.eventID == "OnBoot" && boot?.succeeded == true)
        try #require(ghost.shioriRuntime?.kind == .shiolink)
        let model = try #require(ghost.characterViewModels[0])
        try await waitUntil { model.overlays.contains(where: { $0.animationID == 132000 }) }
        try capture(ghost.characterWindows[0], "character")
        try #require(model.currentSurfaceID == 1000100)
        #expect(ghost.characterWindows[0]?.isVisible == true)
        let layers = SurfaceOverlay.sortedForDisplay(model.overlays)
        let hair = try #require(layers.firstIndex { $0.id.hasPrefix("dressup_seriko_110000_") })
        let head = try #require(layers.firstIndex { $0.animationID == 132000 })
        let eyes = try #require(layers.firstIndex { $0.id.hasPrefix("dressup_seriko_1500") })
        #expect(hair < head && head < eyes)
        let point = CGPoint(x: 260, y: 165)
        try #require(ghost.collisionRegionName(at: point, scope: 0) == "head")
        let window = try #require(ghost.characterWindows[0])
        let size = try #require(window.contentView?.bounds.size)
        let monitor = InputMonitor(center: NotificationCenter())
        var delivered = false
        monitor.startKeyboardMonitoring { event in
            if event.id == .OnMouseDoubleClick { delivered = true }
            EventBridge.shared.dispatch(event)
        }
        defer { monitor.stop() }
        let start = ProcessInfo.processInfo.systemUptime
        for (index, pair) in [(NSEvent.EventType.leftMouseDown, 1), (.leftMouseUp, 1),
                              (.leftMouseDown, 2), (.leftMouseUp, 2)].enumerated() {
            let event = try #require(NSEvent.mouseEvent(with: pair.0, location: CGPoint(x: point.x, y: size.height - point.y),
                modifierFlags: [], timestamp: start + Double(index) * 0.04, windowNumber: window.windowNumber,
                context: nil, eventNumber: index + 1, clickCount: pair.1, pressure: 0.7))
            _ = monitor.handleLocalMouseEvent(event, manager: ghost)
        }
        try #require(delivered)
        try await waitUntil { !ghost.hasPendingScriptPlayback && ghost.pendingChoices.count > 1 }
        try #require(ghost.pendingChoices.count > 1)
        #expect(ghost.inlineChoiceIndices.count == ghost.pendingChoices.count)
        #expect(ghost.balloonWindows[0]?.isVisible == true)
        try capture(ghost.balloonWindows[0], "menu")
        let menu = ghost.getBalloonVM(for: 0)
        let cross = try #require(menu.anchors.first { $0.text == "\u{E903}" })
        #expect(menu.textStyle(at: cross.range.location).embeddedFont != nil)
        let next = try #require(ghost.pendingChoices.firstIndex {
            if case .event("OnAiTalk", _) = $0.action { return true }
            return false
        })
        let anchor = try #require(menu.anchors.first { $0.choiceIndex == next })
        ghost.keyboardGamepad.trackSpeedKey(162, down: true)
        ghost.onBalloonAnchorClicked(anchor, fromScope: 0)
        // The original script includes about 29 seconds of explicit waits on this page.
        try await waitUntil { ghost.hasPendingScriptPlayback || ghost.pendingClick != nil }
        shortenPauses()
        try await waitUntil(timeoutNanoseconds: 150_000_000_000) { ghost.pendingClick != nil }
        ghost.keyboardGamepad.trackSpeedKey(162, down: false)
        #expect(ghost.pendingClick != nil)
        #expect(ghost.balloonViewModels.values.contains { !$0.text.isEmpty && !$0.text.contains("\u{E903}") })
        _ = ghost.shutdown()
        #expect(try bootCount() == 2)
        #expect(try Data(contentsOf: dll) == original)
    }
}
