import Foundation
import Testing
@testable import Ourin

/// SSP 2.9.46 のように、大量の手動開始定義があっても実行中のものだけに状態を持つ。
struct SerikoLargeSurfaceTests {
    @Test
    func rangeSharesNewDefinitionsAndKeepsIndividualAppendsLocal() throws {
        let surfaces = SerikoParser.parseSurfaces("""
        surface1
        {
          animation7.pattern0,overlay,11,10,0,0
        }
        surface.append0-5,!2
        {
          point.basepos.x,12
          point.osuwaripos.y,31
          element0,overlay,part.png,5,6
          animation7.pattern1,overlay,22,10,0,0
        }
        surface.append0
        {
          animation7.pattern2,overlay,33,10,0,0
        }
        """)
        #expect(surfaces.keys.sorted() == [0, 1, 3, 4, 5])
        #expect(surfaces[0]?.animations[7]?.patterns.map(\.surfaceID) == [22, 33])
        #expect(surfaces[1]?.animations[7]?.patterns.map(\.surfaceID) == [11, 22])
        for (id, surface) in surfaces {
            #expect(surface.surfaceID == id)
            #expect(surface.basePositionX == 12)
            #expect(surface.osuwariPositionY == 31)
            #expect(surface.elements.first?.filename == "part.png")
        }
        let first = try #require(surfaces[3]?.animations[7]?.patterns)
        let second = try #require(surfaces[5]?.animations[7]?.patterns)
        #expect(first.map(\.surfaceID) == [22])
        #expect(second == first)
        let shared = first.withUnsafeBufferPointer { lhs in
            second.withUnsafeBufferPointer { rhs in lhs.baseAddress == rhs.baseAddress }
        }
        #expect(shared)
    }

    @Test
    func unusedSharedDefinitionsStayIdleAcrossSurfaceSwitches() throws {
        let body = (0..<1024).map { id in
            """
            animation\(id).interval,never
            animation\(id).option,shared-index
            animation\(id).pattern0,overlay,10,20,0,0
            """
        }.joined(separator: "\n")
        let surfaces = SerikoParser.parseSurfaces("""
        surface0-57
        {
        \(body)
        animation1024.interval,periodic,3
        animation1024.pattern0,overlay,11,0,0,0
        }
        """)
        let executor = SerikoExecutor()
        let initial = try #require(surfaces[0])
        let next = try #require(surfaces[57])
        #expect(next.animations.count == 1025)
        executor.replace(animations: initial.animations)
        #expect(executor.activeAnimations.isEmpty)
        executor.startInitialPeriodicAnimations()
        #expect(executor.activeAnimations.keys.sorted() == [1024])
        executor.offsetAnimation(id: 42, x: 2, y: 3)
        #expect(executor.executeAnimation(id: 512))
        executor.replace(animations: next.animations)
        #expect(executor.activeAnimations.keys.sorted() == [512])
        #expect(executor.offset(for: 42) == CGPoint(x: 2, y: 3))
        executor.stopAllAnimations()
        #expect(executor.activeAnimations.isEmpty)
        #expect(executor.executeAnimation(id: 42))
        #expect(executor.activeAnimations[42]?.offsetX == 2)
    }
}
