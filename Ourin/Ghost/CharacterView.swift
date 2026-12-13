import SwiftUI
import AppKit

// MARK: - Overlay View

/// View for rendering a single surface overlay
struct OverlayView: View {
    let overlay: SurfaceOverlay

    var body: some View {
        if overlay.image.isValid {
            Image(nsImage: overlay.image)
                .resizable()
                .frame(width: overlay.image.size.width, height: overlay.image.size.height)
                .opacity(overlay.alpha)
        } else {
            EmptyView()
        }
    }
}

// MARK: - Dressup Part View

/// View for rendering a dressup part
struct DressupPartView: View {
    let part: DressupPart

    var body: some View {
        if part.isEnabled {
            Image(nsImage: part.image)
                .resizable()
                .frame(width: part.frame.width, height: part.frame.height)
                .position(x: part.frame.midX, y: part.frame.midY)
        } else {
            EmptyView()
        }
    }
}

// MARK: - Character View

/// A view that displays the character's shell image.
struct CharacterView: View {
    /// GhostManager が作るキャラクター窓の初期キャンバス。
    /// ベースサーフェスが未ロードの間もこのサイズを保持し、NSHostingView が
    /// 空ビューの intrinsic size (0×0) へ縮まって座標を変えるのを防ぐ。
    private static let fallbackCanvasSize = CGSize(width: 300, height: 400)

    /// The ViewModel that provides the character image.
    @ObservedObject var viewModel: CharacterViewModel
    @StateObject private var compositionCache = SurfaceCompositionCache(prefixByteLimit: 8 * 1024 * 1024)
    /// Scope ID used by drag-and-drop SHIORI references.
    var scopeID: Int = 0
    /// Optional callback for handling drag and drop events
    var onDragDropEvent: ((ShioriEvent) -> Void)?

    var body: some View {
        let sourceOverlays = SurfaceOverlay.sortedForDisplay(viewModel.overlays)
        let targetedEffects = viewModel.activeEffects.filter { $0.surfaceID != nil }
        let baseEffects = viewModel.activeEffects.filter { $0.surfaceID == nil }
        // A character window must never render an overlay without its base
        // surface.  During startup/surface changes SERIKO can enqueue an
        // overlay before the asynchronous base image load completes; letting
        // the compositor run with `base == nil` produces detached eyes/face
        // fragments in an otherwise empty window.
        //
        // Unsupported visual effects also fall back to the original base so
        // an effect failure cannot accidentally turn a complete character
        // into an overlay-only render.
        let processedBase = viewModel.image.map { image in
            baseEffects.isEmpty
                ? image
                : (SurfaceVisualEffectRenderer.applying(image: image, effects: baseEffects, filters: []) ?? image)
        }
        let overlays = sourceOverlays.map { overlay in
            let effects = targetedEffects.filter { $0.surfaceID == overlay.surfaceID }
            guard !effects.isEmpty,
                  let image = SurfaceVisualEffectRenderer.applying(image: overlay.image, effects: effects, filters: []) else {
                return overlay
            }
            var transformed = overlay
            transformed.image = image
            return transformed
        }
        let backgroundOverlays = overlays.filter { $0.zOrder < 0 }
        let foregroundOverlays = overlays.filter { $0.zOrder >= 0 }
        let filteredSurface: NSImage? = {
            guard !viewModel.activeFilters.isEmpty else { return nil }
            guard let composited = compositionCache.composite(base: processedBase, overlays: overlays) else { return nil }
            return SurfaceVisualEffectRenderer.applying(image: composited, effects: [], filters: viewModel.activeFilters)
        }()
        let needsBitmapComposition = overlays.contains { $0.blendMode != .normal }
            || !baseEffects.isEmpty
            || !targetedEffects.isEmpty
            || !viewModel.activeFilters.isEmpty
        let canvasSize = processedBase?.size ?? viewModel.lastSurfaceSize ?? Self.fallbackCanvasSize
        ZStack(alignment: .topLeading) {
            // 画像未ロード時もレイアウトだけは維持する。Color.clear なので、
            // SERIKO のオーバーレイや顔パーツが単独で描画されることはない。
            // サーフェスがあればキャンバスはその大きさ（SSP 同様、キャラ窓＝サーフェス）。
            // 固定 300×400 のままだと小さい絵が窓の左上に描かれ、デスクトップ下端から浮く上に、
            // バルーンの「シェル上端」や既定配置の「左隣」が実際の絵とずれる。
            // 一時的な非表示中は直前のサイズを保持し、窓の原点が動くのを防ぐ。
            Color.clear
                .frame(width: canvasSize.width, height: canvasSize.height)

            // Keep the entire character layer absent until a real base
            // surface exists.  In particular, do not allow SERIKO overlays,
            // dress-up parts, or text animations to become visible alone.
            if let baseImage = processedBase {
                if needsBitmapComposition,
                   let rendered = filteredSurface ?? compositionCache.composite(base: baseImage, overlays: overlays) {
                    Image(nsImage: rendered)
                        .resizable()
                        .frame(width: rendered.size.width, height: rendered.size.height)
                } else {
                    // `background` SERIKO animations are rendered behind the base surface.
                    ForEach(backgroundOverlays) { overlay in
                        OverlayView(overlay: overlay)
                            .offset(x: overlay.offset.x, y: overlay.offset.y)
                    }

                    // Base surface
                    Image(nsImage: baseImage)
                        .resizable()
                        .frame(width: baseImage.size.width, height: baseImage.size.height)

                    // Foreground overlay layers sorted by z-order then insertion for deterministic stacking.
                    ForEach(foregroundOverlays) { overlay in
                        OverlayView(overlay: overlay)
                            .offset(x: overlay.offset.x, y: overlay.offset.y)
                    }
                }

                // 「出してすぐ消える」SERIKO 上書きアニメーションの合成レイヤー。
                // 画素の更新は CALayer へ直接行い、このビューの再評価を伴わない。
                if let stampLayer = viewModel.stampLayer {
                    SerikoStampLayerView(stampLayer: stampLayer)
                        .frame(width: CGFloat(stampLayer.width), height: CGFloat(stampLayer.height))
                        .allowsHitTesting(false)
                }

                // Dressup parts (sorted by Z-order)
                ForEach(viewModel.dressupParts.sorted { $0.zOrder < $1.zOrder }) { part in
                    DressupPartView(part: part)
                }

                // Text animations from \![anim,add,text,...]
                ForEach(Array(viewModel.textAnimations.enumerated()), id: \.offset) { _, anim in
                    Text(anim.text)
                        .font(.custom(anim.fontName, size: CGFloat(anim.fontSize)))
                        .foregroundColor(Color(
                            red: Double(anim.r) / 255.0,
                            green: Double(anim.g) / 255.0,
                            blue: Double(anim.b) / 255.0
                        ))
                        .frame(width: CGFloat(anim.width), height: CGFloat(anim.height), alignment: .leading)
                        .position(x: CGFloat(anim.x), y: CGFloat(anim.y))
                }

                // Drag and drop overlay
                if let onEvent = onDragDropEvent {
                    DragDropView(scopeID: scopeID, onEvent: onEvent)
                }
            }
        }
        // SERIKO move はベースサーフェスだけでなく、その時点の描画全体を
        // 同じキャンバス上で移動させる。scaleEffect の内側に置くことで、
        // シェル倍率も座標へ適用する。
        .offset(x: viewModel.serikoMoveOffset.x, y: viewModel.serikoMoveOffset.y)
        .scaleEffect(x: viewModel.scaleX, y: viewModel.scaleY)
        .opacity(viewModel.alpha)
        .allowsHitTesting(!viewModel.repaintLocked)
        .contentShape(Rectangle())
    }
}

// MARK: - Pixel Hit Testing

/// AppKit coordinates are already logical pixels. A point spans two backing
/// pixels on a 2x screen, so no extra backingScaleFactor is needed.
enum CharacterWindowSnap {
    static func origin(for frame: CGRect, workArea: CGRect?, characters: [CGRect],
                       settings: AdvancedSettings) -> CGPoint {
        var dx: CGFloat?
        var dy: CGFloat?
        func consider(_ delta: CGFloat, within limit: Int, best: inout CGFloat?) {
            guard limit > 0, abs(delta) <= CGFloat(limit), abs(delta) < abs(best ?? .infinity) else { return }
            best = delta
        }
        if let area = workArea {
            consider(area.minX - frame.minX, within: settings.desktop, best: &dx)
            consider(area.maxX - frame.maxX, within: settings.desktop, best: &dx)
            consider(area.minY - frame.minY, within: settings.desktop, best: &dy)
            consider(area.maxY - frame.maxY, within: settings.desktop, best: &dy)
        }
        for other in characters where !other.isEmpty {
            if frame.minY < other.maxY && frame.maxY > other.minY {
                consider(other.minX - frame.maxX, within: settings.character, best: &dx)
                consider(other.maxX - frame.minX, within: settings.character, best: &dx)
            }
            if frame.minX < other.maxX && frame.maxX > other.minX {
                consider(other.minY - frame.maxY, within: settings.character, best: &dy)
                consider(other.maxY - frame.minY, within: settings.character, best: &dy)
            }
        }
        return CGPoint(x: frame.minX + (dx ?? 0), y: frame.minY + (dy ?? 0))
    }
}

/// NSHostingView that only accepts mouse hits on visible character pixels.
///
/// The ghost window itself is rectangular, but surface images are not. Filtering hitTest
/// here keeps transparent surface areas from behaving like clickable/drag targets.
final class CharacterHitTestingHostingView: NSHostingView<CharacterView> {
    private weak var characterViewModel: CharacterViewModel?
    private let alphaThreshold = 0.01
    private var dragAnchor: NSPoint?
    private var dragSettings = AdvancedSettings()

    @MainActor @preconcurrency required init(rootView: CharacterView) {
        self.characterViewModel = rootView.viewModel
        super.init(rootView: rootView)
    }

    convenience init(rootView: CharacterView, viewModel: CharacterViewModel) {
        self.init(rootView: rootView)
        self.characterViewModel = viewModel
    }

    @MainActor @preconcurrency required dynamic init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hitView = super.hitTest(point) else { return nil }
        guard let viewModel = characterViewModel else { return hitView }
        guard !viewModel.repaintLocked, viewModel.alpha > alphaThreshold else { return nil }
        // 描画側がベース未ロード中の overlay / 着せ替えを隠している間は、
        // クリック判定も同じく無効にする。これを省くと見えない顔パーツへ
        // OnMouse 系イベントが発火してしまう。
        guard let baseImage = viewModel.image, baseImage.isValid else { return nil }

        // NSView.hitTest の point は superview（窓のフレームビュー、非 flipped）の座標系。
        // 自身の座標へ変換してから判定する。変換を省くと上下が反転し、窓より小さいサーフェス
        // （相方など）は見えている部分を掴んでも透明扱いになってドラッグできなかった。
        let pointInSelf = superview.map { convert(point, from: $0) } ?? point
        let localPoint = characterPoint(from: pointInSelf, viewModel: viewModel)
        guard isVisibleCharacterPixel(at: localPoint, baseImage: baseImage, viewModel: viewModel) else { return nil }
        return hitView
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown else {
            super.mouseDown(with: event)
            return
        }
        dragAnchor = event.locationInWindow
        dragSettings = .load()
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        dragAnchor = nil
        super.mouseUp(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard event.type == .leftMouseDragged else {
            super.mouseDragged(with: event)
            return
        }
        guard let window, window.isMovable else { return }
        guard dragSettings.desktop > 0 || dragSettings.character > 0 else {
            window.performDrag(with: event)
            return
        }
        let pointer = window.convertPoint(toScreen: event.locationInWindow)
        // Always use the grab point, never the last snapped frame. Otherwise
        // small successive mouse movements cannot escape an edge.
        if dragAnchor == nil { dragAnchor = event.locationInWindow }
        guard let anchor = dragAnchor else { return }
        let proposed = CGRect(origin: CGPoint(x: pointer.x - anchor.x, y: pointer.y - anchor.y),
                              size: window.frame.size)
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? window.screen
        let others = NSApp.windows.compactMap { candidate -> CGRect? in
            guard candidate !== window, candidate.isVisible, candidate.isOnActiveSpace,
                  !candidate.isMiniaturized, candidate.alphaValue > 0,
                  candidate.identifier?.rawValue.hasPrefix("GhostCharacterWindow_") == true else { return nil }
            return candidate.frame
        }
        window.setFrameOrigin(CharacterWindowSnap.origin(for: proposed, workArea: screen?.visibleFrame,
                                                         characters: others, settings: dragSettings))
    }

    override func rightMouseUp(with event: NSEvent) {
        showRightClickMenu(for: event)
        super.rightMouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // コンテキストメニューは返さない（rightMouseUp 側で1回だけトリガーする）
        return nil
    }

    private func characterPoint(from point: NSPoint, viewModel: CharacterViewModel) -> CGPoint {
        let topLeftPoint = CGPoint(
            x: point.x,
            y: isFlipped ? point.y : bounds.height - point.y
        )

        let scaleX = CGFloat(viewModel.scaleX)
        let scaleY = CGFloat(viewModel.scaleY)
        guard abs(scaleX) > .ulpOfOne, abs(scaleY) > .ulpOfOne else {
            return CGPoint(
                x: topLeftPoint.x - viewModel.serikoMoveOffset.x,
                y: topLeftPoint.y - viewModel.serikoMoveOffset.y
            )
        }

        // move は scaleEffect の内側にあるため、画面上では移動量も倍率の
        // 影響を受ける。ピクセル判定前にその分を戻してから逆倍率を適用する。
        let movedPoint = CGPoint(
            x: topLeftPoint.x - viewModel.serikoMoveOffset.x * scaleX,
            y: topLeftPoint.y - viewModel.serikoMoveOffset.y * scaleY
        )
        let center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
        return CGPoint(
            x: ((movedPoint.x - center.x) / scaleX) + center.x,
            y: ((movedPoint.y - center.y) / scaleY) + center.y
        )
    }

    private func isVisibleCharacterPixel(at point: CGPoint, baseImage: NSImage, viewModel: CharacterViewModel) -> Bool {
        let canvas = CGSize(width: bounds.width, height: bounds.height)
        guard canvas.width > 0, canvas.height > 0 else { return false }

        let destination = CGRect(origin: .zero, size: baseImage.size)
        if image(baseImage, isVisibleAt: point, destination: destination, alpha: 1.0) {
            return true
        }

        if viewModel.stampLayer?.isVisible(at: point) == true {
            return true
        }

        for overlay in SurfaceOverlay.sortedForDisplay(viewModel.overlays).reversed() {
            let destination = CGRect(origin: overlay.offset, size: overlay.image.size)
            if image(overlay.image, isVisibleAt: point, destination: destination, alpha: overlay.alpha) {
                return true
            }
        }

        for part in viewModel.dressupParts.sorted(by: { $0.zOrder > $1.zOrder }) where part.isEnabled {
            if image(part.image, isVisibleAt: point, destination: part.frame, alpha: 1.0) {
                return true
            }
        }

        for textAnimation in viewModel.textAnimations {
            let textFrame = CGRect(
                x: CGFloat(textAnimation.x) - CGFloat(textAnimation.width) / 2,
                y: CGFloat(textAnimation.y) - CGFloat(textAnimation.height) / 2,
                width: CGFloat(textAnimation.width),
                height: CGFloat(textAnimation.height)
            )
            if textFrame.contains(point) {
                return true
            }
        }

        return false
    }

    private func showRightClickMenu(for event: NSEvent) {
        let locationInWindow = event.locationInWindow
        let screenPoint = window?.convertPoint(toScreen: locationInWindow) ?? NSEvent.mouseLocation
        InputMonitor.shared.showRightClickMenu(from: window, at: screenPoint)
    }

    private func image(_ image: NSImage, isVisibleAt point: CGPoint, destination: CGRect, alpha: Double) -> Bool {
        guard image.isValid, alpha > alphaThreshold, destination.width > 0, destination.height > 0 else {
            return false
        }
        guard destination.contains(point) else { return false }

        let testRect = NSRect(x: point.x, y: point.y, width: 1, height: 1)
        return image.hitTest(
            testRect,
            withDestinationRect: destination,
            context: nil,
            hints: nil,
            flipped: true
        )
    }
}

#if DEBUG
struct CharacterView_Previews: PreviewProvider {
    static var previews: some View {
        let vm = CharacterViewModel()
        // To preview, you would need to load a sample image.
        // For example, from the app's asset catalog or a file path.
        // vm.image = NSImage(named: "someSampleImage")

        return CharacterView(viewModel: vm)
            .frame(width: 200, height: 300)
            .background(Color.gray.opacity(0.3))
    }
}
#endif
