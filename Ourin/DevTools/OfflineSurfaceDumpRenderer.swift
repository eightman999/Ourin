import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Static snapshots. No timers, user profiles, executable modules or script callbacks.
final class OfflineSurfaceDumpRenderer {
    private typealias Failure = OfflineSurfaceDump.Failure
    private let shell: URL
    private let scope: Int
    private let transparency: SurfaceTransparencyMode
    private let definitions: [Int: SerikoSurfaceDefinition]
    private let aliases: [String: [Int]]
    private let bindings: Set<Int>
    private let options: OfflineSurfaceDumpOptions
    private let warning: (String) -> Void
    private var inputBudget = 256_000_000
    private lazy var context = CIContext(options: [.useSoftwareRenderer: true])

    init(shell: URL, scope: Int, settings: [String: String], content: String, bindings: Set<Int>,
         options: OfflineSurfaceDumpOptions, warning: @escaping (String) -> Void) {
        self.shell = shell
        self.scope = scope
        transparency = .parse(settings["seriko.use_self_alpha"])
        definitions = SerikoParser.parseSurfaces(content)
        aliases = SerikoParser.parseScopedSurfaceAliases(content)[scope] ?? [:]
        self.bindings = bindings
        self.options = options
        self.warning = warning
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure("cannot create PNG") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure("cannot encode PNG") }
        return data as Data
    }

    private func validate(_ size: CGSize) throws {
        guard size.width > 0, size.height > 0, size.width <= 16384, size.height <= 16384,
              size.width * size.height <= 16_000_000 else { throw Failure("invalid or oversized surface") }
        inputBudget -= Int(size.width * size.height)
        if inputBudget < 0 { throw Failure("image processing budget exceeded") }
    }

    private func decode(_ url: URL) throws -> CGImage? {
        guard try OfflineSurfaceDump.fileSize(url, limit: 64 * 1024 * 1024) != nil else { return nil }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source), (type as String) == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw Failure("expected PNG data in \(url.lastPathComponent)")
        }
        try validate(CGSize(width: width, height: height))
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure("PNG decode failed") }
        return image
    }

    private func image(_ name: String, raw: Bool) throws -> NSImage? {
        let path = (name as NSString).pathExtension.isEmpty ? name + ".png" : name
        let file = try OfflineSurfaceDump.child(path, of: shell)
        guard let cg = try decode(file) else { return nil }
        let size = CGSize(width: cg.width, height: cg.height)
        if !raw {
            let maskName = (path as NSString).deletingPathExtension + ".pna"
            if let mask = try decode(OfflineSurfaceDump.child(maskName, of: shell)) {
                let base = CIImage(cgImage: cg)
                let clear = CIImage(color: .clear).cropped(to: base.extent)
                let result = base.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: CIImage(cgImage: mask)
                ])
                guard let output = context.createCGImage(result, from: base.extent) else { throw Failure("invalid PNA") }
                return NSImage(cgImage: output, size: size)
            }
        }
        let image = NSImage(cgImage: cg, size: size)
        return raw || transparency == .full ? image : RetinaImageLoader.applyingLegacyTransparency(to: image)
    }

    private func mode(_ method: SerikoMethod) -> SurfaceBlendMode {
        switch method {
        case .overlayFast: return .overlayFast
        case .interpolate: return .interpolate
        case .asis: return .asis
        case .replace: return .replace
        case .reduce: return .reduce
        case .blend(let operation, let fast): return .blend(operation, destinationAlphaAware: fast)
        default: return .normal
        }
    }

    /// Retain the origin across both composition passes. Negative offsets extend
    /// this image to the left/top without moving its anchor in the outer layer.
    private func compose(_ inputs: [SurfaceOverlay]) throws -> SurfaceOverlay? {
        guard !inputs.isEmpty else { return nil }
        var bounds = CGRect.zero
        for layer in inputs {
            bounds = bounds.union(CGRect(origin: layer.offset, size: layer.image.size))
        }
        try validate(bounds.size)
        var layers = inputs
        for i in layers.indices {
            layers[i].offset.x -= bounds.minX
            layers[i].offset.y -= bounds.minY
            layers[i].insertionOrder = i
        }
        guard let result = SurfaceBlendRenderer.composite(base: nil, overlays: layers) else {
            throw Failure("surface composition failed")
        }
        return SurfaceOverlay(id: "surface", image: result, offset: bounds.origin)
    }

    private func base(_ id: Int, raw: Bool = false) throws -> SurfaceOverlay? {
        var layers: [SurfaceOverlay] = []
        for element in definitions[id]?.elements ?? [] {
            guard let part = try image(element.filename, raw: raw || element.method == .asis) else {
                warning("[SERIKO] Surface=\(id) missing element \(element.filename)")
                continue
            }
            layers.append(SurfaceOverlay(id: String(element.index), image: part,
                                         offset: CGPoint(x: element.x, y: element.y),
                                         zOrder: element.index, blendMode: mode(element.method)))
        }
        if let composite = try compose(layers) { return composite }
        for name in GhostManager.surfaceImageNames(id: id, scope: scope) {
            if let part = try image(name, raw: raw) { return SurfaceOverlay(id: name, image: part) }
        }
        return nil
    }

    private typealias Animation = SerikoParser.AnimationDefinition
    private func enabled(_ animation: Animation) -> Bool {
        !animation.interval.components.contains(.bind) || bindings.contains(animation.id)
    }

    private func drawable(_ pattern: SerikoPattern) -> Bool {
        switch pattern.method {
        case .overlay, .overlayFast, .base, .move, .add, .bind, .auto, .reduce, .replace, .interpolate, .blend, .asis, .noop:
            return true
        default: return false
        }
    }

    func render(id: Int, animation: String?, emit: (Int?, CGImage) throws -> Void) throws -> Bool {
        let real = aliases[String(id)]?.first ?? id
        let definition = definitions[real]
        let animations = (definition?.animations.values.map { $0 } ?? []).sorted {
            (definition?.layerOrder(for: $0.id) ?? 0) < (definition?.layerOrder(for: $1.id) ?? 0)
        }
        let original = try base(real)
        var bases: [(owner: Int, id: Int, item: SurfaceOverlay)] = []
        var active = Set<Int>()
        var messages = Set<String>()
        func warn(_ message: String) {
            if messages.insert(message).inserted { warning("[SERIKO] Surface=\(id) \(message)") }
        }
        var layers: [Int: [SurfaceOverlay]] = [:]
        var movement: (owner: Int, offset: CGPoint)?
        var travel = CGRect.zero
        func stop(_ owner: Int) {
            active.remove(owner)
            layers[owner] = nil
            bases.removeAll { $0.owner == owner }
            if movement?.owner == owner { movement = nil }
        }
        func apply(_ p: SerikoPattern, _ anim: Animation, stacking: Bool = false) throws {
            active.insert(anim.id)
            if p.method == .noop { return }
            // SERIKO move is absolute relative to the original position. The
            // surface ID (even an empty field) is a dummy, not an image to load.
            if p.method == .move {
                guard !stacking else { warn("move is invalid in a bind pattern"); return }
                movement = (anim.id, CGPoint(x: p.x, y: p.y))
                return
            }
            // A negative base clears only its own replacement. The previously
            // visible base (or the original surface) and its collisions return.
            bases.removeAll { $0.owner == anim.id }
            if !stacking || p.surfaceID < 0 { layers[anim.id] = nil }
            guard p.surfaceID >= 0 else { return }
            let frame = aliases[String(p.surfaceID)]?.first ?? p.surfaceID
            guard var item = try base(frame, raw: p.method == .asis) else {
                warning("[SERIKO] Surface=\(id) missing frame \(p.surfaceID)")
                return
            }
            if p.method == .base { bases.append((anim.id, frame, item)); return }
            item.offset.x += CGFloat(p.x)
            item.offset.y += CGFloat(p.y)
            item.zOrder = anim.options.contains("background") ? -1 : 1
            item.blendMode = mode(p.method)
            layers[anim.id, default: []].append(item)
        }
        for anim in animations where enabled(anim) {
            let intervals = anim.interval.components
            if intervals == [.bind] || intervals.contains(.runonce) || intervals.contains(.always) {
                if let unsupported = anim.patterns.first(where: { !drawable($0) }) {
                    warn("unsupported animation \(anim.id) pattern \(unsupported.index)")
                }
            }
            if intervals == [.bind] {
                for p in anim.patterns where drawable(p) { try apply(p, anim, stacking: true) }
            } else if intervals.contains(.runonce) {
                // A completed runonce releases its temporary motion.
                if let p = anim.patterns.last(where: { drawable($0) && $0.method != .noop && $0.method != .move }) {
                    try apply(p, anim)
                }
            } else if intervals.contains(.always), let p = anim.patterns.first(where: drawable) {
                try apply(p, anim)
            }
        }
        func write(_ number: Int?) throws -> Bool {
            let root = bases.last?.item ?? original
            var all = root.map { [$0] } ?? []
            for anim in animations { all += layers[anim.id] ?? [] }
            guard let composed = try compose(all),
                  let image = composed.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
            let point = movement?.offset ?? .zero
            let motion = travel.union(CGRect(origin: point, size: .zero)).offsetBy(dx: -point.x, dy: -point.y)
            let result = try options.process(image, origin: composed.offset, surface: real, frame: bases.last?.id,
                                             active: active, motion: motion, warning: warn, validate: validate)
            try emit(number, result)
            return true
        }
        guard try write(nil) else { return false }
        guard let animation else { return true }
        guard let target = animations.first(where: { $0.id == Int(animation) || $0.name == animation }),
              enabled(target), !target.patterns.isEmpty else {
            warning("[SERIKO] Surface=\(id) unavailable animation \(animation)")
            return true
        }
        // Use one origin across the numbered frames, so a floating character
        // actually moves in the PNG sequence. Keep the ordinary still unpadded.
        if let point = movement?.offset { travel = travel.union(CGRect(origin: point, size: .zero)) }
        for p in target.patterns where p.method == .move {
            travel = travel.union(CGRect(x: p.x, y: p.y, width: 0, height: 0))
        }
        var count = 0
        for p in target.patterns {
            switch p.method {
            case .stop:
                let stopped = p.surfaceID
                if stopped == target.id { return true }
                stop(stopped)
                continue
            case .parallelStop:
                for stopped in p.referencedAnimationIDs {
                    if stopped == target.id { return true }
                    stop(stopped)
                }
                continue
            default: break
            }
            guard drawable(p) else {
                warn("unsupported animation \(target.id) pattern \(p.index)")
                continue
            }
            guard count < 10_000 else { warning("animation frame limit reached"); break }
            try autoreleasepool {
                try apply(p, target)
                if try write(count) { count += 1 }
            }
        }
        return true
    }
}
