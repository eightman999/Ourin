import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Ourin

@Suite(.serialized)
@MainActor
struct BalloonSurfaceDescriptorTests {
    private func alpha(_ image: NSImage?, center: Bool = false) throws -> CGFloat {
        let bitmap = try #require(image?.representations.first as? NSBitmapImageRep)
        let x = center ? bitmap.pixelsWide / 2 : 0
        let y = center ? bitmap.pixelsHigh / 2 : 0
        return try #require(bitmap.colorAt(x: x, y: y)).alphaComponent
    }

    @Test func layoutUsesOnlyTheSelectedSurfaceAndFollowsImageFallback() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appendingPathComponent("descript.txt")
        try "name,Test\norigin.x,9\norigin.y,7\nwordwrappoint.x,-11\nfont.height,17"
            .write(to: main, atomically: true, encoding: .utf8)
        for stem in ["balloons0", "balloons1", "balloonk1"] {
            try TestGhostFixture.writeGreenKeyedPNG(to: root.appendingPathComponent(stem + ".png"))
        }
        try "origin.x,21\nwordwrappoint.x,-15\narrow0.x,88"
            .write(to: root.appendingPathComponent("balloons1s.txt"), atomically: true, encoding: .utf8)
        try "origin.x,35".write(to: root.appendingPathComponent("balloonk1s.txt"), atomically: true, encoding: .utf8)
        try "origin.x,56".write(to: root.appendingPathComponent("balloond1s.txt"), atomically: true, encoding: .utf8)
        #expect(try DescriptorLoader.load(from: root)["origin.x"] == "9")
        let base = try #require(BalloonConfig.load(from: main.path))
        let loader = BalloonImageLoader(balloonPath: root.path)
        func config(_ scope: Int, _ index: Int) throws -> BalloonConfig {
            try #require(BalloonView.background(loader: loader, index: index, scope: scope, config: base).config)
        }
        let side = try config(0, 1)
        #expect(side.originX == 21 && side.originY == 7)
        #expect(side.arrow0X == 88 && side.fontHeight == 17)
        #expect(BalloonView.textLayoutRect(for: side, size: CGSize(width: 140, height: 90)).width == 104)
        #expect(try config(1, 1).originX == 35)
        #expect(try config(2, 1).originX == 21)
        #expect(try config(0, 0).originX == 9)
        #expect(base.originX == 9)
    }

    @Test func nonGreenKeyPreservesExplicitAlphaAndRetinaRepresentations() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for scale in [1, 2] {
            let name = scale == 1 ? "balloons0.png" : "balloons0@2x.png"
            try TestGhostFixture.writePNG(to: root.appendingPathComponent(name), width: 12 * scale, height: 8 * scale) { x, y in
                x == 0 && y == 0 ? .init(r: 200, g: 32, b: 66) : .init(r: 1, g: 3, b: 9)
            }
        }
        try TestGhostFixture.writePNG(to: root.appendingPathComponent("balloons1.png"), width: 12, height: 8,
                                      hasAlpha: true) { x, _ in
            .init(r: 0, g: 0, b: 0, a: x == 0 ? 255 : 0)
        }
        let loader = BalloonImageLoader(balloonPath: root.path)
        let image = try #require(loader.loadSurface(index: 0))
        #expect(image.size == CGSize(width: 12, height: 8))
        #expect(image.representations.count == 2)
        for rep in image.representations {
            let bitmap = try #require(rep as? NSBitmapImageRep)
            #expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
            #expect(bitmap.colorAt(x: 1, y: 1)?.alphaComponent == 1)
        }
        #expect(try alpha(loader.loadSurface(index: 1)) == 1)
        #expect(try alpha(loader.loadSurface(index: 1), center: true) == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_DUAL_BALLOON_NAR"] != nil,
                   "Set TEST_RUNNER_OURIN_DUAL_BALLOON_NAR to the reviewed dual-balloon sample"))
    func originalNarInstallsBothVariantsAndSelectsTheGhostDefault() throws {
        let archive = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["OURIN_DUAL_BALLOON_NAR"]))
        let fingerprint = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        try #require(fingerprint == "9aaca3c6fa56a1939882bf91339791caa376bb0155fedee6daab24493c0bc28e")
        let root = try TestGhostFixture.makeRoot()
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer { OurinPaths.testBaseOverride = previous; try? FileManager.default.removeItem(at: root) }
        let result = try NarInstaller().installWithResult(fromNar: archive)
        let balloons = result.objects.filter { $0.identifier == "balloon" }
        try #require(balloons.count == 2)
        let regular = try #require(result.manifest.balloonDirectory)
        let large = try #require(balloons.first(where: { $0.name != regular })?.name)
        for item in balloons {
            #expect(FileManager.default.fileExists(atPath: item.path + "/balloons0.png"))
        }
        let suite = "Ourin.DualBalloon.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = GhostManager(ghostURL: result.target)
        defer { _ = manager.shutdown() }
        manager.balloonSelectionDefaults = defaults
        manager.ghostConfig = try #require(GhostConfiguration.load(from: result.target.appendingPathComponent("ghost/master")))
        #expect(manager.ghostConfig?.defaultBalloonPath == regular)
        try #require(manager.loadStartupBalloon())
        #expect(manager.activeBalloonDirectoryURL?.lastPathComponent == regular)
        for (directory, width, height, font) in [(regular, 328, 179, 12), (large, 379, 202, 14)] {
            if directory == large { try #require(manager.switchBalloon(named: directory, scope: 0)) }
            let base = try #require(manager.balloonConfig)
            #expect(base.fontHeight == font)
            let loader = try #require(manager.balloonImageLoader)
            let image = try #require(loader.loadSurface(index: 0))
            #expect(image.size == CGSize(width: width, height: height))
            #expect(try alpha(image) == 0)
            #expect(try alpha(image, center: true) == 1)
            let right = BalloonView.background(loader: loader, index: 1, scope: 0, config: base)
            #expect(right.config?.originX == 24 && right.config?.wordwrapPointX == -20)
            #expect(base.originX == 14)
        }
        let partner = manager.loadSurfaceFile(url: result.target.appendingPathComponent("shell/master/surface10.png"))
        #expect(try alpha(partner) == 0)
        #expect(try alpha(partner, center: true) == 0)
    }
}
