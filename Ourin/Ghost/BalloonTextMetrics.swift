import AppKit
import SwiftUI

/// Per balloon. Only intrinsic, unwrapped metrics are shared. SwiftUI remains
/// responsible for wrapping, images, selection and the final scale transform.
final class BalloonTextMetrics {
    static let fontLimit = 48
    static let widthLimit = 128
    static let byteLimit = 128 * 1024

    struct Face {
        let font: NSFont
        let display: Font
        let height: CGFloat
    }

    private struct FaceEntry {
        let style: BalloonViewModel.TextStyle
        let face: Face
    }

    /// Retain the actual font, including its font data, while the key is live.
    /// Embedded fonts can have the same family, PostScript name and point size.
    private struct Span: Hashable {
        let range: NSRange
        let font: NSFont

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.range == rhs.range && lhs.font === rhs.font
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(range)
            hasher.combine(ObjectIdentifier(font))
        }
    }

    private struct Line: Hashable {
        // String equality normalizes Unicode. Attribute ranges are UTF-16 offsets
        // and must refer to precisely the same spelling, including combining marks.
        let bytes: Data
        let spans: [Span]
        let attributed: Bool
    }

    private var faces: [FaceEntry] = []
    private var widths: [Line: CGFloat] = [:]
    private var order: [Line] = []
    private(set) var byteCount = 0
    private var scale = CGSize.zero

    var fontCount: Int { faces.count }
    var widthCount: Int { widths.count }
    private(set) var measurements = 0
    private(set) var resolutions = 0

    func reset() {
        faces.removeAll(keepingCapacity: true)
        widths.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        byteCount = 0
    }

    func updateScale(x: Double, y: Double) {
        let next = CGSize(width: x.isFinite ? x : 1, height: y.isFinite ? y : 1)
        if next != scale {
            reset()
            scale = next
        }
    }

    func face(for style: BalloonViewModel.TextStyle) -> Face {
        if let entry = faces.first(where: { $0.style.embeddedFont === style.embeddedFont && $0.style == style }) {
            return entry.face
        }
        resolutions &+= 1
        let font = style.measurementFont
        let display: Font
        if let named = style.namedFont {
            display = style.embeddedFont != nil
                ? Font(named as CTFont)
                : Font.custom(named.fontName, size: style.pointSize).weight(style.weight)
        } else {
            display = Font.system(size: style.pointSize, weight: style.weight)
        }
        let face = Face(font: font, display: display, height: font.ascender + abs(font.descender) + font.leading)
        if faces.count == Self.fontLimit { faces.removeFirst() }
        faces.append(FaceEntry(style: style, face: face))
        return face
    }

    func width(of text: String, font: NSFont, runs: [BalloonViewModel.StyledTextRange], start: Int) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let spans = runs.isEmpty ? [Span(range: NSRange(location: 0, length: text.utf16.count), font: font)] :
            runs.map { run in
                Span(range: NSRange(location: run.range.location - start, length: run.range.length),
                     font: face(for: run.style).font)
            }

        func measure() -> CGFloat {
            measurements &+= 1
            if runs.isEmpty { return (text as NSString).size(withAttributes: [.font: font]).width }
            let styled = NSMutableAttributedString(string: text)
            for span in spans { styled.addAttribute(.font, value: span.font, range: span.range) }
            return styled.size().width
        }

        guard text.utf8.count <= Self.byteLimit, spans.count <= 64 else { return measure() }
        let key = Line(bytes: Data(text.utf8), spans: spans, attributed: !runs.isEmpty)
        if let hit = widths[key] { return hit }
        let width = measure()
        while widths.count >= Self.widthLimit || byteCount + key.bytes.count > Self.byteLimit {
            let oldest = order.removeFirst()
            widths.removeValue(forKey: oldest)
            byteCount -= oldest.bytes.count
        }
        widths[key] = width
        byteCount += key.bytes.count
        order.append(key)
        return width
    }
}
