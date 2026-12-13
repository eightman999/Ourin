import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Ourin

struct BalloonTests {
    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func solidImage(_ color: NSColor, size: CGSize = CGSize(width: 12, height: 12)) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        color.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        return image
    }

    @Test func descriptorOverlay() async throws {
        let dir = URL(fileURLWithPath: #file).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let desc = try DescriptorLoader.load(from: dir)
        #expect(desc["foo"] == "baz")
    }

    @Test func descriptorCharsetTwoPassShiftJIS() async throws {
        // charset,Shift_JIS 宣言付きの descript.txt を Shift_JIS で書き出し、
        // 宣言エンコーディングで正しく再デコードされることを検証する（二段読み）。
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = "charset,Shift_JIS\nname,テストバルーン\n"
        let sjisEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.shiftJIS.rawValue)))
        let sjisData = body.data(using: sjisEncoding) ?? Data()
        try sjisData.write(to: dir.appendingPathComponent("descript.txt"))
        let desc = try DescriptorLoader.load(from: dir)
        #expect(desc["name"] == "テストバルーン")
    }

    @Test func icoDecode() async throws {
        // 1x1px の最小 ICO ファイルをバイト列として埋め込む
        let bytes: [UInt8] = [
            0x00,0x00,0x01,0x00,0x01,0x00,0x01,0x01,0x00,0x00,0x01,0x00,0x20,0x00,0x30,0x00,
            0x00,0x00,0x16,0x00,0x00,0x00,0x28,0x00,0x00,0x00,0x01,0x00,0x00,0x00,0x02,0x00,
            0x00,0x00,0x01,0x00,0x20,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,
            0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,
            0xff,0xff,0x00,0x00,0x00,0x00
        ]
        let data = Data(bytes)
        // 一時ファイルに書き出して ImageLoader をテスト
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("test.ico")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let img = try ImageLoader.load(url: tmp)
        #expect(img.width == 1)
        #expect(img.height == 1)
    }

    // MARK: - \_b --option=fixed

    @MainActor
    @Test func balloonImageOptionFixedSetsIsFixedFlag() async throws {
        let gm = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ghost-test-balloon-fixed"))
        // handleBalloonImage requires balloonViewModels[currentScope] to already exist.
        let vm = gm.getBalloonVM(for: gm.currentScope)
        gm.handleBalloonImage(args: ["nonexistent.png", "0", "0", "--option=fixed"])

        // handleBalloonImage appends to balloonImages inside DispatchQueue.main.async; wait for it.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { c.resume() }
        }

        #expect(vm.balloonImages.count == 1)
        #expect(vm.balloonImages.first?.isFixed == true)
    }

    @MainActor
    @Test func balloonImageWithoutFixedOptionDefaultsToScrolling() async throws {
        let gm = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ghost-test-balloon-scroll"))
        let vm = gm.getBalloonVM(for: gm.currentScope)
        gm.handleBalloonImage(args: ["nonexistent.png", "0", "0"])

        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { c.resume() }
        }

        #expect(vm.balloonImages.count == 1)
        #expect(vm.balloonImages.first?.isFixed == false)
    }

    @MainActor
    @Test func balloonImageOptionsPreserveOpaqueClippingAndForeground() async throws {
        let gm = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ghost-test-balloon-options"))
        let vm = gm.getBalloonVM(for: gm.currentScope)
        gm.handleBalloonImage(args: [
            "missing.png", "10", "20", "--option=opaque",
            "--clipping=1 2 8 9", "--option=foreground", "--option=fixed"
        ])
        await drainMainQueue()

        #expect(vm.balloonImages.count == 1)
        #expect(vm.balloonImages.first?.isOpaque == true)
        #expect(vm.balloonImages.first?.clipping == CGRect(x: 1, y: 2, width: 7, height: 7))
        #expect(vm.balloonImages.first?.isForeground == true)
        #expect(vm.balloonImages.first?.isFixed == true)
    }

    @MainActor
    @Test func balloonImageCommandUsesPlaybackScope() async throws {
        let gm = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ghost-test-balloon-scope"))
        let scopeZero = gm.getBalloonVM(for: 0)

        gm.sakuraEngine(gm.sakuraEngine, didEmit: .scope(1))
        gm.sakuraEngine(gm.sakuraEngine, didEmit: .command(name: "_b", args: ["missing.png", "0", "0"]))
        gm.processNextUnit()
        await drainMainQueue()

        #expect(gm.currentScope == 1)
        #expect(scopeZero.balloonImages.isEmpty)
        #expect(gm.balloonViewModels[1]?.balloonImages.count == 1)
    }

    @MainActor
    @Test func resetBalloonContentClearsAttachedImages() {
        let vm = BalloonViewModel()
        vm.text = "本文"
        vm.balloonImages = [BalloonViewModel.BalloonImage(
            filepath: "sample.png",
            x: 0,
            y: 0,
            isInline: false,
            isOpaque: false,
            useSelfAlpha: false,
            clipping: nil,
            isForeground: false,
            isFixed: false,
            inlineTextOffset: nil,
            image: NSImage(size: CGSize(width: 4, height: 4))
        )]

        vm.resetBalloonContent()

        #expect(vm.text.isEmpty)
        #expect(vm.balloonImages.isEmpty)
    }

    @Test func balloonImageClippingMapsToViewportSizeAndOffset() {
        let layout = BalloonView.balloonImageLayout(
            for: CGSize(width: 100, height: 80),
            clipping: CGRect(x: 10, y: 20, width: 40, height: 30)
        )

        #expect(layout.displaySize == CGSize(width: 40, height: 30))
        #expect(layout.imageOffset == CGSize(width: -10, height: -20))

        let cropped = BalloonView.clippedBalloonImage(
            solidImage(.blue, size: CGSize(width: 100, height: 80)),
            clipping: CGRect(x: 10, y: 20, width: 40, height: 30)
        )
        #expect(cropped?.size == CGSize(width: 40, height: 30))
    }

    @MainActor
    @Test(arguments: ["inline.tiff", "ui/inline.tiff", #"ui\inline.tiff"#])
    func inlineBalloonImageOccupiesOneTextCharacterAndClearsWithText(filePath: String) async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ourin-inline-balloon-\(UUID().uuidString)")
        let master = directory.appendingPathComponent("ghost/master", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let imageURL = master.appendingPathComponent(filePath.replacingOccurrences(of: "\\", with: "/"))
        try FileManager.default.createDirectory(at: imageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try solidImage(.blue).tiffRepresentation?.write(to: imageURL)

        let gm = GhostManager(ghostURL: directory)
        defer { gm.shutdown() }
        let vm = gm.getBalloonVM(for: gm.currentScope)
        vm.text = "A"
        gm.handleBalloonImage(args: [filePath, "inline"])
        await drainMainQueue()

        #expect(vm.text == "A\u{FFFC}")
        #expect(vm.balloonImages.count == 1)
        #expect(vm.balloonImages.first?.isInline == true)
        #expect(vm.balloonImages.first?.inlineTextOffset == 1)

        vm.text += "B"
        vm.truncateSuffixCharacters(2)
        #expect(vm.text == "A")
        #expect(vm.balloonImages.isEmpty)
    }

    @MainActor
    @Test func inlineBalloonImageIsRenderedInsideText() {
        let vm = BalloonViewModel()
        vm.text = "A\u{FFFC}B"
        vm.balloonImages = [BalloonViewModel.BalloonImage(
            filepath: "inline.png",
            x: 0,
            y: 0,
            isInline: true,
            isOpaque: true,
            useSelfAlpha: false,
            clipping: nil,
            isForeground: false,
            isFixed: false,
            inlineTextOffset: 1,
            image: solidImage(.blue)
        )]

        let host = NSHostingView(rootView: BalloonView(viewModel: vm))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 150)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }

        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            Issue.record("BalloonView did not produce a display bitmap")
            return
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)

        var foundBlue = false
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                var pixel = [Int](repeating: 0, count: 4)
                bitmap.getPixel(&pixel, atX: x, y: y)
                if pixel[2] > 180 && pixel[2] > pixel[0] + 40 {
                    foundBlue = true
                    break
                }
            }
            if foundBlue { break }
        }
        #expect(foundBlue)
    }

    @MainActor
    @Test func firstClickInABalloonActivatesOnlyTheRenderedLink() async throws {
        let size = BalloonView.balloonSize(for: nil, config: nil)
        let rect = BalloonView.textLayoutRect(for: nil, size: size)
        for positioned in [false, true] {
            let model = BalloonViewModel()
            let offset = positioned ? CGPoint(x: 32, y: 24) : .zero
            if positioned { model.moveTextCursor(to: offset) }
            model.text = "選択項目"
            let anchor = BalloonAnchorRange(id: "OnChoose", references: ["7"], text: model.text,
                                            range: NSRange(location: 0, length: model.text.utf16.count),
                                            originPluginID: "fixture", choiceIndex: 7)
            model.anchors = [anchor]
            var clicked = [BalloonAnchorRange]()
            var background = 0
            let view = BalloonView(viewModel: model, onClick: { background += 1 }, onAnchorClick: { clicked.append($0) })
            let panel = GhostInputWindow(ghostContent: NSHostingController(rootView: view))
            panel.isReleasedWhenClosed = false
            panel.isMovableByWindowBackground = true
            panel.setFrame(CGRect(origin: CGPoint(x: 60, y: 60), size: size), display: true)
            panel.orderFront(nil)
            defer { panel.orderOut(nil); panel.close() }
            try await Task.sleep(for: .milliseconds(150))
            let host = try #require(panel.contentView)
            host.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            let point = CGPoint(x: rect.minX + offset.x + 12, y: size.height - rect.minY - offset.y - 8)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 4200, clickCount: 1, pressure: 1))
                try #require(event.window === panel)
                if type == .leftMouseDown { #expect(host.acceptsFirstMouse(for: event)) }
                panel.sendEvent(event)
                try await Task.sleep(for: .milliseconds(40))
            }
            #expect(clicked == [anchor])
            #expect(background == 0)
        }
    }

    @MainActor
    @Test func flowingMenuReachesLastChoiceWithManualAndAutomaticScrolling() async throws {
        let model = BalloonViewModel()
        model.autoscrollEnabled = false
        let choices = (1...14).map { "Choice \($0)" }
        model.text = choices.joined(separator: "\n")
        let lastChoice = try #require(choices.last)
        model.anchorVisitedFontColor = .magenta
        model.anchors = [BalloonAnchorRange(
            id: "", references: [], text: lastChoice, range: (model.text as NSString).range(of: lastChoice),
            visited: true, choiceIndex: choices.count - 1
        )]

        let host = NSHostingView(rootView: BalloonView(viewModel: model))
        let frame = NSRect(x: 0, y: 0, width: 400, height: 150)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        defer { window.orderOut(nil) }

        func findScrollView(in view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
        }
        try await Task.sleep(for: .milliseconds(100))
        let scroll = try #require(findScrollView(in: host))
        let document = try #require(scroll.documentView)
        let clip = scroll.contentView
        func bottom() -> CGFloat { document.frame.height - clip.bounds.height }
        func scrollManually(to y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
        }
        func rendersLastChoice() throws -> Bool {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var pixel = [Int](repeating: 0, count: 4)
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                    bitmap.getPixel(&pixel, atX: x, y: y)
                    if pixel[0] > 160 && pixel[2] > 160 && pixel[1] < 100 { return true }
                }
            }
            return false
        }

        #expect(document.isFlipped)
        #expect(bottom() > 0)
        #expect(scroll.hasVerticalScroller)
        #expect(!scroll.hasHorizontalScroller)
        #expect(clip.bounds.minY == 0)
        #expect(try !rendersLastChoice())
        scrollManually(to: bottom())
        try await Task.sleep(for: .milliseconds(100))
        #expect(abs(clip.bounds.minY - bottom()) < 1)
        #expect(try rendersLastChoice())

        scrollManually(to: 0)
        model.text += "\nExtra line while auto-scroll is disabled"
        try await Task.sleep(for: .milliseconds(100))
        #expect(clip.bounds.minY == 0)
        model.autoscrollEnabled = true
        try await Task.sleep(for: .milliseconds(100))
        #expect(abs(clip.bounds.minY - bottom()) < 1)
        scrollManually(to: 0)
        model.text += "\nExtra line while auto-scroll is enabled"
        try await Task.sleep(for: .milliseconds(100))
        #expect(abs(clip.bounds.minY - bottom()) < 1)
    }

    @MainActor
    @Test func balloonImagesRenderWithoutTextAndForegroundWinsRegardlessOfInputOrder() {
        func solidImage(_ color: NSColor) -> NSImage {
            let image = NSImage(size: CGSize(width: 24, height: 24))
            image.lockFocus()
            color.setFill()
            NSRect(x: 0, y: 0, width: 24, height: 24).fill()
            image.unlockFocus()
            return image
        }

        let vm = BalloonViewModel()
        // 前景を先に入れても、描画時は foreground が background より上に来ることを確認する。
        vm.balloonImages = [
            BalloonViewModel.BalloonImage(
                filepath: "foreground.png", x: 10, y: 10, isInline: false,
                isOpaque: true, useSelfAlpha: false, clipping: nil,
                isForeground: true, isFixed: true, inlineTextOffset: nil, image: solidImage(.blue)
            ),
            BalloonViewModel.BalloonImage(
                filepath: "background.png", x: 10, y: 10, isInline: false,
                isOpaque: true, useSelfAlpha: false, clipping: nil,
                isForeground: false, isFixed: true, inlineTextOffset: nil, image: solidImage(.red)
            )
        ]

        let host = NSHostingView(rootView: BalloonView(viewModel: vm))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 150)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }

        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            Issue.record("BalloonView did not produce a display bitmap")
            return
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var pixel = [Int](repeating: 0, count: 4)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let sampleX = min(max(0, Int((10 + 12) * scale)), bitmap.pixelsWide - 1)
        let sampleY = min(max(0, Int((10 + 12) * scale)), bitmap.pixelsHigh - 1)
        bitmap.getPixel(&pixel, atX: sampleX, y: sampleY)

        #expect(pixel[2] > pixel[0])
    }
}
