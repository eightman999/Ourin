import AppKit
import CoreGraphics
import Testing
@testable import Ourin

@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct OsuwariTests {
    @Test func optionsPreserveTheLastValidValueAndUseUKADOCDefaults() throws {
        var ignored: [String] = []
        let parsed = OsuwariOptions([
            "--target=@File, Name", "--target=#0", "--origin=right.base", "--origin=top.left",
            "--target-origin=center", "--target-origin=osuwari", "--x=-20", "--y=5",
            "--xmove", "--ymove=true", "--xmove=false", "--noclip",
            "--area=DESKTOP", "--side=bottom", "--interval=3", "--zorder=back", "--margin=0_20 100_5",
            "--unknown=ignored",
        ]) { ignored.append($0) }
        #expect(parsed.target == .title("File, Name"))
        #expect(parsed.alignment == .init(x: .right, y: .base))
        #expect(parsed.targetAlignment == .init(x: .center, y: .top))
        #expect(parsed.offset == CGPoint(x: -20, y: 5))
        #expect(!parsed.canMoveX && parsed.canMoveY && parsed.noClip)
        #expect(parsed.area == .desktop && parsed.side == .bottom && parsed.zOrder == .back)
        #expect(parsed.intervalMilliseconds == 10)
        #expect(parsed.margin == [0, 20, 100, 5])
        #expect(ignored == ["--target", "--origin", "--target-origin", "--unknown"])

        let defaults = OsuwariOptions()
        #expect(defaults.target == .active && defaults.alignment == .init(x: .osuwari, y: .osuwari))
        #expect(defaults.targetAlignment == nil && !defaults.canMoveX && !defaults.canMoveY)
        #expect(defaults.area == .workarea && defaults.side == .center && defaults.zOrder == .front)
        #expect(defaults.intervalMilliseconds == 100)
    }

    @Test func ukadocCoordinatesAndFallbackExamples() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let work = CGRect(x: 0, y: 0, width: 1920, height: 1040)
        let window = CGRect(x: 400, y: 400, width: 600, height: 500)
        let overRight = CGRect(x: 1500, y: 400, width: 500, height: 500)
        let cases: [([String], CGRect?, CGPoint, Bool)] = [
            ([], window, CGPoint(x: 600, y: 400), true),
            (["--target-origin=center.top"], window, CGPoint(x: 600, y: 150), true),
            (["--origin=tr", "--x=-20", "--y=-300"], window, CGPoint(x: 780, y: 100), true),
            (["--origin=bl"], window, CGPoint(x: 400, y: 600), true),
            (["--origin=center.bottom", "--target-origin=center.top"], window, CGPoint(x: 600, y: 100), true),
            (["--target=fix", "--target-origin=center.top", "--side=bottom"], nil, CGPoint(x: 860, y: 790), false),
            (["--target=fix", "--origin=center.bottom", "--target-origin=center.top", "--side=bottom"],
             nil, CGPoint(x: 860, y: 740), false),
            (["--origin=tr", "--x=-20", "--y=-300", "--side=bottom"], work, CGPoint(x: 1700, y: 740), false),
            (["--origin=tr", "--x=-20", "--y=-300"], work, CGPoint(x: 1700, y: -300), false),
            (["--target=fix", "--origin=bl"], nil, CGPoint(x: 0, y: 740), false),
            (["--target=fix"], nil, CGPoint(x: 860, y: 270), false),
            (["--origin=tr", "--y=-300", "--side=bottom"], overRight, CGPoint(x: 1720, y: 740), false),
            (["--origin=tr", "--y=-300", "--side=bottom", "--margin=0_0_100_0"],
             overRight, CGPoint(x: 1800, y: 100), true),
            (["--origin=tr", "--y=-300", "--side=bottom", "--noclip"], overRight, CGPoint(x: 1800, y: 100), true),
        ]
        for (arguments, target, origin, usesTarget) in cases {
            let options = OsuwariOptions(arguments)
            var positioning = OsuwariPosition()
            let chosen = positioning.place(
                frame: CGRect(x: 0, y: 0, width: 200, height: 300),
                base: CGPoint(x: 100, y: 300), seat: CGPoint(x: 100, y: 250),
                target: target, fallback: options.fallbackRectangle(for: work), displays: screen, options: options
            )
            #expect(chosen.frame.origin == origin)
            #expect(chosen.usesTarget == usesTarget)
        }
    }

    @Test func movementRatioFollowsTargetAndSurfaceSizeChanges() {
        let options = OsuwariOptions(["--origin=tl", "--xmove"])
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        var positioning = OsuwariPosition()
        func position(_ frame: CGRect, _ reference: CGRect) -> CGRect {
            let result = positioning.place(frame: frame, base: .zero, seat: .zero, target: reference,
                                           fallback: display, displays: display, options: options)
            positioning.didPlace(frame: result.frame, relativeTo: result.reference)
            return result.frame
        }
        let original = CGRect(x: 300, y: 400, width: 800, height: 600)
        var frame = position(CGRect(x: 0, y: 0, width: 200, height: 300), original)
        #expect(frame.origin == original.origin)
        frame.origin = CGPoint(x: 600, y: 532)
        frame = position(frame, original)
        #expect(frame.origin == CGPoint(x: 600, y: 400))
        frame = position(frame, CGRect(x: 300, y: 400, width: 600, height: 600))
        #expect(frame.origin == CGPoint(x: 500, y: 400))
        frame = position(frame, CGRect(x: 1000, y: 100, width: 400, height: 700))
        #expect(frame.origin == CGPoint(x: 1100, y: 100))
        frame.size.width = 450
        frame = position(frame, CGRect(x: 1000, y: 100, width: 400, height: 700))
        #expect(frame.minX == 1000)
        frame.size.width = 100
        frame = position(frame, CGRect(x: 1000, y: 100, width: 400, height: 700))
        #expect(frame.minX == 1150)
    }

    @Test func configuredScopeAndShellPrecedence() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = try TestGhostFixture.makeShell(in: root)
        try """
        name,Test Shell
        seriko.alignmenttodesktop,bottom
        sakura.seriko.alignmenttodesktop,osuwari,--target=fix,--offset=0,"--target=@Example, Title"
        """.write(to: shell.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        let config = try #require(GhostConfiguration.parse(from: [
            "name": "Osuwari test",
            "seriko.alignmenttodesktop": "left",
            "sakura.seriko.alignmenttodesktop": "top",
            "char2.seriko.alignmenttodesktop": "osuwari,--target=fix,--side=right",
        ]))
        manager.ghostConfig = config
        guard case .osuwari(let scopeZero) = manager.desktopAlignment(for: 0) else {
            Issue.record("Sakura should use the shell's scoped seating options.")
            return
        }
        #expect(scopeZero.target == .title("Example, Title"))
        #expect(manager.desktopAlignment(for: 1) == .bottom)
        #expect(manager.desktopAlignment(for: 2) == .bottom)
        try FileManager.default.removeItem(at: shell.appendingPathComponent("descript.txt"))
        manager.loadDressupConfiguration()
        #expect(manager.desktopAlignment(for: 0) == .top)
        #expect(manager.desktopAlignment(for: 1) == .left)
        #expect(manager.desktopAlignment(for: 2) == .osuwari(OsuwariOptions(["--target=fix", "--side=right"])))
    }

    @Test func scriptSeatsRealWindowAndFollowsItsMovementAndSize() async throws {
        let screen = try #require(NSScreen.main)
        let work = screen.visibleFrame
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = try TestGhostFixture.makeShell(in: root)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface0.png"), width: 100, height: 80)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface1.png"), width: 120, height: 110)
        try """
        surface0
        {
          point.basepos.x,28
          point.osuwaripos.y,56
        }
        surface1
        {
          point.osuwaripos.x,43
          point.osuwaripos.y,70
        }
        """.write(to: shell.appendingPathComponent("surfaces.txt"), atomically: true, encoding: .utf8)
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        let window = try #require(manager.ensureCharacterWindow(for: 0))
        manager.updateSurface(id: 0)
        try await waitUntil { window.isVisible && window.frame.size == CGSize(width: 100, height: 80) }
        let savedX = manager.resourceManager.getCharDefaultLeft(scope: 0)
        let savedY = manager.resourceManager.getCharDefaultTop(scope: 0)
        let originalLevel = window.level

        let target = NSWindow(contentRect: CGRect(x: work.midX - 120, y: work.midY - 210, width: 240, height: 170),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        target.isReleasedWhenClosed = false
        target.title = "Ourin test \(UUID().uuidString)"
        defer { target.close() }
        target.orderFrontRegardless()
        try await waitUntil { Self.windowOrder().contains(target.windowNumber) }

        func plays(_ script: String) {
            manager.runTranslatedScript(script)
        }
        func placed(x: CGFloat, gap: CGFloat) -> Bool {
            abs(window.frame.minX - (target.frame.midX - x)) < 1 &&
                abs(window.frame.minY - (target.frame.maxY - gap)) < 1
        }

        plays("\\0\\![set,alignmenttodesktop,osuwari,--target=#\(target.windowNumber),--target-origin=center.top,--interval=10]\\e")
        try await waitUntil { placed(x: 28, gap: 24) && window.level == target.level }
        target.setFrameOrigin(CGPoint(x: target.frame.minX + 65, y: target.frame.minY + 20))
        try await waitUntil { placed(x: 28, gap: 24) }

        plays("\\0\\s[1]\\e")
        try await waitUntil { placed(x: 43, gap: 40) && window.frame.size == CGSize(width: 120, height: 110) }
        #expect(manager.resourceManager.getCharDefaultLeft(scope: 0) == savedX)
        #expect(manager.resourceManager.getCharDefaultTop(scope: 0) == savedY)

        plays("\\0\\![set,alignmentondesktop,osuwari,\"--target=@\(target.title)\",--target-origin=center.top,--zorder=back]\\e")
        try await waitUntil {
            let ids = Self.windowOrder()
            guard let targetIndex = ids.firstIndex(of: target.windowNumber),
                  let ghostIndex = ids.firstIndex(of: window.windowNumber) else { return false }
            return ghostIndex == targetIndex + 1
        }

        plays("\\0\\![set,alignmenttodesktop,free]\\e")
        try await waitUntil { manager.characterViewModels[0]?.alignment == .free && window.level == originalLevel }
        let released = window.frame.origin
        target.setFrameOrigin(CGPoint(x: target.frame.minX + 80, y: target.frame.minY))
        try await Task.sleep(for: .milliseconds(150))
        #expect(window.frame.origin == released)
    }

    private static func windowOrder() -> [Int] {
        let descriptions = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return descriptions.compactMap { $0[kCGWindowNumber as String] as? Int }
    }

    private func waitUntil(line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "waited at OsuwariTests.swift:\(line)")
    }
}
