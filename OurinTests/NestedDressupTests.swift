import AppKit
import Testing
@testable import Ourin

@MainActor
struct NestedDressupTests {
    @Test func missingSurfaceKeepsDressupLayersAndHitRegionsUntilHidden() async throws {
        let root = try TestGhostFixture.makeRoot("ourin-missing-bind")
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = try TestGhostFixture.makeShell(in: root)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface3.png"), width: 8, height: 8)
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        manager.surfaceTransparencyMode = .full
        let vm = CharacterViewModel()
        manager.characterViewModels[0] = vm
        let definition = """
        surface0
        {
            animation10.interval,bind
            animation10.pattern0,overlay,3,0,0,0
            animation10.collision0,0,0,7,7,Ear
        }
        """
        manager.parsedSurfaceDefs = SerikoParser.parseSurfaces(definition)
        manager.animationEngine.loadAnimations(surfaceID: 0, content: definition)
        manager.refreshSerikoDressupBindings(for: 0, enabled: [10])
        let before = try #require(vm.overlays.first)
        let point = CGPoint(x: 4, y: 4)
        #expect(manager.collisionRegionName(at: point, scope: 0) == "Ear")
        await withCheckedContinuation { continuation in
            manager.updateSurface(id: 999, resolveAlias: false) { continuation.resume() }
        }
        #expect(vm.currentSurfaceID == 0)
        #expect(vm.overlays.first?.image === before.image)
        #expect(vm.displayedStaticBindAnimations == [10])
        #expect(manager.collisionRegionName(at: point, scope: 0) == "Ear")
        await withCheckedContinuation { continuation in
            manager.updateSurface(id: -1, resolveAlias: false) { continuation.resume() }
        }
        #expect(vm.currentSurfaceID == -1)
        #expect(vm.overlays.isEmpty)
        #expect(vm.displayedStaticBindAnimations.isEmpty)
    }

    @Test func additionalAnimationsAccumulateAcrossLinesWithinEachScope() {
        let parsed = GhostManager.parseDressupMetadata(content: """
        sakura.bindgroup10.addid,20
        sakura.bindgroup10.addid,30,40
        char2.bindgroup10.addid,50
        """)
        #expect(parsed.bindGroupAddIDsByScope[0]?[10] == [20, 30, 40])
        #expect(parsed.bindGroupAddIDsByScope[2]?[10] == [50])
    }

    @Test func selectedPartsComposeInsideTheParentBindAndRefreshWithoutCycles() throws {
        let root = try TestGhostFixture.makeRoot("ourin-nested-bind")
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = try TestGhostFixture.makeShell(in: root)
        try TestGhostFixture.writePNG(to: shell.appendingPathComponent("empty.png"), width: 6, height: 4,
                                      hasAlpha: true) { _, _ in .init(r: 0, g: 0, b: 0, a: 0) }
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface3.png"), width: 1, height: 1)
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        manager.surfaceTransparencyMode = .full
        let vm = CharacterViewModel()
        manager.characterViewModels[0] = vm
        manager.parsedSurfaceDefs = SerikoParser.parseSurfaces("""
        surface0
        {
            animation10.interval,bind
            animation10.pattern0,overlay,2,0,7,4
            animation10.pattern1,overlay,2,0,16,4
        }
        surface2
        {
            element0,overlay,empty.png,0,0
            animation20.interval,bind
            animation20.pattern0,overlay,3,0,2,1
            animation20.pattern1,overlay,2,0,1,0
            animation20.pattern2,overlay,0,0,1,0
            animation30.interval,bind+runonce
            animation30.pattern0,overlay,3,0,0,0
        }
        """)
        func alpha(_ image: NSImage, _ x: Int, _ y: Int) throws -> CGFloat {
            let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            let color = try #require(NSBitmapImageRep(cgImage: cg).colorAt(x: x, y: y))
            return color.alphaComponent
        }
        manager.refreshSerikoDressupBindings(for: 0, enabled: [10, 20, 30])
        try #require(vm.overlays.count == 2)
        #expect(vm.overlays.map(\.offset) == [CGPoint(x: 7, y: 4), CGPoint(x: 16, y: 4)])
        let child = vm.overlays[0].image
        #expect(vm.overlays[1].image === child)
        #expect(child.size == CGSize(width: 6, height: 4))
        #expect(try alpha(child, 2, 1) > 0.9)
        #expect(try alpha(child, 0, 0) < 0.1)
        #expect(vm.displayedStaticBindAnimations == [10])
        manager.refreshSerikoDressupBindings(for: 0, enabled: [10, 20])
        #expect(vm.overlays.first?.image === child)
        manager.refreshSerikoDressupBindings(for: 0, enabled: [10])
        let disabled = try #require(vm.overlays.first?.image)
        #expect(try alpha(disabled, 2, 1) < 0.1)
        #expect(vm.nestedBindCaches.isEmpty)
        manager.refreshSerikoDressupBindings(for: 0, enabled: [20])
        #expect(vm.overlays.isEmpty)
    }
}
