import Foundation

/// Window seating options from UKADOC's alignmenttodesktop,osuwari command.
struct OsuwariOptions: Equatable {
    enum Target: Equatable {
        case active
        case fixed
        case title(String)
        case number(Int)

        init?(_ value: String) {
            if value.hasPrefix("@"), value.count > 1 {
                self = .title(String(value.dropFirst()))
            } else if value.hasPrefix("#"), let number = UInt32(value.dropFirst()), number > 0 {
                self = .number(Int(number))
            } else {
                switch value.lowercased() {
                case "active": self = .active
                case "fix": self = .fixed
                default: return nil
                }
            }
        }
    }

    enum Side: String { case center, top, bottom, left, right }
    enum Area: String { case workarea, desktop }
    enum ZOrder: String { case front, back }

    struct Anchor: Equatable {
        enum Point: String { case left, right, top, bottom, center, base, osuwari }

        let x: Point
        let y: Point

        static func parse(_ value: String, allowsSurfacePoint: Bool) -> Anchor? {
            let normalized = ["tl": "left.top", "tr": "right.top", "bl": "left.bottom", "br": "right.bottom"]
            let lower = value.lowercased()
            let words = (normalized[lower] ?? lower).split(separator: ".", omittingEmptySubsequences: false)
            guard let first = words.first, let x = Point(rawValue: String(first)), words.count <= 2 else { return nil }
            let y: Point
            if words.count == 2 {
                guard let point = Point(rawValue: String(words[1])) else { return nil }
                y = point
            } else {
                y = x == .base || x == .osuwari ? x : .top
            }

            let surface: [Point] = allowsSurfacePoint ? [.base, .osuwari] : []
            guard ([.left, .right, .center] + surface).contains(x),
                  ([.top, .bottom, .center] + surface).contains(y) else { return nil }
            return Anchor(x: x, y: y)
        }

        var targetDefault: Anchor {
            let x: Point = x == .left || x == .right ? x : .center
            let y: Point = y == .top || y == .bottom ? y : .center
            return Anchor(x: x, y: y)
        }

        func offset(size: CGSize, base: CGPoint, seat: CGPoint) -> CGPoint {
            func coordinate(_ point: Point, length: CGFloat, base: CGFloat, seat: CGFloat) -> CGFloat {
                switch point {
                case .left, .top: return 0
                case .right, .bottom: return length
                case .center: return length / 2
                case .base: return base
                case .osuwari: return seat
                }
            }
            return CGPoint(
                x: coordinate(x, length: size.width, base: base.x, seat: seat.x),
                y: coordinate(y, length: size.height, base: base.y, seat: seat.y)
            )
        }
    }

    var target: Target = .active
    var alignment = Anchor(x: .osuwari, y: .osuwari)
    var targetAlignment: Anchor?
    var offset: CGPoint = .zero
    var intervalMilliseconds = 100
    var canMoveX = false
    var canMoveY = false
    var noClip = false
    var area: Area = .workarea
    var side: Side = .center
    var margin: [CGFloat] = [0, 0, 0, 0]
    var zOrder: ZOrder = .front

    init(_ arguments: [String] = [], invalidOption: (String) -> Void = { _ in }) {
        for raw in arguments {
            let option = raw.trimmingCharacters(in: .whitespaces)
            guard !option.isEmpty else { continue }
            let fields = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let value = fields.count == 2 ? fields[1].trimmingCharacters(in: .whitespaces) : nil
            if !applyOption(key: fields[0].lowercased(), value: value) {
                invalidOption(String(fields[0]))
            }
        }
    }

    private mutating func applyOption(key: String, value: String?) -> Bool {
        switch key {
        case "--target":
            guard let parsed = value.flatMap(Target.init) else { return false }
            target = parsed
        case "--origin", "--target-origin":
            guard let value, let parsed = Anchor.parse(value, allowsSurfacePoint: key == "--origin") else { return false }
            if key == "--origin" { alignment = parsed }
            else { targetAlignment = parsed }
        case "--x", "--y", "--interval":
            guard let number = value.flatMap(Int.init) else { return false }
            switch key {
            case "--x": offset.x = CGFloat(number)
            case "--y": offset.y = CGFloat(number)
            default: intervalMilliseconds = max(10, number)
            }
        case "--xmove", "--ymove", "--noclip":
            let enabled: Bool
            switch value?.lowercased() {
            case nil, "true", "1": enabled = true
            case "false", "0": enabled = false
            default: return false
            }
            switch key {
            case "--xmove": canMoveX = enabled
            case "--ymove": canMoveY = enabled
            default: noClip = enabled
            }
        case "--area":
            guard let value, let parsed = Area(rawValue: value.lowercased()) else { return false }
            area = parsed
        case "--side":
            guard let value, let parsed = Side(rawValue: value.lowercased()) else { return false }
            side = parsed
        case "--zorder":
            guard let value, let parsed = ZOrder(rawValue: value.lowercased()) else { return false }
            zOrder = parsed
        case "--margin":
            let parts = value?.split(whereSeparator: { $0 == "_" || $0.isWhitespace }) ?? []
            let values = parts.compactMap { Int($0) }
            guard parts.count == 4, values.count == 4 else { return false }
            margin = values.map { CGFloat($0) }
        default:
            return false
        }
        return true
    }

    func fallbackRectangle(for area: CGRect) -> CGRect {
        let thickness: CGFloat = 100
        switch side {
        case .center: return area
        case .top: return CGRect(x: area.minX, y: area.minY - thickness, width: area.width, height: thickness)
        case .bottom: return CGRect(x: area.minX, y: area.maxY, width: area.width, height: thickness)
        case .left: return CGRect(x: area.minX - thickness, y: area.minY, width: thickness, height: area.height)
        case .right: return CGRect(x: area.maxX, y: area.minY, width: thickness, height: area.height)
        }
    }

    func isWithinDisplays(_ frame: CGRect, displays: CGRect) -> Bool {
        frame.minX >= displays.minX - margin[0] && frame.minY >= displays.minY - margin[1]
            && frame.maxX <= displays.maxX + margin[2] && frame.maxY <= displays.maxY + margin[3]
    }
}

/// UKADOC describes all geometry in top-left-origin screen coordinates.
struct OsuwariPosition {
    struct Placement: Equatable {
        let frame: CGRect
        let reference: CGRect
        let usesTarget: Bool
    }

    var lastFrame: CGRect?
    private var lastReference: CGRect?
    private var horizontalFraction: CGFloat?
    private var verticalFraction: CGFloat?

    mutating func place(
        frame: CGRect, base: CGPoint, seat: CGPoint, target: CGRect?, fallback: CGRect,
        displays: CGRect, options: OsuwariOptions
    ) -> Placement {
        if let previous = lastFrame, let reference = lastReference, previous.size == frame.size {
            if options.canMoveX, previous.minX != frame.minX {
                horizontalFraction = Self.fraction(frame.minX - reference.minX, range: reference.width - frame.width)
                    ?? horizontalFraction
            }
            if options.canMoveY, previous.minY != frame.minY {
                verticalFraction = Self.fraction(frame.minY - reference.minY, range: reference.height - frame.height)
                    ?? verticalFraction
            }
        }

        let source = options.alignment.offset(size: frame.size, base: base, seat: seat)
        let targetAnchor = options.targetAlignment ?? options.alignment.targetDefault
        func aligned(to reference: CGRect) -> CGRect {
            let anchor = targetAnchor.offset(size: reference.size, base: .zero, seat: .zero)
            let x = horizontalFraction.map { max(0, reference.width - frame.width) * $0 }
                ?? (anchor.x - source.x + options.offset.x)
            let y = verticalFraction.map { max(0, reference.height - frame.height) * $0 }
                ?? (anchor.y - source.y + options.offset.y)
            return CGRect(origin: CGPoint(x: reference.minX + x, y: reference.minY + y), size: frame.size)
        }
        if let target {
            let proposed = aligned(to: target)
            if options.noClip || options.isWithinDisplays(proposed, displays: displays) {
                return Placement(frame: proposed, reference: target, usesTarget: true)
            }
        }
        return Placement(frame: aligned(to: fallback), reference: fallback, usesTarget: false)
    }

    mutating func didPlace(frame: CGRect, relativeTo reference: CGRect) {
        lastFrame = frame
        lastReference = reference
    }

    private static func fraction(_ offset: CGFloat, range: CGFloat) -> CGFloat? {
        guard range > 0 else { return nil }
        return min(1, max(0, offset / range))
    }
}
