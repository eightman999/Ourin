import AppKit
import Foundation

/// 同梱ゴーストに依存せず、テストごとに最小の ghost/shell/balloon を一時ディレクトリへ組み立てる。
enum TestGhostFixture {
    struct Pixel { var r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255 }

    static func makeRoot(_ prefix: String = "ourin-fixture") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// `shell/master` を作って返す。
    static func makeShell(in root: URL) throws -> URL {
        let shell = root.appendingPathComponent("shell/master", isDirectory: true)
        try FileManager.default.createDirectory(at: shell, withIntermediateDirectories: true)
        return shell
    }

    /// AppKit's mouseEvent initializer defaults to button 0 even for otherMouseDown.
    /// Round-trip via the attached CGEvent to retain the test window and supply
    /// the real button/wheel fields. Never post events to the system.
    @MainActor
    static func pointerEvent(in window: NSWindow, at point: NSPoint, timestamp: TimeInterval,
                             type: NSEvent.EventType, button: Int = 2, wheel: Int = 0) -> NSEvent? {
        guard let height = window.contentView?.bounds.height,
              let base = NSEvent.mouseEvent(with: type == .scrollWheel ? .mouseMoved : type,
                                            location: point, modifierFlags: [], timestamp: timestamp,
                                            windowNumber: window.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: 0.7),
              let cg = base.cgEvent?.copy() else { return nil }
        // Ordered windows receive screen coordinates in Quartz's top-left
        // coordinate space. Offscreen fixture windows keep a local origin.
        if window.isVisible, let primary = NSScreen.screens.first {
            let screen = window.convertPoint(toScreen: point)
            cg.location = NSPoint(x: screen.x, y: primary.frame.maxY - screen.y)
        } else {
            cg.location = NSPoint(x: point.x, y: height - point.y)
        }
        if type == .scrollWheel {
            cg.type = .scrollWheel
            cg.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(wheel))
            cg.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Int64(wheel) << 16)
        } else {
            cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        }
        guard let event = NSEvent(cgEvent: cg), event.window === window else { return nil }
        let actual = event.locationInWindow
        if actual == point { return event }

        // WindowServer can scale as well as translate an ordered window.
        // Measure both axes without posting events, then invert its current
        // transform. All copies keep the original target and button fields.
        func shifted(_ dx: CGFloat, _ dy: CGFloat) -> NSEvent? {
            guard let copy = cg.copy() else { return nil }
            copy.location = CGPoint(x: cg.location.x + dx, y: cg.location.y + dy)
            guard let result = NSEvent(cgEvent: copy), result.window === window else { return nil }
            return result
        }
        let step: CGFloat = 32
        guard let x = shifted(step, 0)?.locationInWindow, let y = shifted(0, step)?.locationInWindow else { return nil }
        let toLocal = CGAffineTransform(a: (x.x - actual.x) / step, b: (x.y - actual.y) / step,
                                        c: (y.x - actual.x) / step, d: (y.y - actual.y) / step,
                                        tx: actual.x, ty: actual.y)
        guard abs(toLocal.a * toLocal.d - toLocal.b * toLocal.c) > 1e-9 else { return nil }
        let delta = point.applying(toLocal.inverted())
        guard delta.x.isFinite, delta.y.isFinite else { return nil }
        return shifted(delta.x, delta.y)
    }

    /// `pixel(x, y)` で塗った PNG を書く（y は上から数える）。alpha 無しなら RGB で書く。
    static func writePNG(
        to url: URL, width: Int, height: Int, hasAlpha: Bool = false,
        pixel: (Int, Int) -> Pixel
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: hasAlpha ? 4 : 3, hasAlpha: hasAlpha,
            isPlanar: false, colorSpaceName: .deviceRGB, bitmapFormat: [],
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw CocoaError(.fileWriteUnknown) }
        for y in 0..<height {
            for x in 0..<width {
                let p = pixel(x, y)
                var values = hasAlpha ? [Int(p.r), Int(p.g), Int(p.b), Int(p.a)] : [Int(p.r), Int(p.g), Int(p.b)]
                values.withUnsafeMutableBufferPointer { bitmap.setPixel($0.baseAddress!, atX: x, y: y) }
            }
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url)
    }

    /// 純緑 (0,255,0) 背景に、左下寄りの非対称な赤ブロックを置いた RGB PNG（クロマキー・向きの検証用）。
    static func writeGreenKeyedPNG(to url: URL) throws {
        try writePNG(to: url, width: 12, height: 10) { x, y in
            (2...4).contains(x) && (6...8).contains(y)
                ? Pixel(r: 255, g: 0, b: 0)
                : Pixel(r: 0, g: 255, b: 0)
        }
    }

    /// 単色の不透明 PNG。
    static func writeSolidPNG(to url: URL, width: Int, height: Int, color: Pixel = Pixel(r: 200, g: 120, b: 160)) throws {
        try writePNG(to: url, width: width, height: height) { _, _ in color }
    }
}
