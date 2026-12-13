import SwiftUI
import AppKit

/// A view that displays a ghost's dialogue in a balloon.
struct BalloonView: View {
    /// The ViewModel that provides balloon text.
    @ObservedObject var viewModel: BalloonViewModel
    var onClick: (() -> Void)? = nil
    /// `\_a` 範囲アンカーがクリックされたときに、クリックされたアンカーを通知する。
    var onAnchorClick: ((BalloonAnchorRange) -> Void)? = nil
    /// `\_a` 範囲アンカーの実ポインタ入退場を通知する（true=入場、false=退場）。
    var onAnchorHover: ((BalloonAnchorRange, Bool) -> Void)? = nil

    // Balloon configuration and image loader
    var config: BalloonConfig?
    var imageLoader: BalloonImageLoader?

    // バルーンの既定サイズ（画像も maxwidth/maxheight も無い場合のフォールバック）
    private static let fallbackBalloonSize = CGSize(width: 400, height: 150)

    /// 変換後の実表示サイズ。負の倍率は反転表示なので、レイアウト領域は絶対値で求める。
    static func scaledSize(for baseSize: CGSize, scaleX: Double, scaleY: Double) -> CGSize {
        let x = scaleX.isFinite ? abs(CGFloat(scaleX)) : 1
        let y = scaleY.isFinite ? abs(CGFloat(scaleY)) : 1
        return CGSize(width: baseSize.width * x, height: baseSize.height * y)
    }

    /// \_b の --clipping を SwiftUI の表示矩形へ変換した結果。
    struct BalloonImageLayout: Equatable {
        let displaySize: CGSize
        let imageOffset: CGSize
    }

    /// 画像の切り抜き範囲を画像境界内へ制限し、表示後のサイズと元画像のオフセットを求める。
    /// UKADOC の clipping は画像側の左・上・右・下座標であり、切り抜いた部分は
    /// \_b の x/y 位置を左上として表示する。
    static func balloonImageLayout(for imageSize: CGSize, clipping: CGRect?) -> BalloonImageLayout {
        guard let clipped = normalizedBalloonImageClipping(for: imageSize, clipping: clipping) else {
            return BalloonImageLayout(displaySize: imageSize, imageOffset: .zero)
        }
        return BalloonImageLayout(
            displaySize: clipped.size,
            imageOffset: CGSize(width: -clipped.minX, height: -clipped.minY)
        )
    }

    /// clipping の座標を画像境界内へ正規化する。不正値は nil（画像全体表示）とする。
    static func normalizedBalloonImageClipping(for imageSize: CGSize, clipping: CGRect?) -> CGRect? {
        guard let clipping,
              imageSize.width > 0,
              imageSize.height > 0 else {
            return nil
        }
        let clipped = clipping.standardized.intersection(CGRect(origin: .zero, size: imageSize))
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        return clipped
    }

    /// inline 画像用に、clipping 範囲だけを持つ NSImage を生成する。
    /// NSImage のCG座標（左下原点）へ変換してから切り抜く。
    static func clippedBalloonImage(_ image: NSImage, clipping: CGRect?) -> NSImage? {
        guard let clipping,
              let clipped = normalizedBalloonImageClipping(for: image.size, clipping: clipping),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return image
        }
        let scaleX = CGFloat(cgImage.width) / max(image.size.width, 1)
        let scaleY = CGFloat(cgImage.height) / max(image.size.height, 1)
        let cropRect = CGRect(
            x: clipped.minX * scaleX,
            y: (image.size.height - clipped.maxY) * scaleY,
            width: clipped.width * scaleX,
            height: clipped.height * scaleY
        ).intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard cropRect.width > 0, cropRect.height > 0,
              let cropped = cgImage.cropping(to: cropRect.integral) else {
            return image
        }
        return NSImage(cgImage: cropped, size: clipped.size)
    }

    /// バルーン枠サイズ = サーフェス画像の実寸（無ければ descript の maxwidth/maxheight、最後に既定値）。
    static func balloonSize(for image: NSImage?, config: BalloonConfig?) -> CGSize {
        if let img = image, img.size.width > 1, img.size.height > 1 {
            return img.size
        }
        if let c = config {
            let width = c.maxWidth > 0 ? CGFloat(c.maxWidth) : fallbackBalloonSize.width
            let height = c.maxHeight > 0 ? CGFloat(c.maxHeight) : fallbackBalloonSize.height
            if width > 1, height > 1 {
                return CGSize(width: width, height: height)
            }
        }
        return fallbackBalloonSize
    }

    /// descript.txt の座標指定を、バルーン画像左上原点の矩形へ解決する。
    /// UKADOC では *1 付き座標の負値を画像の右端／下端からの相対値として扱う。
    private static func relativeCoordinate(_ value: Int, extent: CGFloat) -> CGFloat {
        let coordinate = CGFloat(value)
        return coordinate < 0 ? extent + coordinate : coordinate
    }

    /// 描画範囲の右端／下端。`0` は既定値として画像端を意味する。
    private static func boundaryCoordinate(_ value: Int, extent: CGFloat) -> CGFloat {
        value == 0 ? extent : relativeCoordinate(value, extent: extent)
    }

    /// `validrect` uses the image's top left, with negative values relative to the far edge.
    static func validTextRect(for config: BalloonConfig, size: CGSize) -> CGRect {
        let width = max(0, size.width)
        let height = max(0, size.height)
        let left = min(width, max(0, relativeCoordinate(config.validRectLeft, extent: width)))
        let top = min(height, max(0, relativeCoordinate(config.validRectTop, extent: height)))
        let right = min(width, max(left, boundaryCoordinate(config.validRectRight, extent: width)))
        let bottom = min(height, max(top, boundaryCoordinate(config.validRectBottom, extent: height)))
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// descript.txt の origin / validrect / wordwrappoint / margin を合成した文字領域。
    /// `wordwrappointright` は右寄せ時の折返し位置として使用する SSP 拡張値。
    static func textLayoutRect(
        for config: BalloonConfig?,
        size: CGSize,
        alignment: BalloonViewModel.BalloonTextAlign = .left
    ) -> CGRect {
        guard let config else {
            // 設定が無い Preview / フォールバック表示は従来の既定レイアウトを維持する。
            let originX: CGFloat = 20
            let originY: CGFloat = 10
            return CGRect(
                x: originX,
                y: originY,
                width: max(0, size.width - originX * 2),
                height: max(0, size.height - originY)
            )
        }

        let width = max(0, size.width)
        let height = max(0, size.height)
        let valid = validTextRect(for: config, size: size)
        let (validLeft, validTop, validRight, validBottom) = (valid.minX, valid.minY, valid.maxX, valid.maxY)

        let originX = min(
            validRight,
            max(validLeft, relativeCoordinate(config.originX, extent: width))
        )
        let originY = min(
            validBottom,
            max(validTop, relativeCoordinate(config.originY, extent: height))
        )

        let configuredWrapPoint: Int
        switch alignment {
        case .right where config.wordwrapPointRight != 0:
            configuredWrapPoint = config.wordwrapPointRight
        default:
            configuredWrapPoint = config.wordwrapPointX
        }
        let wrapX = configuredWrapPoint == 0
            ? validRight
            : min(
                validRight,
                max(validLeft, relativeCoordinate(configuredWrapPoint, extent: width))
            )

        let marginX = CGFloat(config.marginX)
        let marginY = CGFloat(config.marginY)
        let left = min(validRight, max(validLeft, originX + marginX))
        let top = min(validBottom, max(validTop, originY + marginY))
        let right = max(left, min(validRight, wrapX - marginX))
        let bottom = max(top, min(validBottom, validBottom - marginY))

        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// スコープごとのバルーン背景画像の種別（UKADOC: balloons=sakura / balloonk=kero / balloond=char2以降）。
    static func imageType(forScope scope: Int) -> String {
        switch scope {
        case 0: return "s"
        case 1: return "k"
        default: return "d"
        }
    }

    /// スコープ専用の画像を優先し、無ければ balloons* へフォールバックする。
    static func loadBackgroundImage(loader: BalloonImageLoader?, index: Int, scope: Int) -> NSImage? {
        background(loader: loader, index: index, scope: scope, config: nil).image
    }

    static func background(loader: BalloonImageLoader?, index: Int, scope: Int, config: BalloonConfig?)
        -> (image: NSImage?, config: BalloonConfig?) {
        let type = imageType(forScope: scope)
        guard let loader else { return (nil, config) }
        for candidate in type == "s" ? ["s"] : [type, "s"] {
            if let image = loader.loadSurface(index: index, type: candidate) {
                return (image, loader.surfaceConfig(index: index, type: candidate, base: config))
            }
        }
        return (nil, config)
    }

    var body: some View {
        let hasBalloonNumber = viewModel.balloonNumberVisible
            && (!viewModel.balloonNumberFileName.isEmpty
                || !viewModel.balloonNumberCurrent.isEmpty
                || !viewModel.balloonNumberMaximum.isEmpty)
        let onlineMarkerImage = viewModel.onlineModeActive
            ? imageLoader?.loadOnlineMarker(
                index: viewModel.onlineMarkerIndex,
                filenamePrefix: config?.onlineMarkerFilename ?? "online"
            )
            : nil
        let hasAuxiliaryText = !viewModel.balloonMarkerText.isEmpty || hasBalloonNumber
        let hasBalloonImages = !viewModel.balloonImages.isEmpty
        if !viewModel.text.isEmpty || hasAuxiliaryText || onlineMarkerImage != nil || hasBalloonImages {
            let background = Self.background(
                loader: imageLoader,
                index: viewModel.balloonID,
                scope: viewModel.scope,
                config: config
            )
            let bImage = background.image
            let size = Self.balloonSize(for: bImage, config: background.config)
            let scaledSize = Self.scaledSize(
                for: size,
                scaleX: viewModel.scaleX,
                scaleY: viewModel.scaleY
            )
            ZStack(alignment: .topLeading) {
                // Background balloon image - use current balloon ID
                if let bImage = bImage {
                    Image(nsImage: bImage)
                        .resizable()
                        .frame(width: size.width, height: size.height)
                } else {
                    // Fallback to simple background
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(NSColor.textBackgroundColor))
                        .frame(width: size.width, height: size.height)
                        .shadow(radius:3)
                }

                if let onlineMarkerImage {
                    let markerSize = onlineMarkerImage.size
                    Image(nsImage: onlineMarkerImage)
                        .resizable()
                        .frame(width: markerSize.width, height: markerSize.height)
                        .offset(
                            x: markerOffset(
                                coordinate: background.config?.onlineMarkerX ?? 16,
                                markerLength: markerSize.width,
                                containerLength: size.width
                            ),
                            y: markerOffset(
                                coordinate: background.config?.onlineMarkerY ?? 6,
                                markerLength: markerSize.height,
                                containerLength: size.height
                            )
                        )
                }

                // 背景画像は文字の下に描画する（既定値および --option=background）。
                // --option=fixed が指定されていない画像は、テキスト送り（\_l によるカーソル移動）に追従してスクロールする。
                // fixed指定時は背景として固定位置に留まる（UKADOC \_b 仕様）。
                ForEach(viewModel.balloonImages.filter { !$0.isInline && !$0.isForeground }) { balloonImage in
                    balloonImageView(balloonImage)
                }

                if !viewModel.text.isEmpty {
                    let textLayout = Self.textLayoutRect(
                        for: background.config,
                        size: size,
                        alignment: viewModel.textAlign
                    )
                    textOverlay(in: textLayout, surfaceImage: bImage, surfaceSize: size)
                }

                // 前景画像は本文とバルーン背景より前面に描画する。
                ForEach(viewModel.balloonImages.filter { !$0.isInline && $0.isForeground }) { balloonImage in
                    balloonImageView(balloonImage)
                }

                VStack(alignment: .trailing, spacing: 2) {
                    Spacer(minLength: 0)
                    if !viewModel.balloonMarkerText.isEmpty {
                        Text(viewModel.balloonMarkerText)
                            .font(.caption)
                            .foregroundColor(Color(viewModel.fontColor))
                    }
                    if hasBalloonNumber {
                        Text(balloonNumberText)
                            .font(.caption)
                            .foregroundColor(Color(viewModel.fontColor))
                    }
                }
                .frame(width: size.width - 12, height: size.height - 12, alignment: .bottomTrailing)
            }
            .frame(width: size.width, height: size.height)
            .scaleEffect(
                x: viewModel.scaleX.isFinite ? viewModel.scaleX : 1,
                y: viewModel.scaleY.isFinite ? viewModel.scaleY : 1,
                anchor: .center
            )
            .frame(width: scaledSize.width, height: scaledSize.height, alignment: .center)
            .coordinateSpace(name: "balloon")
            .contentShape(Rectangle())
            .onTapGesture { onClick?() }
        } else {
            // 画像単独の \_b も有効な表示内容なので、画像がある場合は表示する。
            EmptyView()
        }
    }

    /// \_b 画像を、必要なら clipping 用のビューポートに入れて表示する。
    @ViewBuilder
    private func balloonImageView(_ balloonImage: BalloonViewModel.BalloonImage) -> some View {
        if let nsImage = balloonImage.image {
            let scrollX = balloonImage.isFixed ? 0 : viewModel.cursorX
            let scrollY = balloonImage.isFixed ? 0 : viewModel.cursorY
            let layout = Self.balloonImageLayout(for: nsImage.size, clipping: balloonImage.clipping)

            ZStack(alignment: .topLeading) {
                Image(nsImage: nsImage)
                    .resizable()
                    .frame(width: nsImage.size.width, height: nsImage.size.height)
                    .offset(x: layout.imageOffset.width, y: layout.imageOffset.height)
            }
            .frame(width: layout.displaySize.width, height: layout.displaySize.height, alignment: .topLeading)
            .clipped()
            .offset(x: balloonImage.x + scrollX, y: balloonImage.y + scrollY)
        }
    }

    /// Balloon coordinates may be negative, in which case they are measured
    /// from the right/bottom edge of the balloon image (UKADOC descript.txt).
    private func markerOffset(coordinate: Int, markerLength: CGFloat, containerLength: CGFloat) -> CGFloat {
        let value = CGFloat(coordinate)
        return value < 0 ? containerLength + value - markerLength : value
    }

    private var balloonNumberText: String {
        let file = viewModel.balloonNumberFileName
        let current = viewModel.balloonNumberCurrent
        let maximum = viewModel.balloonNumberMaximum
        var body = ""
        if !current.isEmpty || !maximum.isEmpty {
            body = current
            if !maximum.isEmpty { body += "/\(maximum)" }
        }
        if !file.isEmpty && !body.isEmpty { return "\(file)  \(body)" }
        return file.isEmpty ? body : file
    }

    /// Convert BalloonTextAlign to a line container alignment.
    private func lineFrameAlignment(
        for align: BalloonViewModel.BalloonTextAlign,
        valign: BalloonViewModel.BalloonTextVAlign
    ) -> Alignment {
        let horizontal: HorizontalAlignment
        switch align {
        case .left:
            horizontal = .leading
        case .center:
            horizontal = .center
        case .right:
            horizontal = .trailing
        }
        let vertical: VerticalAlignment
        switch valign {
        case .top:
            vertical = .top
        case .center:
            vertical = .center
        case .bottom:
            vertical = .bottom
        }
        return Alignment(horizontal: horizontal, vertical: vertical)
    }

    private func font(for style: BalloonViewModel.TextStyle) -> Font {
        viewModel.textMetrics.face(for: style).display
    }

    /// 1行分のテキストを、アンカー範囲 / 非アンカーセグメントに分けて描画する。
    /// アンカーセグメントはアンカー色で描画し、クリック時に所属アンカーを通知する。
    /// 装飾は `anchorstyle`（選択中）→ `anchorvisited*`（訪問済み）→ `anchornotselect*`（非選択）の順で決まる。
    @ViewBuilder
    private func segmentText(_ segment: String, for vm: BalloonViewModel, textRange: NSRange, isAnchor: Bool, anchorIndex: Int?, surfaceImage: NSImage?, surfaceSize: CGSize) -> some View {
        if isAnchor, let anchorIndex, vm.anchors.indices.contains(anchorIndex) {
            let anchor = vm.anchors[anchorIndex]
            let decoration = vm.decoration(forAnchorAt: anchorIndex)
            // Nonactivating panels need a control that accepts the first
            // mouse-down. A bare tap gesture can consume this click as focus.
            Button {
                if vm.anchors.indices.contains(anchorIndex), vm.anchors[anchorIndex] == anchor {
                    onAnchorClick?(anchor)
                }
            } label: {
                decoratedAnchorText(segment, for: vm, textRange: textRange, decoration: decoration, surfaceImage: surfaceImage, surfaceSize: surfaceSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                // A view may outlive the menu it was built for. Never look up
                // a replacement choice by the previous menu's index.
                guard vm.anchors.indices.contains(anchorIndex), vm.anchors[anchorIndex] == anchor else { return }
                if hovering {
                    vm.activeAnchorIndex = anchorIndex
                } else if vm.activeAnchorIndex == anchorIndex {
                    vm.activeAnchorIndex = nil
                }
                onAnchorHover?(anchor, hovering)
            }
        } else {
            styledTextWithInlineImages(segment, for: vm, textRange: textRange)
        }
    }

    /// アンカー1セグメントに UKADOC の装飾（none / underline / square / square+underline）を適用する。
    /// - underline: ペン色の下線
    /// - square: ブラシ色の背景＋ペン色の矩形枠
    @ViewBuilder
    private func decoratedAnchorText(_ segment: String, for vm: BalloonViewModel, textRange: NSRange, decoration: AnchorDecoration, surfaceImage: NSImage?, surfaceSize: CGSize) -> some View {
        let base = styledTextWithInlineImages(segment, for: vm, textRange: textRange, color: decoration.fontColor)
        switch decoration.style {
        case .none:
            base
        case .underline:
            underlineView(base, penColor: decoration.penColor)
        case .square:
            squareView(base, decoration: decoration, surfaceImage: surfaceImage, surfaceSize: surfaceSize)
        case .squareUnderline:
            underlineView(squareView(base, decoration: decoration, surfaceImage: surfaceImage, surfaceSize: surfaceSize), penColor: decoration.penColor)
        }
    }

    /// 下線付きテキストビュー（pen = 下線色）。`underline(color:)` は macOS 13.0+ のため、それ以前は装飾なしにフォールバックする。
    @ViewBuilder
    private func underlineView(_ content: some View, penColor: NSColor) -> some View {
        if #available(macOS 13.0, *) {
            content.underline(true, color: Color(penColor))
        } else {
            content
        }
    }

    /// 矩形枠（square）付きテキストビュー。brush = 背景色、pen = 枠線色。
    @ViewBuilder
    private func squareView(_ content: some View, decoration: AnchorDecoration, surfaceImage: NSImage?, surfaceSize: CGSize) -> some View {
        content
            .padding(.horizontal, 2)
            .background(GeometryReader { proxy in
                if decoration.rasterOperation == .none {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(decoration.brushColor))
                } else if let patch = AnchorRasterImageRenderer.renderPatch(
                    background: surfaceImage,
                    fallbackColor: NSColor.textBackgroundColor,
                    surfaceSize: surfaceSize,
                    rect: proxy.frame(in: .named("balloon")),
                    operation: decoration.rasterOperation,
                    brushColor: decoration.brushColor
                ) {
                    Image(nsImage: patch)
                        .resizable()
                        .interpolation(.none)
                } else {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(decoration.brushColor))
                }
            })
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color(decoration.penColor), lineWidth: 1)
            )
    }

    /// 行 index の上端に適用する垂直送り（正の拡大はパディング、負の縮小はオフセットで表現）。
    private func lineTopOffset(for vm: BalloonViewModel, lineIndex: Int, lineHeight: CGFloat) -> (topPadding: CGFloat, yOffset: CGFloat) {
        let advance = vm.leadingAdvance(forLineIndex: lineIndex)
        let delta = (advance - 1) * lineHeight
        return (max(0, delta), min(0, delta))
    }

    /// バルーン本文全体を、行ごとのテキスト＋可変改行送り＋アンカー範囲を反映して構成する。
    @ViewBuilder
    private func balloonTextContent(for vm: BalloonViewModel, surfaceImage: NSImage?, surfaceSize: CGSize,
                                    run: BalloonViewModel.TextRun?, width: CGFloat?) -> some View {
        let text = run.map { (vm.text as NSString).substring(with: $0.range) } ?? vm.text
        let lines = text.components(separatedBy: "\n")
        let lineStarts = lineStartOffsets(for: lines, startingAt: run?.range.location ?? 0)
        let defaultLineHeight = vm.textLineHeight
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { lineIndex, line in
                let globalLine = (run?.firstLine ?? 0) + lineIndex
                let lineStart = lineStarts[lineIndex]
                let lineHeight = vm.textLineHeight(at: lineStart, defaultHeight: defaultLineHeight)
                let spacing = lineIndex == 0 && run != nil ? (topPadding: CGFloat(0), yOffset: CGFloat(0))
                    : lineTopOffset(for: vm, lineIndex: globalLine, lineHeight: lineHeight)
                let x = lineIndex == 0 ? (run?.origin.x ?? 0) : 0
                HStack(alignment: .top, spacing: 0) {
                    if line.isEmpty {
                        // 空行（末尾改行など）でも行高を確保する。
                        Text(" ").font(font(for: vm.textStyle(at: lineStart)))
                    } else {
                        let range = NSRange(location: lineStart, length: line.utf16.count)
                        let segments = vm.anchorSegments(in: range)
                        ForEach(Array(segments.enumerated()), id: \.offset) { segmentIndex, seg in
                            let segmentStart = lineStart + segments.prefix(segmentIndex).reduce(0) {
                                $0 + ($1.text as NSString).length
                            }
                            let textRange = NSRange(
                                location: segmentStart,
                                length: (seg.text as NSString).length
                            )
                            segmentText(
                                seg.text,
                                for: vm,
                                textRange: textRange,
                                isAnchor: seg.isAnchor,
                                anchorIndex: seg.anchorIndex,
                                surfaceImage: surfaceImage,
                                surfaceSize: surfaceSize
                            )
                        }
                    }
                }
                .frame(
                    maxWidth: .infinity,
                    minHeight: lineHeight,
                    alignment: lineFrameAlignment(
                        for: vm.lineAlignment(forLineIndex: globalLine),
                        valign: vm.lineVAlignment(forLineIndex: globalLine)
                    )
                )
                .frame(width: width.map { max(0, $0 - max(0, x)) }, alignment: .topLeading)
                .padding(.top, spacing.topPadding)
                .offset(x: x, y: spacing.yOffset)
            }
        }
    }

    private func lineStartOffsets(for lines: [String], startingAt start: Int) -> [Int] {
        var offset = start
        return lines.map { line in
            defer { offset += (line as NSString).length + 1 }
            return offset
        }
    }

    /// Compose one Text per anchor segment to keep wrapping across style changes.
    private func styledTextWithInlineImages(_ segment: String, for vm: BalloonViewModel, textRange: NSRange, color: NSColor? = nil) -> Text {
        let source = segment as NSString
        let end = NSMaxRange(textRange)
        let images = vm.balloonImages
            .filter { image in
                guard image.isInline,
                      let offset = image.inlineTextOffset,
                      image.image != nil else { return false }
                return offset >= textRange.location && offset < end
            }
            .sorted { ($0.inlineTextOffset ?? 0) < ($1.inlineTextOffset ?? 0) }

        func text(from start: Int, to end: Int) -> Text? {
            vm.styledTextRanges(in: NSRange(location: start, length: end - start)).reduce(nil) { combined, run in
                let localRange = NSRange(location: run.range.location - textRange.location, length: run.range.length)
                let contents = source.substring(with: localRange)
                    .replacingOccurrences(of: BalloonViewModel.inlineImagePlaceholder, with: "")
                guard !contents.isEmpty else { return combined }
                let fragment = styledTextPart(contents, style: run.style, color: color ?? run.style.color)
                return combined.map { Text("\($0)\(fragment)") } ?? fragment
            }
        }

        guard !images.isEmpty else { return text(from: textRange.location, to: end) ?? Text(verbatim: "") }
        var result = Text(verbatim: "")
        var cursor = textRange.location
        for balloonImage in images {
            guard let offset = balloonImage.inlineTextOffset,
                  offset >= cursor,
                  let originalImage = balloonImage.image else { continue }
            let nsImage = Self.clippedBalloonImage(originalImage, clipping: balloonImage.clipping) ?? originalImage
            if let prefix = text(from: cursor, to: offset) { result = Text("\(result)\(prefix)") }
            let style = vm.textStyle(at: offset)
            let imageText = Text(Image(nsImage: nsImage)).font(font(for: style)).baselineOffset(style.baselineOffset)
            result = Text("\(result)\(imageText)")
            cursor = offset + 1
        }

        if let suffix = text(from: cursor, to: end) { result = Text("\(result)\(suffix)") }
        return result
    }

    private func styledTextPart(_ text: String, style: BalloonViewModel.TextStyle, color: NSColor) -> Text {
        var result = Text(verbatim: text)
            .font(font(for: style))
            .foregroundColor(Color(color))
            .underline(style.underline)
            .strikethrough(style.strike)
            .baselineOffset(style.baselineOffset)
        if style.italic { result = result.italic() }
        if #available(macOS 15.0, *), style.castsShadow {
            result = result.customAttribute(TextShadow(style: style.shadow, color: Color(style.shadowColor),
                                                       width: max(1, style.outlineWidth)))
        }
        return result
    }

    /// 文字色＋装飾（影／縁取り）を適用したテキストビューを返す。
    /// - `.offset`: ドロップシャドウ（右下 1px）
    /// - `.outline`: 8方向のオフセット影による縁取り（単純なブラーではなく実際のアウトライン）
    @ViewBuilder
    private func decoratedText(for vm: BalloonViewModel, surfaceImage: NSImage?, surfaceSize: CGSize,
                               run: BalloonViewModel.TextRun? = nil, width: CGFloat? = nil, hasShadow: Bool) -> some View {
        let base = balloonTextContent(for: vm, surfaceImage: surfaceImage, surfaceSize: surfaceSize, run: run, width: width)
        if #available(macOS 15.0, *) {
            if hasShadow {
                base.textRenderer(ShadowRenderer())
            } else {
                base
            }
        } else {
            switch vm.shadowStyle {
            case .none:
                base
            case .offset:
                base.shadow(color: Color(vm.shadowColor), radius: 1, x: 1, y: -1)
            case .outline:
                let w = max(1, vm.outlineWidth)
                let c = Color(vm.shadowColor)
                base
                    .shadow(color: c, radius: 0, x:  w, y: 0)
                    .shadow(color: c, radius: 0, x: -w, y: 0)
                    .shadow(color: c, radius: 0, x: 0, y:  w)
                    .shadow(color: c, radius: 0, x: 0, y: -w)
                    .shadow(color: c, radius: 0, x:  w, y:  w)
                    .shadow(color: c, radius: 0, x: -w, y: -w)
                    .shadow(color: c, radius: 0, x:  w, y: -w)
                    .shadow(color: c, radius: 0, x: -w, y:  w)
            }
        }
    }

    private func textOverlay(in rect: CGRect, surfaceImage: NSImage?, surfaceSize: CGSize) -> some View {
        let runs = viewModel.positionedTextRuns()
        let hasShadow = viewModel.hasTextShadow
        return ZStack(alignment: .topLeading) {
            if runs.isEmpty {
                flowingTextViewport(width: rect.width, surfaceImage: surfaceImage, surfaceSize: surfaceSize, hasShadow: hasShadow)
            } else {
                ForEach(runs, id: \.range.location) { run in
                    decoratedText(for: viewModel, surfaceImage: surfaceImage, surfaceSize: surfaceSize,
                                  run: run, width: rect.width, hasShadow: hasShadow)
                        .lineLimit(viewModel.wordWrapEnabled ? nil : 1)
                        .offset(y: run.origin.y)
                }
            }
        }
        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
        .padding(.top, rect.minY + viewModel.balloonOffsetY)
        .padding(.leading, rect.minX + viewModel.balloonOffsetX)
    }

    private func flowingTextViewport(width: CGFloat, surfaceImage: NSImage?, surfaceSize: CGSize, hasShadow: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                let text = decoratedText(for: viewModel, surfaceImage: surfaceImage, surfaceSize: surfaceSize, hasShadow: hasShadow)
                VStack(alignment: .leading, spacing: 0) {
                    if viewModel.wordWrapEnabled {
                        text.lineLimit(nil)
                    } else {
                        text.lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(width: width, alignment: .topLeading)
                            .clipped()
                    }
                    Color.clear.frame(height: 1).accessibilityHidden(true).id("dialogue-end")
                }
            }
            .onAppear {
                if viewModel.autoscrollEnabled { proxy.scrollTo("dialogue-end", anchor: .bottom) }
            }
            .onChange(of: viewModel.text) { _ in
                if viewModel.autoscrollEnabled { proxy.scrollTo("dialogue-end", anchor: .bottom) }
            }
            .onChange(of: viewModel.autoscrollEnabled) { enabled in
                if enabled { proxy.scrollTo("dialogue-end", anchor: .bottom) }
            }
        }
    }
}

@available(macOS 15.0, *)
private struct TextShadow: TextAttribute {
    let style: BalloonViewModel.BalloonShadowStyle
    let color: Color
    let width: CGFloat
}

@available(macOS 15.0, *)
private struct ShadowRenderer: TextRenderer {
    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let shadow = run[TextShadow.self] else { continue }
                if shadow.style == .offset {
                    drawShadow(run, color: shadow.color, radius: 1, x: 1, y: -1, in: context)
                } else {
                    let w = shadow.width
                    for x in [-w, 0, w] {
                        for y in [-w, 0, w] where x != 0 || y != 0 {
                            drawShadow(run, color: shadow.color, radius: 0, x: x, y: y, in: context)
                        }
                    }
                }
            }
        }
        for line in layout { context.draw(line) }
    }

    private func drawShadow(_ run: Text.Layout.Run, color: Color, radius: CGFloat,
                            x: CGFloat, y: CGFloat, in context: GraphicsContext) {
        var layer = context
        layer.addFilter(.shadow(color: color, radius: radius, x: x, y: y, options: .shadowOnly))
        layer.draw(run)
    }
}

#if DEBUG
struct BalloonView_Previews: PreviewProvider {
    static var previews: some View {
        let vmWithText = BalloonViewModel()
        vmWithText.text = "こんにちは、世界！\nThis is a sample balloon message."

        let vmEmpty = BalloonViewModel()

        return VStack {
            BalloonView(viewModel: vmWithText)
                .frame(width: 300)
            BalloonView(viewModel: vmEmpty)
        }
        .padding()
    }
}
#endif
