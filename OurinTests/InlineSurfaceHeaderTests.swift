import Testing
@testable import Ourin

struct InlineSurfaceHeaderTests {
    @Test(arguments: ["ascend", "descend"])
    func animationOrderAlsoAppliesToSharedSurfaceRanges(order: String) throws {
        let surfaces = SerikoParser.parseSurfaces("""
        descript {
          animation-sort,\(order)
        }
        surface10-11 {
          animation200.interval,bind
          animation200.pattern0,overlay,5,0,0,0
          animation100.interval,runonce
          animation100.pattern0,overlay,4,0,0,0
        }
        """)
        for id in [10, 11] {
            let surface = try #require(surfaces[id])
            #expect((surface.layerOrder(for: 100) < surface.layerOrder(for: 200)) == (order == "descend"))
        }
    }

    @Test func inlineAndSeparateBracesShareRangeAndAppendRules() throws {
        let content = """
        surface1000100-1000102,!1000101 { // common base
          animation130000.interval,runonce
          animation130000.pattern0,overlay,1000,0,0,0
        }
        surface.append1000100{
          animation110000.interval,bind
          animation110000.pattern0,overlay,1100,0,0,0
        }
        surface81001
        {
          element0,overlay,surface00000.png,0,0
        }
        """
        let surfaces = SerikoParser.parseSurfaces(content)
        #expect(surfaces.keys.sorted() == [81001, 1000100, 1000102])
        let body = try #require(surfaces[1000100])
        #expect(body.animations[130000]?.interval == .runonce)
        #expect(body.animations[130000]?.patterns.first?.surfaceID == 1000)
        #expect(body.animations[110000]?.interval == .bind)
        #expect(surfaces[1000102]?.animations.count == 1)
        #expect(surfaces[81001]?.elements.first?.filename == "surface00000.png")
    }

    @Test func hitTestingRespectsInlineBlocksAndAnimationScope() {
        let content = """
        surface1000100 { // base
          collisionex1,head,polygon,0,0,20,0,0,20
        }
        descript {
          collision0,0,0,5,5,ignored
        }
        surface.append1000100{
          animation250000.collisionex0,skirt,ellipse,2,3,4,5
        }
        surface1000000 {
          collision0,0,0,1,1,other
        }
        """
        let engine = AnimationEngine()
        engine.loadAnimations(surfaceID: 1000100, content: content)
        #expect(engine.getCollisions(for: 1000100).map(\.name) == ["head"])
        let active = engine.getCollisions(for: 1000100, activeAnimationIDs: [250000])
        #expect(active.map(\.name) == ["skirt", "head"])
    }
}
