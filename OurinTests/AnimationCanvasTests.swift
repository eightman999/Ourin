import AppKit
import Testing
@testable import Ourin

@MainActor
struct AnimationCanvasTests {
    @Test func animationOnlySurfaceUsesTransparentBoundsAndFiveDigitPNG() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = try TestGhostFixture.makeShell(in: root)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface01000.png"), width: 18, height: 20)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface00000.png"), width: 8, height: 9)
        try """
        surface1000100
        {
          animation1.interval,runonce
          animation1.pattern0,overlay,1000,0,0,0
          animation2.interval,bind
          animation2.pattern0,overlay,0,0,14,16
          animation3.pattern0,start,1000,0,100,100
        }
        """.write(to: shell.appendingPathComponent("surfaces.txt"), atomically: true, encoding: .utf8)
        let manager = GhostManager(ghostURL: root)
        let canvas = try #require(manager.loadImage(surfaceId: 1000100, scope: 0))
        #expect(canvas.size == NSSize(width: 22, height: 25))
        let image = try #require(canvas.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(NSBitmapImageRep(cgImage: image).colorAt(x: 2, y: 2)?.alphaComponent == 0)
        #expect(manager.loadImage(surfaceId: 1000, scope: 0)?.size.width == 18)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface1000.png"), width: 24, height: 12)
        #expect(manager.loadImage(surfaceId: 1000, scope: 0)?.size.width == 24)
        #expect(manager.loadImage(surfaceId: 1000100, scope: 0)?.size.width == 24)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface1000100.png"), width: 5, height: 6)
        #expect(manager.loadImage(surfaceId: 1000100, scope: 0)?.size == NSSize(width: 5, height: 6))
    }

    @Test func cyclicOrOversizedFramesDoNotProduceCanvases() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = try TestGhostFixture.makeShell(in: root)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface0.png"), width: 2, height: 3)
        let manager = GhostManager(ghostURL: root)
        manager.parsedSurfaceDefs = SerikoParser.parseSurfaces("""
        surface1
        {
          animation0.pattern0,overlay,2,0,0,0
        }
        surface2
        {
          animation0.pattern0,overlay,1,0,0,0
        }
        surface3
        {
          animation0.pattern0,overlay,0,0,1000000,0
        }
        """)
        #expect(manager.loadImage(surfaceId: 1, scope: 0) == nil)
        #expect(manager.loadImage(surfaceId: 3, scope: 0) == nil)
    }
}
