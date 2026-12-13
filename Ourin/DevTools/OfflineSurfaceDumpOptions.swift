import Foundation
import CoreGraphics
import CoreText

/// The live AnimationEngine initializes Metal and can read arbitrary collision
/// mask paths. The offline pass accepts only inline geometry, never file names.
struct OfflineSurfaceDumpOptions {
    let backlog: Bool
    let collision: Bool
    private struct Entry {
        let ids: Set<Int>
        let owner: Int?
        let shape: CollisionRegion?
        let icon: CGRect?
    }
    private var entries: [Entry] = []

    init(_ value: String?) throws {
        let fields = value?.lowercased().components(separatedBy: ",") ?? []
        guard fields.allSatisfy({ $0 == "backlog" || $0 == "collision" }) else {
            throw OfflineSurfaceDump.Failure("expected --dump-surface-option backlog,collision")
        }
        backlog = fields.contains("backlog")
        collision = fields.contains("collision")
    }

    mutating func parse(_ content: String, warning: (String) -> Void) throws {
        guard collision || backlog else { return }
        var ids = Set<Int>()
        for raw in content.components(separatedBy: .newlines) {
            let line = SerikoParser.stripComment(from: raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("surface") {
                ids = Set(SerikoParser.parseSurfaceIDs(from: line))
                continue
            }
            if line == "}" { ids = []; continue }
            guard !ids.isEmpty, line.hasPrefix("icon.rect,") || line.contains("collision") else { continue }
            guard line.utf8.count <= 16_384, entries.count < 100_000 else {
                throw OfflineSurfaceDump.Failure("collision data limit exceeded")
            }
            var fields = line.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var key = fields.removeFirst()
            if key == "icon.rect" {
                if let rect = Self.rect(fields) {
                    entries.append(Entry(ids: ids, owner: nil, shape: nil, icon: rect))
                } else if backlog { warning("[SERIKO] invalid icon.rect") }
                continue
            }
            var owner: Int?
            if key.hasPrefix("animation"), let dot = key.firstIndex(of: ".") {
                guard let id = Int(key[..<dot].dropFirst(9)) else { continue }
                owner = id
                key = String(key[key.index(after: dot)...])
            }
            let extended = key.hasPrefix("collisionex")
            let prefix = extended ? "collisionex" : "collision"
            guard key.hasPrefix(prefix), key.dropFirst(prefix.count).allSatisfy(\.isNumber) else { continue }
            if let shape = Self.geometry(fields, extended: extended) {
                entries.append(Entry(ids: ids, owner: owner, shape: shape, icon: nil))
            } else { warning("[SERIKO] unsupported or malformed \(key)") }
        }
    }

    private static func rect(_ fields: [String]) -> CGRect? {
        let values = fields.compactMap { Int32($0).map(Int.init) }
        guard fields.count == 4, values.count == 4, values[0] != values[2], values[1] != values[3] else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1]).standardized
    }

    private static func geometry(_ fields: [String], extended: Bool) -> CollisionRegion? {
        guard fields.count >= 5 else { return nil }
        let name = fields[extended ? 0 : 4]
        guard !name.isEmpty, name.utf8.count <= 512 else { return nil }
        let type = extended ? fields[1].lowercased() : "rect"
        let raw = extended ? Array(fields.dropFirst(2)) : Array(fields.prefix(4))
        let values = raw.compactMap { Int32($0).map { CGFloat($0) } }
        guard values.count == raw.count else { return nil }
        switch type {
        case "rect", "rectangle": return rect(raw).map { CollisionRegion(name: name, rect: $0) }
        case "ellipse": return rect(raw).map { CollisionRegion(name: name, ellipseRect: $0) }
        case "circle" where values.count == 3 && values[2] > 0:
            return CollisionRegion(name: name, circleCenter: CGPoint(x: values[0], y: values[1]), radius: values[2])
        case "polygon", "poly":
            guard values.count >= 6, values.count.isMultiple(of: 2) else { return nil }
            return CollisionRegion(name: name, polygonPoints: stride(from: 0, to: values.count, by: 2).map {
                CGPoint(x: values[$0], y: values[$0 + 1])
            })
        default: return nil
        }
    }

    /// UKADOC icon.rect uses the longer side, centered, without margin or scaling.
    /// The automatic face/head margin is unspecified. Do not invent a percentage.
    private func crop(_ regions: [CollisionRegion], icon: CGRect?, bounds: CGRect, warning: (String) -> Void) -> CGRect {
        guard backlog else { return bounds }
        let face = regions.first { ["face", "顔"].contains($0.name.lowercased()) }
        let head = regions.first { ["head", "頭"].contains($0.name.lowercased()) }
        guard let rect = icon ?? face?.rect ?? head?.rect else {
            warning("backlog: no icon.rect or face/head region; keeping the whole surface")
            return bounds
        }
        if icon == nil { warning("backlog: using face/head region without an automatic margin") }
        let edge = max(rect.width, rect.height)
        return CGRect(x: floor(rect.midX - edge / 2), y: floor(rect.midY - edge / 2), width: edge, height: edge)
    }

    func process(_ image: CGImage, origin: CGPoint, surface: Int, frame: Int?, active: Set<Int>, motion: CGRect,
                 warning: (String) -> Void, validate: (CGSize) throws -> Void) throws -> CGImage {
        guard collision || backlog || motion != .zero else { return image }
        let target = frame ?? surface
        var regions: [CollisionRegion] = []
        var icon: CGRect?
        for entry in entries {
            if let owner = entry.owner {
                guard entry.ids.contains(surface), active.contains(owner) else { continue }
            } else if !entry.ids.contains(target) { continue }
            if let region = entry.shape { regions.append(region) }
            if let value = entry.icon { icon = value }
        }
        let bounds = CGRect(origin: origin, size: CGSize(width: image.width, height: image.height))
        // Express the output rectangle in the surface's local coordinates, so
        // collision regions move with the pixels. A face crop follows the face.
        let canvas = backlog ? crop(regions, icon: icon, bounds: bounds, warning: warning) :
            CGRect(x: bounds.minX + motion.minX, y: bounds.minY + motion.minY,
                   width: bounds.width + motion.width, height: bounds.height + motion.height)
        if canvas == bounds && (!collision || regions.isEmpty) { return image }
        try validate(canvas.size)
        guard regions.count <= 4096,
              let context = CGContext(data: nil, width: Int(canvas.width), height: Int(canvas.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw OfflineSurfaceDump.Failure("surface rendering limit exceeded") }
        context.draw(image, in: CGRect(x: bounds.minX - canvas.minX, y: canvas.maxY - bounds.maxY,
                                      width: bounds.width, height: bounds.height))
        if collision {
            context.translateBy(x: -canvas.minX, y: canvas.maxY)
            context.scaleBy(x: 1, y: -1)
            for region in regions where region.rect.intersects(canvas) {
                draw(region, in: context, canvas: canvas)
            }
        }
        guard let result = context.makeImage() else { throw OfflineSurfaceDump.Failure("cannot render surface options") }
        return result
    }

    private func draw(_ region: CollisionRegion, in context: CGContext, canvas: CGRect) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(red: 0, green: 1, blue: 1, alpha: 1)
        switch region.shape {
        case .rectangle: context.stroke(region.rect)
        case .circle, .ellipse: context.strokeEllipse(in: region.rect)
        case .polygon(let points):
            context.addLines(between: points)
            context.closePath()
            context.strokePath()
        case .imageRegion: return
        }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 11, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: region.name, attributes: attributes))
        let width = ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + 4
        let x = max(canvas.minX, min(canvas.maxX - width, region.rect.minX))
        let y = max(canvas.minY, min(canvas.maxY - 14, region.rect.minY))
        context.setFillColor(gray: 0, alpha: 0.8)
        context.fill(CGRect(x: x, y: y, width: width, height: 14))
        context.translateBy(x: x + 2, y: y + 11)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
    }
}
