import AppKit
import Combine
import CoreGraphics

/// SERIKO image-compositing methods that depend on the destination alpha.
enum SurfaceBlendMode: Equatable {
    case normal
    case overlayFast
    case interpolate
    case asis
    case replace
    case reduce
    case blend(SerikoBlendMode, destinationAlphaAware: Bool)
}

/// Image instances are immutable inputs supplied by the surface loader.
/// Retaining the previous frame's inputs prevents identity reuse.
final class SurfaceCompositionCache: ObservableObject {
    private struct ImageInput: Equatable {
        let image: NSImage
        let size: CGSize

        init(_ image: NSImage) { self.image = image; self.size = image.size }
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.image === rhs.image && lhs.size == rhs.size
        }
    }

    private struct LayerInput: Equatable {
        let image: ImageInput
        let offset: CGPoint
        let alpha: Double
        let zOrder: Int
        let insertionOrder: Int
        let mode: SurfaceBlendMode

        init(_ layer: SurfaceOverlay) {
            image = ImageInput(layer.image)
            offset = layer.offset
            alpha = layer.alpha
            zOrder = layer.zOrder
            insertionOrder = layer.insertionOrder
            mode = layer.blendMode
        }
    }

    private var layerInputs: [LayerInput]?
    private var rendered: NSImage?
    private let prefixByteLimit: Int
    private var prefix: SurfaceBlendRenderer.Prefix?

    // Keep nested dress-up caches small. Only a character view opts into an
    // additional buffer for layers below the changing eyes, mouth, etc.
    init(prefixByteLimit: Int = 0) { self.prefixByteLimit = prefixByteLimit }

    var cachedPrefixCount: Int { prefix?.count ?? 0 }

    func composite(base: NSImage?, overlays: [SurfaceOverlay]) -> NSImage? {
        let ordered = SurfaceBlendRenderer.orderedLayers(base: base, overlays: overlays)
        let inputs = ordered.map(LayerInput.init)
        if layerInputs == inputs { return rendered }
        var common = 0
        if prefixByteLimit > 0, let previous = layerInputs {
            while common < min(previous.count, inputs.count), previous[common] == inputs[common] {
                common += 1
            }
        }
        let rendered = SurfaceBlendRenderer.render(ordered, common: common, prefix: &prefix,
                                                   byteLimit: prefixByteLimit)
        layerInputs = inputs
        self.rendered = rendered
        return rendered
    }
}

/// CPU compositor for SERIKO methods whose result cannot be represented by a
/// simple SwiftUI opacity modifier. The input/output buffers use an
/// unpremultiplied RGBA layout with rows ordered from the top of the image.
enum SurfaceBlendRenderer {
    fileprivate struct Prefix {
        let size: CGSize
        let count: Int
        let pixels: [UInt8]
    }

    static func composite(base: NSImage?, overlays: [SurfaceOverlay]) -> NSImage? {
        var prefix: Prefix?
        return render(orderedLayers(base: base, overlays: overlays), common: 0, prefix: &prefix, byteLimit: 0)
    }

    fileprivate static func orderedLayers(base: NSImage?, overlays: [SurfaceOverlay]) -> [SurfaceOverlay] {
        // Treat the base as an ordinary layer so `background` animations can
        // be placed before it. A synthetic insertion order keeps the base
        // before ordinary zOrder=0 overlays while preserving all existing
        // overlay ordering rules.
        var layers = overlays
        if let base {
            layers.append(SurfaceOverlay(
                id: "__base_surface__",
                image: base,
                zOrder: 0,
                insertionOrder: Int.min,
                blendMode: .normal
            ))
        }
        return SurfaceOverlay.sortedForDisplay(layers)
    }

    fileprivate static func render(_ ordered: [SurfaceOverlay], common: Int, prefix: inout Prefix?,
                                   byteLimit: Int) -> NSImage? {
        let canvasSize = canvasSize(base: nil, overlays: ordered)
        guard let width = Int(exactly: canvasSize.width.rounded(.up)), width > 0,
              let height = Int(exactly: canvasSize.height.rounded(.up)), height > 0,
              width <= Int.max / 4 / height else {
            prefix = nil
            return nil
        }
        let size = CGSize(width: width, height: height)
        if let saved = prefix, saved.size != size || saved.count > common { prefix = nil }
        var destination = prefix?.pixels ?? imagePixels(nil, size: size)
        // Cache only a contiguous prefix, in final stacking order. Alpha-aware
        // methods cannot use a separately composited suffix. An Array write
        // copies the saved pixels once, before drawing the changing layers.
        let keep = destination.count <= byteLimit ? min(ordered.count - 1, common) : 0
        for index in (prefix?.count ?? 0)..<ordered.count {
            if index == keep && keep > 0 && prefix?.count != keep {
                prefix = Prefix(size: size, count: index, pixels: destination)
            }
            let overlay = ordered[index]
            guard overlay.image.isValid else { continue }

            let sourceSize = CGSize(
                width: max(1, overlay.image.size.width.rounded(.up)),
                height: max(1, overlay.image.size.height.rounded(.up))
            )
            let source = imagePixels(overlay.image, size: sourceSize)
            composite(
                destinationPixels: &destination,
                destinationSize: size,
                sourcePixels: source,
                sourceSize: sourceSize,
                offset: overlay.offset,
                mode: overlay.blendMode,
                opacity: overlay.alpha
            )
        }
        return image(pixels: destination, size: size)
    }

    /// Testable pixel-level composition entry point.
    static func composite(
        destinationPixels: [UInt8],
        destinationSize: CGSize,
        sourcePixels: [UInt8],
        sourceSize: CGSize,
        offset: CGPoint = .zero,
        mode: SurfaceBlendMode,
        opacity: Double = 1
    ) -> [UInt8] {
        var result = destinationPixels
        composite(destinationPixels: &result, destinationSize: destinationSize,
                  sourcePixels: sourcePixels, sourceSize: sourceSize,
                  offset: offset, mode: mode, opacity: opacity)
        return result
    }

    private static func composite(
        destinationPixels: inout [UInt8],
        destinationSize: CGSize,
        sourcePixels: [UInt8],
        sourceSize: CGSize,
        offset: CGPoint,
        mode: SurfaceBlendMode,
        opacity: Double
    ) {
        // Validate dimensions with division before any pixel-count products.
        guard let destinationWidth = Int(exactly: destinationSize.width.rounded(.up)), destinationWidth > 0,
              let destinationHeight = Int(exactly: destinationSize.height.rounded(.up)), destinationHeight > 0,
              let sourceWidth = Int(exactly: sourceSize.width.rounded(.up)), sourceWidth > 0,
              let sourceHeight = Int(exactly: sourceSize.height.rounded(.up)), sourceHeight > 0,
              destinationWidth <= destinationPixels.count / 4 / destinationHeight,
              sourceWidth <= sourcePixels.count / 4 / sourceHeight else { return }

        let count = destinationWidth * destinationHeight * 4
        if destinationPixels.count > count { destinationPixels.removeLast(destinationPixels.count - count) }
        guard let offsetX = Int(exactly: offset.x.rounded(.down)),
              let offsetY = Int(exactly: offset.y.rounded(.down)),
              offsetX > -sourceWidth, offsetX < destinationWidth,
              offsetY > -sourceHeight, offsetY < destinationHeight else { return }
        let clampedOpacity = max(0, min(1, opacity))
        let rowMode: OurinPixelMode?
        switch mode {
        case .normal: rowMode = OurinNormal
        case .overlayFast: rowMode = OurinOverlayFast
        case .interpolate: rowMode = OurinInterpolate
        case .asis: rowMode = OurinAsIs
        case .replace: rowMode = OurinReplace
        case .reduce: rowMode = OurinReduce
        case .blend: rowMode = nil
        }
        let startX = max(0, -offsetX), endX = min(sourceWidth, destinationWidth - offsetX)
        let startY = max(0, -offsetY), endY = min(sourceHeight, destinationHeight - offsetY)
        guard startX < endX, startY < endY else { return }
        destinationPixels.withUnsafeMutableBufferPointer { destinationBuffer in
            sourcePixels.withUnsafeBufferPointer { sourceBuffer in
                // Dimensions/counts were checked once above. Raw pointers avoid
                // repeating buffer bounds checks for every channel in debug builds.
                guard let result = destinationBuffer.baseAddress,
                      let sourcePixels = sourceBuffer.baseAddress else { return }
                for sourceY in startY..<endY {
                    var sourceIndex = (sourceY * sourceWidth + startX) * 4
                    var destinationIndex = ((sourceY + offsetY) * destinationWidth + startX + offsetX) * 4
                    if let rowMode {
                        OurinCompositeRow(result.advanced(by: destinationIndex),
                                          sourcePixels.advanced(by: sourceIndex),
                                          endX - startX, rowMode, clampedOpacity)
                        continue
                    }
                    guard case .blend(_, let destinationAlphaAware) = mode else { return }
                    for sourceX in startX..<endX {
                        defer { sourceIndex += 4; destinationIndex += 4 }
                        let destinationAlphaByte = result[destinationIndex + 3]
                        let sourceAlpha = Double(sourcePixels[sourceIndex + 3]) / 255 * clampedOpacity
                        let destinationAlpha = Double(destinationAlphaByte) / 255
                        let effectiveAlpha = sourceAlpha * (destinationAlphaAware ? destinationAlpha : 1)
                        if effectiveAlpha == 0 {
                            if destinationAlphaByte == 0 {
                                result[destinationIndex] = 0
                                result[destinationIndex + 1] = 0
                                result[destinationIndex + 2] = 0
                            }
                            continue
                        }
                        let outputAlpha = effectiveAlpha + destinationAlpha * (1 - effectiveAlpha)
                        let sourceRed = Double(sourcePixels[sourceIndex]) / 255
                        let sourceGreen = Double(sourcePixels[sourceIndex + 1]) / 255
                        let sourceBlue = Double(sourcePixels[sourceIndex + 2]) / 255
                        let destinationRed = Double(result[destinationIndex]) / 255
                        let destinationGreen = Double(result[destinationIndex + 1]) / 255
                        let destinationBlue = Double(result[destinationIndex + 2]) / 255
                        let blended = blendComponents(
                            mode: mode,
                            source: (sourceRed, sourceGreen, sourceBlue),
                            destination: (destinationRed, destinationGreen, destinationBlue),
                            x: sourceX,
                            y: sourceY
                        )
                        let red = compositedComponent(
                            source: blended.0,
                            destination: destinationRed,
                            sourceAlpha: effectiveAlpha,
                            destinationAlpha: destinationAlpha,
                            outputAlpha: outputAlpha
                        )
                        let green = compositedComponent(
                            source: blended.1,
                            destination: destinationGreen,
                            sourceAlpha: effectiveAlpha,
                            destinationAlpha: destinationAlpha,
                            outputAlpha: outputAlpha
                        )
                        let blue = compositedComponent(
                            source: blended.2,
                            destination: destinationBlue,
                            sourceAlpha: effectiveAlpha,
                            destinationAlpha: destinationAlpha,
                            outputAlpha: outputAlpha
                        )

                        result[destinationIndex] = byte(red)
                        result[destinationIndex + 1] = byte(green)
                        result[destinationIndex + 2] = byte(blue)
                        result[destinationIndex + 3] = byte(outputAlpha)
                    }
                }
            }
        }
    }

    private static func blendComponents(
        mode: SurfaceBlendMode,
        source: (Double, Double, Double),
        destination: (Double, Double, Double),
        x: Int,
        y: Int
    ) -> (Double, Double, Double) {
        guard case .blend(let blend, _) = mode else { return source }

        switch blend {
        case .multiply:
            return componentWise(source, destination) { $0 * $1 }
        case .screen:
            return componentWise(source, destination) { $0 + $1 - $0 * $1 }
        case .overlay:
            return componentWise(source, destination) { s, d in
                d <= 0.5 ? 2 * s * d : 1 - 2 * (1 - s) * (1 - d)
            }
        case .add, .addGlow:
            return componentWise(source, destination) { min(1, $0 + $1) }
        case .softLight:
            return componentWise(source, destination) { s, d in
                if s <= 0.5 {
                    return d - (1 - 2 * s) * d * (1 - d)
                }
                let g = d <= 0.25 ? ((16 * d - 12) * d + 4) * d : sqrt(d)
                return d + (2 * s - 1) * (g - d)
            }
        case .hardLight:
            return componentWise(source, destination) { s, d in
                s <= 0.5 ? 2 * s * d : 1 - 2 * (1 - s) * (1 - d)
            }
        case .colorDodge, .colorDodgeGlow:
            return componentWise(source, destination) { s, d in
                s >= 1 ? 1 : min(1, d / max(1e-9, 1 - s))
            }
        case .colorBurn:
            return componentWise(source, destination) { s, d in
                s <= 0 ? 0 : 1 - min(1, (1 - d) / s)
            }
        case .linearBurn:
            return componentWise(source, destination) { max(0, $0 + $1 - 1) }
        case .difference:
            return componentWise(source, destination) { abs($0 - $1) }
        case .exclusion:
            return componentWise(source, destination) { $0 + $1 - 2 * $0 * $1 }
        case .subtract:
            return componentWise(source, destination) { max(0, $1 - $0) }
        case .divide:
            return componentWise(source, destination) { s, d in
                s <= 1e-9 ? 1 : min(1, d / s)
            }
        case .darken:
            return componentWise(source, destination, function: min)
        case .lighten:
            return componentWise(source, destination, function: max)
        case .darkerColor:
            return luminance(destination) <= luminance(source) ? destination : source
        case .lighterColor:
            return luminance(destination) >= luminance(source) ? destination : source
        case .vividLight:
            return componentWise(source, destination) { s, d in
                s < 0.5
                    ? colorBurnComponent(base: d, blend: min(1, 2 * s))
                    : colorDodgeComponent(base: d, blend: min(1, 2 * (s - 0.5)))
            }
        case .linearLight:
            return componentWise(source, destination) { s, d in max(0, min(1, d + 2 * s - 1)) }
        case .pinLight:
            return componentWise(source, destination) { s, d in
                s < 0.5 ? min(d, 2 * s) : max(d, 2 * s - 1)
            }
        case .hardMix:
            let vivid = blendComponents(mode: .blend(.vividLight, destinationAlphaAware: false), source: source, destination: destination, x: x, y: y)
            return (
                vivid.0 >= 0.5 ? 1 : 0,
                vivid.1 >= 0.5 ? 1 : 0,
                vivid.2 >= 0.5 ? 1 : 0
            )
        case .hue:
            return hslComposite(source: source, destination: destination, preserve: .hue)
        case .saturation:
            return hslComposite(source: source, destination: destination, preserve: .saturation)
        case .color:
            return hslComposite(source: source, destination: destination, preserve: .color)
        case .luminosity:
            return hslComposite(source: source, destination: destination, preserve: .luminosity)
        case .dither:
            // SSP の dither は実装依存の乱数ではなく、隣接画素へ分散する
            // 二値化合成として安定させる。フレームごとのちらつきを避けるため
            // 座標ベースの 2x2 Bayer 閾値を使う。
            let threshold = [0.0, 0.5, 0.75, 0.25][((y & 1) * 2) + (x & 1)]
            return (
                source.0 >= threshold ? source.0 : destination.0,
                source.1 >= threshold ? source.1 : destination.1,
                source.2 >= threshold ? source.2 : destination.2
            )
        }
    }

    private enum HSLComponent {
        case hue, saturation, color, luminosity
    }

    private struct HSL {
        let h: Double
        let s: Double
        let l: Double
    }

    private static func hslComposite(
        source: (Double, Double, Double),
        destination: (Double, Double, Double),
        preserve component: HSLComponent
    ) -> (Double, Double, Double) {
        let s = hsl(source)
        let d = hsl(destination)
        switch component {
        case .hue:
            return rgb(h: s.h, s: d.s, l: d.l)
        case .saturation:
            return rgb(h: d.h, s: s.s, l: d.l)
        case .color:
            return rgb(h: s.h, s: s.s, l: d.l)
        case .luminosity:
            return rgb(h: d.h, s: d.s, l: s.l)
        }
    }

    private static func hsl(_ color: (Double, Double, Double)) -> HSL {
        let maxValue = max(color.0, max(color.1, color.2))
        let minValue = min(color.0, min(color.1, color.2))
        let lightness = (maxValue + minValue) / 2
        let delta = maxValue - minValue
        guard delta > 1e-9 else { return HSL(h: 0, s: 0, l: lightness) }

        let saturation = lightness > 0.5
            ? delta / max(1e-9, 2 - maxValue - minValue)
            : delta / max(1e-9, maxValue + minValue)
        let hueBase: Double
        if maxValue == color.0 {
            hueBase = (color.1 - color.2) / delta + (color.1 < color.2 ? 6 : 0)
        } else if maxValue == color.1 {
            hueBase = (color.2 - color.0) / delta + 2
        } else {
            hueBase = (color.0 - color.1) / delta + 4
        }
        return HSL(h: hueBase / 6, s: saturation, l: lightness)
    }

    private static func rgb(h: Double, s: Double, l: Double) -> (Double, Double, Double) {
        guard s > 1e-9 else { return (l, l, l) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        return (
            hueToRGB(p: p, q: q, t: h + 1 / 3),
            hueToRGB(p: p, q: q, t: h),
            hueToRGB(p: p, q: q, t: h - 1 / 3)
        )
    }

    private static func hueToRGB(p: Double, q: Double, t value: Double) -> Double {
        var t = value
        if t < 0 { t += 1 }
        if t > 1 { t -= 1 }
        if t < 1 / 6 { return p + (q - p) * 6 * t }
        if t < 1 / 2 { return q }
        if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
        return p
    }

    private static func componentWise(
        _ source: (Double, Double, Double),
        _ destination: (Double, Double, Double),
        function: (Double, Double) -> Double
    ) -> (Double, Double, Double) {
        (
            max(0, min(1, function(source.0, destination.0))),
            max(0, min(1, function(source.1, destination.1))),
            max(0, min(1, function(source.2, destination.2)))
        )
    }

    private static func luminance(_ color: (Double, Double, Double)) -> Double {
        0.2126 * color.0 + 0.7152 * color.1 + 0.0722 * color.2
    }

    private static func colorBurnComponent(base: Double, blend: Double) -> Double {
        blend <= 0 ? 0 : 1 - min(1, (1 - base) / blend)
    }

    private static func colorDodgeComponent(base: Double, blend: Double) -> Double {
        blend >= 1 ? 1 : min(1, base / max(1e-9, 1 - blend))
    }

    private static func canvasSize(base: NSImage?, overlays: [SurfaceOverlay]) -> CGSize {
        var width = base?.size.width ?? 0
        var height = base?.size.height ?? 0
        for overlay in overlays where overlay.image.isValid {
            width = max(width, overlay.offset.x + overlay.image.size.width)
            height = max(height, overlay.offset.y + overlay.image.size.height)
        }
        return CGSize(width: max(0, width), height: max(0, height))
    }

    private static func imagePixels(_ image: NSImage?, size: CGSize) -> [UInt8] {
        guard let width = Int(exactly: size.width.rounded(.up)), width > 0,
              let height = Int(exactly: size.height.rounded(.up)), height > 0,
              width <= Int.max / 4 / height else { return [] }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let image else { return pixels }
        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return pixels
        }
        pixels.withUnsafeMutableBufferPointer { buffer in
            guard let address = buffer.baseAddress, let context = CGContext(
                data: address, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return }
            // 先頭行は画像の上端。上下を反転させるとパーツのオフセットも反転する。
            context.draw(cgImage, in: CGRect(origin: .zero, size: size))
            OurinUnpremultiplyRGBA(address, buffer.count / 4)
        }
        return pixels
    }

    private static func image(pixels: [UInt8], size: CGSize) -> NSImage? {
        let width = Int(size.width.rounded(.up))
        let height = Int(size.height.rounded(.up))
        guard width > 0, height > 0, pixels.count >= width * height * 4 else { return nil }
        // `pixels` はコンポジタの上端始まりの行順で、CGImage のデータも上端始まりなので
        // そのまま渡す（行反転は不要）。
        let bytesPerRow = width * 4
        guard let provider = CGDataProvider(data: Data(pixels.prefix(height * bytesPerRow)) as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: CGSize(width: width, height: height))
    }

    private static func compositedComponent(
        source: Double,
        destination: Double,
        sourceAlpha: Double,
        destinationAlpha: Double,
        outputAlpha: Double
    ) -> Double {
        guard outputAlpha > 0 else { return 0 }
        return (source * sourceAlpha + destination * destinationAlpha * (1 - sourceAlpha)) / outputAlpha
    }

    private static func byte(_ value: Double) -> UInt8 {
        UInt8((max(0, min(1, value)) * 255).rounded())
    }
}
