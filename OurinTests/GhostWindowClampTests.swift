import AppKit
import Testing
@testable import Ourin

struct GhostWindowClampTests {
    // 1728x1117 の内蔵ディスプレイ（下 Dock 63pt、メニューバー 33pt）
    private let builtIn = NSRect(x: 0, y: 63, width: 1728, height: 1021)

    @Test
    func onScreenFrameIsUnchanged() {
        let frame = NSRect(x: 1400, y: 100, width: 300, height: 400)
        #expect(GhostManager.clampToVisibleScreens(frame, visibleFrames: [builtIn]) == frame)
    }

    @Test
    func farBelowScreenIsPulledUpToVisibleBottom() {
        // 実際に保存されていた sakura.defaulttop=-4194 の再現
        let frame = NSRect(x: 1481, y: -4194, width: 300, height: 400)
        let clamped = GhostManager.clampToVisibleScreens(frame, visibleFrames: [builtIn])
        #expect(clamped == NSRect(x: 1428, y: 63, width: 300, height: 400))
    }

    @Test
    func partiallyOffRightAndBottomIsPulledInside() {
        let frame = NSRect(x: 1600, y: -237, width: 300, height: 400)
        let clamped = GhostManager.clampToVisibleScreens(frame, visibleFrames: [builtIn])
        #expect(clamped.minX == 1428)
        #expect(clamped.minY == 63)
        #expect(clamped.size == frame.size)
    }

    @Test
    func choosesScreenWithLargestOverlap() {
        let external = NSRect(x: 1728, y: 0, width: 2560, height: 1415)
        let frame = NSRect(x: 2000, y: 1300, width: 300, height: 400)
        let clamped = GhostManager.clampToVisibleScreens(frame, visibleFrames: [builtIn, external])
        #expect(clamped == NSRect(x: 2000, y: 1015, width: 300, height: 400))
    }

    @Test
    func noScreensKeepsFrame() {
        let frame = NSRect(x: -5000, y: -5000, width: 300, height: 400)
        #expect(GhostManager.clampToVisibleScreens(frame, visibleFrames: []) == frame)
    }

    @Test
    func defaultLayoutLinesUpScopesFromRightWithoutOverlap() {
        let size = NSSize(width: 300, height: 400)
        let frames = (0..<4).map {
            GhostManager.defaultCharacterFrame(scope: $0, size: size, visibleFrame: builtIn)
        }
        #expect(frames[0] == NSRect(x: 1408, y: 63, width: 300, height: 400))
        for scope in 1..<frames.count {
            #expect(frames[scope].maxX < frames[scope - 1].minX)
            #expect(frames[scope].minY == builtIn.minY)
        }
    }

    @Test
    func defaultLayoutPlacesScopeLeftOfPreviousCharactersActualEdge() {
        // UKADOC: defaultleft 未指定のキャラは「1つ前のキャラクターの左隣」。窓幅はサーフェス幅。
        let sakura = GhostManager.defaultCharacterFrame(
            scope: 0, size: NSSize(width: 253, height: 385), visibleFrame: builtIn)
        let kero = GhostManager.defaultCharacterFrame(
            scope: 1, size: NSSize(width: 255, height: 161), visibleFrame: builtIn,
            previousLeftEdge: sakura.minX)
        #expect(sakura.maxX == builtIn.maxX - 20)
        #expect(kero.maxX == sakura.minX - 10)
        #expect(kero.minY == builtIn.minY)
    }

    @Test(arguments: [2, 8, 16, 64], [180, 410, 1800])
    func defaultLayoutKeepsLateScopesVisible(scope: Int, width: Int) {
        let screen = NSRect(x: -1728, y: builtIn.minY, width: builtIn.width, height: builtIn.height)
        let size = NSSize(width: width, height: 540)
        for previousEdge in [nil, screen.minX + 100, screen.maxX - 300] {
            let frame = GhostManager.defaultCharacterFrame(scope: scope, size: size,
                                                           visibleFrame: screen, previousLeftEdge: previousEdge)
            #expect(frame.size == size)
            #expect(frame.minY == screen.minY)
            #expect(frame.intersection(screen).width == min(size.width, screen.width))
            if width == 410 && scope == 8 && previousEdge == nil {
                #expect(frame.minX == screen.minX)
            }
        }
    }
}
