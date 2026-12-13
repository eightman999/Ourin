import AppKit
import Testing
@testable import Ourin

@MainActor
struct BalloonTextMetricsTests {
    private func cursor(_ vm: BalloonViewModel) -> CGPoint {
        vm.currentTextCursor(font: vm.textFont, lineHeight: vm.textLineHeight)
    }

    @Test func repeatedLayoutUsesTheSameWidthAndFaceUntilScaleOrFontChanges() {
        let vm = BalloonViewModel()
        vm.text = String(repeating: "桜鈴 Wi 👩‍💻", count: 100)
        let expected = (vm.text as NSString).size(withAttributes: [.font: vm.textFont]).width
        for _ in 0..<100 {
            #expect(cursor(vm).x == expected)
            _ = vm.textMetrics.face(for: vm.textStyle).display
        }
        #expect(vm.textMetrics.measurements == 1)
        #expect(vm.textMetrics.resolutions == 1)
        vm.scaleX = -1.5
        vm.scaleY = 2
        #expect(cursor(vm).x == expected)
        #expect(vm.textMetrics.measurements == 2)
        vm.fontSize *= 2
        #expect(cursor(vm).x > expected)
        #expect(vm.textMetrics.measurements == 3)
        vm.fontItalic = true
        vm.fontWeight = .bold
        vm.fontSuperscript = true
        let actual = cursor(vm)
        #expect(actual.x == (vm.text as NSString).size(withAttributes: [.font: vm.textStyle.measurementFont]).width)
        #expect(vm.textMetrics.resolutions == 4)
    }

    @Test func identicalTextWithDifferentStyleBoundariesMeasuresAsAWholeLine() {
        let vm = BalloonViewModel()
        vm.text = "ABC"
        let normal = vm.textStyle
        vm.fontSize = 30
        vm.recordTextStyleChange(from: normal)
        vm.text += "世界"
        let large = vm.textStyle
        let expected = NSMutableAttributedString(string: "ABC世界")
        expected.addAttribute(.font, value: normal.measurementFont, range: NSRange(location: 0, length: 3))
        expected.addAttribute(.font, value: large.measurementFont, range: NSRange(location: 3, length: 2))
        #expect(cursor(vm).x == expected.size().width)
        #expect(cursor(vm).x == expected.size().width)
        #expect(vm.textMetrics.measurements == 1)
        vm.appendNewline(advance: 0.5)
        vm.text += "ABC世界"
        let next = cursor(vm)
        #expect(next.x > expected.size().width)
        #expect(next.y == vm.textLineHeight * 0.5)
        #expect(vm.textMetrics.measurements == 2)
        vm.resetBalloonContent()
        #expect(vm.textMetrics.widthCount == 0)
        #expect(vm.textMetrics.fontCount == 0)
    }

    @Test func embeddedFacesAndExactUnicodeDoNotCollide() {
        let vm = BalloonViewModel()
        vm.fontName = "Same descriptor name"
        vm.text = "Cafe\u{301}"
        vm.embeddedFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        _ = cursor(vm)
        vm.text = "Café"
        _ = cursor(vm)
        #expect(vm.textMetrics.measurements == 2)
        vm.embeddedFont = NSFont.systemFont(ofSize: 14)
        let width = cursor(vm).x
        #expect(width == (vm.text as NSString).size(withAttributes: [.font: vm.textStyle.measurementFont]).width)
        #expect(vm.textMetrics.resolutions == 2)
        #expect(vm.textMetrics.measurements == 3)
    }

    @Test func cacheBoundsEntryCountAndRetainedTextAndSkipsOversizedLines() {
        let vm = BalloonViewModel()
        for index in 0..<(BalloonTextMetrics.widthLimit + 12) {
            vm.fontSize = CGFloat(index + 10)
            vm.text = "line \(index)"
            _ = cursor(vm)
        }
        #expect(vm.textMetrics.widthCount == BalloonTextMetrics.widthLimit)
        #expect(vm.textMetrics.fontCount == BalloonTextMetrics.fontLimit)
        vm.fontSize = 12
        for index in 0..<5 {
            vm.text = String(repeating: "a", count: BalloonTextMetrics.byteLimit / 3) + String(index)
            _ = cursor(vm)
        }
        #expect(vm.textMetrics.byteCount <= BalloonTextMetrics.byteLimit)
        #expect(vm.textMetrics.widthCount == 2)
        let retained = vm.textMetrics.byteCount
        vm.text = String(repeating: "b", count: BalloonTextMetrics.byteLimit + 1)
        _ = cursor(vm)
        #expect(vm.textMetrics.byteCount == retained)
    }
}
