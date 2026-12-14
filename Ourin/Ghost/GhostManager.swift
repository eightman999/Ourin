import SwiftUI
import AppKit
import CoreImage
import Combine
import UserNotifications
import AVFoundation

// MARK: - ViewModels

/// ViewModel for the character view.
class CharacterViewModel: ObservableObject {
    // A SERIKO base replaces the visible pixels and collisions, while the
    // script's surface still owns the executor, intervals and definitions.
    struct BaseFrame {
        let animationID: Int
        let surfaceID: Int
        let image: NSImage
        let collisions: [CollisionRegion]
    }
    @Published private var surfaceImage: NSImage?
    @Published private var baseFrames: [BaseFrame] = []
    var baseFrame: BaseFrame? { baseFrames.last }
    var image: NSImage? {
        get { baseFrame?.image ?? surfaceImage }
        set {
            if !baseFrames.isEmpty { baseFrames.removeAll() }
            surfaceImage = newValue
            if let newValue { lastSurfaceSize = newValue.size }
        }
    }

    func setBaseFrame(_ frame: BaseFrame?, for animationID: Int) {
        guard frame != nil || baseFrames.contains(where: { $0.animationID == animationID }) else { return }
        var frames = baseFrames.filter { $0.animationID != animationID }
        if let frame { frames.append(frame) }
        baseFrames = frames
        if let image { lastSurfaceSize = image.size }
    }

    func resetBaseFrames() {
        guard !baseFrames.isEmpty else { return }
        baseFrames.removeAll()
        if let surfaceImage { lastSurfaceSize = surfaceImage.size }
    }
    private(set) var lastSurfaceSize: CGSize?
    @Published var currentSurfaceID: Int = 0

    // Visual effects state (persists until ghost terminates)
    @Published var scaleX: Double = 1.0
    @Published var scaleY: Double = 1.0
    @Published var alpha: Double = 1.0  // 0.0 to 1.0

    /// SakuraScript の scaling はユーザー倍率とは別に SERIKO 倍率を持つ。
    /// GhostManager が積算結果を scaleX/scaleY へ反映する。
    var userScaleX: Double = 1.0
    var userScaleY: Double = 1.0

    // Position and alignment state
    @Published var position: CGPoint?  // nil = free movement, set = locked position
    @Published var alignment: DesktopAlignment = .free

    // Rendering control
    @Published var repaintLocked: Bool = false
    @Published var manualRepaintLock: Bool = false
    
    // Balloon state
    @Published var currentBalloonID: Int = 0  // Current balloon style ID
    
    // Surface compositing - overlay surfaces
    @Published var overlays: [SurfaceOverlay] = []

    /// 「出してすぐ消える」SERIKO 上書きアニメーションをまとめて描くレイヤー。
    /// 中身の更新は SwiftUI を通さないので、差し替え時にだけ通知が飛ぶ。
    @Published var stampLayer: SerikoStampLayer?

    /// SERIKO move が一時的に適用する、キャラクター描画全体の相対位置。
    /// アニメーション終了またはサーフェス切替で原点へ戻る。
    @Published var serikoMoveOffset: CGPoint = .zero
    
    // Effects and filters
    @Published var activeEffects: [EffectConfig] = []
    @Published var activeFilters: [FilterConfig] = []
    
    // Dressup bindings
    var dressupBindings: [String: [String: String]] = [:] // category -> part -> value
    var displayedStaticBindAnimations: Set<Int> = []
    var nestedBindCaches: [Int: SurfaceCompositionCache] = [:]

    // Dressup parts
    @Published var dressupParts: [DressupPart] = []

    // Text animations
    @Published var textAnimations: [TextAnimationConfig] = []

    // Window stacking
    var zOrderGroup: [Int]? = nil  // nil = default, or array of scope IDs in front-to-back order
    var stickyGroup: [Int]? = nil  // nil = independent, or array of scope IDs that move together

    /// Desktop alignment options
    enum DesktopAlignment: Equatable {
        case free
        case top
        case bottom
        case left
        case right
        case osuwari(OsuwariOptions)
    }
}

/// ViewModel for the balloon view.
class BalloonViewModel: ObservableObject {
    static let defaultBalloonTimeout: TimeInterval = 60
    /// \_b[filepath,inline] を本文中で1文字として保持する不可視プレースホルダー。
    static let inlineImagePlaceholder = "\u{FFFC}"

    @Published var text: String = ""
    @Published var balloonID: Int = 0  // Current balloon style ID (0, 2, 4, etc.)
    /// このバルーンが属するスコープ（0=さくら, 1=kero, 2以降=追加キャラ）。背景画像の種別選択に使う。
    var scope: Int = 0

    /// バルーンの実効表示倍率。`balloon.syncscale,true` の場合はシェル倍率と同期する。
    /// 符号は反転表示を保持し、描画領域の計算では絶対値を使用する。
    @Published var scaleX: Double = 1.0
    @Published var scaleY: Double = 1.0

    // Cursor position for \_l[x,y] command
    @Published var cursorX: CGFloat = 0
    @Published var cursorY: CGFloat = 0
    private struct TextPosition {
        let offset: Int
        let origin: CGPoint
    }
    struct TextRun: Equatable {
        let range: NSRange
        let origin: CGPoint
        let firstLine: Int
    }
    private var textPositions: [TextPosition] = []
    private var textStyleBoundaries: [TextStyleBoundary] = []

    private struct TextStyleBoundary {
        let offset: Int
        let style: TextStyle
    }

    struct StyledTextRange {
        let range: NSRange
        let style: TextStyle
    }

    struct TextStyle: Equatable {
        let name: String
        let size: CGFloat
        let weight: Font.Weight
        let italic: Bool
        let underline: Bool
        let strike: Bool
        let subscripted: Bool
        let superscripted: Bool
        let color: NSColor
        let shadowColor: NSColor
        let shadow: BalloonShadowStyle
        let outlineWidth: CGFloat
        var embeddedFont: NSFont? = nil

        var pointSize: CGFloat {
            guard size.isFinite, size > 0 else { return 1 }
            return (subscripted || superscripted) ? size * 0.85 : size
        }

        var namedFont: NSFont? {
            if let embeddedFont {
                return CTFontCreateCopyWithAttributes(embeddedFont, pointSize, nil, nil)
            }
            for candidate in name.split(separator: ",") {
                if let font = NSFont(name: candidate.trimmingCharacters(in: .whitespaces), size: pointSize) {
                    return font
                }
            }
            return nil
        }

        var baselineOffset: CGFloat {
            if subscripted { return -size * 0.2 }
            return superscripted ? size * 0.2 : 0
        }

        var measurementFont: NSFont {
            let font: NSFont
            if let namedFont {
                font = weight == .bold ? NSFontManager.shared.convert(namedFont, toHaveTrait: .boldFontMask) : namedFont
            } else {
                font = .systemFont(ofSize: pointSize, weight: weight == .bold ? .bold : .regular)
            }
            return italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        }

        var castsShadow: Bool { shadow != .none && shadowColor != .clear }
    }

    // Balloon offset for \![set,balloonoffset,...] command
    @Published var balloonOffsetX: CGFloat = 0
    @Published var balloonOffsetY: CGFloat = 0
    @Published var useCustomOffset: Bool = false

    // Balloon alignment for \![set,balloonalign,...] command
    @Published var balloonAlignment: BalloonAlignment = .none

    // Font settings for \f[...] commands
    @Published var fontName: String = "" {
        didSet { if oldValue != fontName { embeddedFont = nil } }
    }
    var embeddedFont: NSFont?
    let embeddedFontCache = NSCache<NSURL, NSFont>()
    @Published var fontSize: CGFloat = 12
    @Published var fontWeight: Font.Weight = .regular
    @Published var fontItalic: Bool = false
    @Published var fontUnderline: Bool = false
    @Published var fontStrike: Bool = false
    @Published var fontSubscript: Bool = false
    @Published var fontSuperscript: Bool = false
    @Published var fontColor: NSColor = .textColor
    @Published var anchorFontColor: NSColor = .linkColor
    @Published var anchorNotSelectFontColor: NSColor = .linkColor
    @Published var anchorVisitedFontColor: NSColor = .linkColor
    @Published var anchorActive: Bool = false

    // アンカー装飾（UKADOC \f[anchorstyle / anchorbrushcolor / anchorpencolor] 系）。
    // 選択中（ホバー）・非選択・訪問済みの3状態を個別に持つ。
    @Published var anchorStyle: AnchorDecorationStyle = .underline
    @Published var anchorBrushColor: NSColor = .clear
    @Published var anchorPenColor: NSColor = .linkColor
    @Published var anchorMethod: AnchorRasterOperation = .none
    @Published var anchornotselectStyle: AnchorDecorationStyle = .underline
    @Published var anchornotselectBrushColor: NSColor = .clear
    @Published var anchornotselectPenColor: NSColor = .linkColor
    @Published var anchornotselectMethod: AnchorRasterOperation = .none
    @Published var anchorvisitedStyle: AnchorDecorationStyle = .underline
    @Published var anchorvisitedBrushColor: NSColor = .clear
    @Published var anchorvisitedPenColor: NSColor = .linkColor
    @Published var anchorvisitedMethod: AnchorRasterOperation = .none
    // 選択肢マーカー（\f[cursor*]）の装飾。選択ダイアログの実ボタンへ反映する。
    @Published var cursorStyle: AnchorDecorationStyle = .square
    @Published var cursorBrushColor: NSColor = .clear
    @Published var cursorPenColor: NSColor = .linkColor
    @Published var cursorFontColor: NSColor = .textColor
    @Published var cursorMethod: AnchorRasterOperation = .none
    @Published var cursorNotSelectStyle: AnchorDecorationStyle = .none
    @Published var cursorNotSelectBrushColor: NSColor = .clear
    @Published var cursorNotSelectPenColor: NSColor = .linkColor
    @Published var cursorNotSelectFontColor: NSColor = .textColor
    @Published var cursorNotSelectMethod: AnchorRasterOperation = .none
    /// `default` に戻すためのバルーン設定値。現在値とは分離して保持する。
    var defaultAnchorMethod: AnchorRasterOperation = .none
    var defaultAnchornotselectMethod: AnchorRasterOperation = .none
    var defaultAnchorvisitedMethod: AnchorRasterOperation = .none
    /// ホバー中（選択中）のアンカーの `anchors` index。nil = 選択中なし。
    @Published var activeAnchorIndex: Int?
    @Published var shadowColor: NSColor = .clear
    @Published var shadowStyle: BalloonShadowStyle = .none
    @Published var outlineWidth: CGFloat = 0
    /// 現在行へ適用する水平寄せ。行ごとの履歴は `lineAlignments` に保持する。
    @Published var textAlign: BalloonTextAlign = .left
    @Published var textVAlign: BalloonTextVAlign = .top

    // Balloon control settings
    @Published var autoscrollEnabled: Bool = true
    /// `\_n` が有効な間は自動折り返しを行わない。
    @Published var wordWrapEnabled: Bool = true
    @Published var balloonTimeout: TimeInterval = BalloonViewModel.defaultBalloonTimeout
    @Published var balloonWaitEnabled: Bool = true
    @Published var balloonWaitMultiplier: Double = 1.0
    @Published var balloonMarkerText: String = ""
    /// `\\![set,balloonnum,file,current,max]` の受信進捗表示。
    /// 引数を空にした場合は全項目を消去する。
    @Published var balloonNumberFileName: String = ""
    @Published var balloonNumberCurrent: String = ""
    @Published var balloonNumberMaximum: String = ""
    @Published var balloonNumberVisible: Bool = false
    @Published var repaintLocked: Bool = false
    @Published var manualRepaintLock: Bool = false
    @Published var balloonMoveLocked: Bool = false
    /// `\![enter,onlinemode]` / `\![leave,onlinemode]` の強制表示状態。
    @Published var onlineModeActive: Bool = false
    /// オンラインマーカー画像の現在フレーム番号。
    @Published var onlineMarkerIndex: Int = 0

    enum BalloonAlignment {
        case none
        case left
        case center
        case right
        case top
        case bottom
    }

    enum BalloonShadowStyle: Hashable {
        case none
        case offset
        case outline
    }

    enum BalloonTextAlign: Equatable {
        case left
        case center
        case right
    }

    enum BalloonTextVAlign {
        case top
        case center
        case bottom
    }

    // Balloon images
    struct BalloonImage: Identifiable {
        let id = UUID()
        let filepath: String
        let x: CGFloat
        let y: CGFloat
        let isInline: Bool
        let isOpaque: Bool
        let useSelfAlpha: Bool
        let clipping: CGRect?
        let isForeground: Bool
        let isFixed: Bool
        /// 本文内のUTF-16位置。位置指定 \_b では nil。
        var inlineTextOffset: Int?
        let image: NSImage?
    }
    @Published var balloonImages: [BalloonImage] = []

    /// 現在の本文末尾へ inline 画像の1文字分を予約し、挿入前のUTF-16位置を返す。
    @discardableResult
    func appendInlineImagePlaceholder() -> Int {
        let offset = (text as NSString).length
        text.append(Self.inlineImagePlaceholder)
        return offset
    }

    /// `\n` 可変改行の垂直送り（通常行高に対する倍率）。
    /// `lineAdvances[i]` は i 番目の `\n` 文字に付随する送り。`\n`=1.0, `\n[half]`=0.5, `\n[150]`=1.5, `\n[-250]`=-2.5。
    @Published var lineAdvances: [CGFloat] = []

    /// `\_a[ID,...]...\_a` の範囲アンカー。表示テキスト・文字範囲・クリック時のアクションを保持する。
    @Published var anchors: [BalloonAnchorRange] = []

    /// `\f[align]` の行ごとの水平寄せ。改行と `\_l` は次の行を左寄せへ戻す。
    /// `text` が直接更新された場合にも表示を破綻させないよう、未登録行は左寄せとして扱う。
    @Published var lineAlignments: [BalloonTextAlign] = [.left]

    /// `\f[valign]` の行ごとの垂直寄せ。改行と `\_l` の後も現在値を引き継ぐ。
    @Published var lineVAlignments: [BalloonTextVAlign] = [.top]

    /// 新規スクリプト開始時などにバルーン本文を初期化する（改行送り・アンカー範囲も同時にリセット）。
    func resetBalloonContent() {
        cachedMetrics.reset()
        text = ""
        textPositions.removeAll()
        textStyleBoundaries.removeAll()
        cursorX = 0
        cursorY = 0
        // \c / 新規スクリプト開始では、本文に貼り付けた画像も同時に消去する。
        // UKADOC の \c は文字だけでなく \_b で貼り付けた画像も消去対象とする。
        balloonImages.removeAll()
        lineAdvances.removeAll()
        anchors.removeAll()
        lineAlignments = [textAlign]
        lineVAlignments = [textVAlign]
        anchorActive = false
        activeAnchorIndex = nil
    }

    /// 現在行の水平寄せを変更し、すでに表示済みの同じ行にも反映する。
    func setTextAlignment(_ alignment: BalloonTextAlign) {
        synchronizeLineAlignments()
        let currentLine = max(0, text.components(separatedBy: "\n").count - 1)
        if lineAlignments.indices.contains(currentLine) {
            lineAlignments[currentLine] = alignment
        }
        textAlign = alignment
    }

    /// 行送りを伴わない `\_l` の実行時に、現在行の水平寄せを左へ戻す。
    func resetCurrentLineAlignment() {
        setTextAlignment(.left)
    }

    /// 現在行の垂直寄せを変更し、すでに表示済みの同じ行にも反映する。
    func setVerticalTextAlignment(_ alignment: BalloonTextVAlign) {
        synchronizeLineVAlignments()
        let currentLine = max(0, text.components(separatedBy: "\n").count - 1)
        if lineVAlignments.indices.contains(currentLine) {
            lineVAlignments[currentLine] = alignment
        }
        textVAlign = alignment
    }

    /// 描画・編集時に、本文の行数と寄せ履歴の長さを同期させる。
    private func synchronizeLineAlignments() {
        let lineCount = max(1, text.components(separatedBy: "\n").count)
        if lineAlignments.count < lineCount {
            let missingCount = lineCount - lineAlignments.count
            let firstMissing = lineAlignments.count
            lineAlignments.append(contentsOf: (0..<missingCount).map { offset in
                let lineIndex = firstMissing + offset
                return lineIndex == lineCount - 1 ? textAlign : .left
            })
        } else if lineAlignments.count > lineCount {
            lineAlignments.removeLast(lineAlignments.count - lineCount)
        }
    }

    /// 本文の行数と垂直寄せ履歴の長さを同期させる。
    private func synchronizeLineVAlignments() {
        let lineCount = max(1, text.components(separatedBy: "\n").count)
        if lineVAlignments.count < lineCount {
            let missingCount = lineCount - lineVAlignments.count
            lineVAlignments.append(contentsOf: repeatElement(textVAlign, count: missingCount))
        } else if lineVAlignments.count > lineCount {
            lineVAlignments.removeLast(lineVAlignments.count - lineCount)
        }
    }

    /// 指定行の水平寄せを返す。本文を直接差し替えた直後の未登録行は安全側で左寄せにする。
    func lineAlignment(forLineIndex index: Int) -> BalloonTextAlign {
        guard index >= 0 else { return .left }
        if lineAlignments.indices.contains(index) {
            return lineAlignments[index]
        }
        let lastLine = max(0, text.components(separatedBy: "\n").count - 1)
        return index == lastLine ? textAlign : .left
    }

    /// 指定行の垂直寄せを返す。本文を直接差し替えた直後の未登録行は現在値を使う。
    func lineVAlignment(forLineIndex index: Int) -> BalloonTextVAlign {
        guard index >= 0 else { return .top }
        if lineVAlignments.indices.contains(index) {
            return lineVAlignments[index]
        }
        return textVAlign
    }

    /// 指定 index のアンカーを訪問済みとして記録する（`\_a` クリック時の `anchorvisited*` 描画用）。
    func markAnchorVisited(at index: Int) {
        guard anchors.indices.contains(index) else { return }
        anchors[index].visited = true
    }

    /// 指定範囲（id + 文字範囲）のアンカーを訪問済みとして記録する。
    func markAnchorVisited(id: String, range: NSRange) {
        guard let index = anchors.firstIndex(where: { $0.id == id && $0.range == range }) else { return }
        anchors[index].visited = true
    }

    /// アンカー1状態の装飾定義を組み立てる（選択中 / 訪問済み / 非選択の優先順）。index が無効なら非選択装飾。
    func decoration(forAnchorAt index: Int?) -> AnchorDecoration {
        guard let index = index else {
            return AnchorDecoration(style: anchornotselectStyle, fontColor: anchorNotSelectFontColor, brushColor: anchornotselectBrushColor, penColor: anchornotselectPenColor, rasterOperation: anchornotselectMethod)
        }
        if activeAnchorIndex == index {
            return AnchorDecoration(style: anchorStyle, fontColor: anchorFontColor, brushColor: anchorBrushColor, penColor: anchorPenColor, rasterOperation: anchorMethod)
        }
        guard anchors.indices.contains(index) else {
            return AnchorDecoration(style: anchornotselectStyle, fontColor: anchorNotSelectFontColor, brushColor: anchornotselectBrushColor, penColor: anchornotselectPenColor, rasterOperation: anchornotselectMethod)
        }
        if anchors[index].visited {
            return AnchorDecoration(style: anchorvisitedStyle, fontColor: anchorVisitedFontColor, brushColor: anchorvisitedBrushColor, penColor: anchorvisitedPenColor, rasterOperation: anchorvisitedMethod)
        }
        return AnchorDecoration(style: anchornotselectStyle, fontColor: anchorNotSelectFontColor, brushColor: anchornotselectBrushColor, penColor: anchornotselectPenColor, rasterOperation: anchornotselectMethod)
    }

    /// バルーン設定（descript.txt）由来のアンカー装飾を既定として反映する。
    func applyBalloonConfigAnchorDefaults(config: BalloonConfig?) {
        guard let config else { return }
        anchorFontColor = config.anchorFontColor
        anchorPenColor = config.anchorPenColor
        anchorStyle = config.anchorStyle
        anchorBrushColor = config.anchorBrushColor
        defaultAnchorMethod = config.anchorBlendMethod
        anchorMethod = defaultAnchorMethod
        anchornotselectStyle = config.anchorNotSelectStyle
        anchorNotSelectFontColor = config.anchorNotSelectFontColor
        anchornotselectPenColor = config.anchorNotSelectPenColor
        anchornotselectBrushColor = config.anchorNotSelectBrushColor
        defaultAnchornotselectMethod = config.anchorNotSelectBlendMethod
        anchornotselectMethod = defaultAnchornotselectMethod
        anchorvisitedStyle = config.anchorVisitedStyle
        anchorVisitedFontColor = config.anchorVisitedFontColor
        anchorvisitedPenColor = config.anchorVisitedPenColor
        anchorvisitedBrushColor = config.anchorVisitedBrushColor
        defaultAnchorvisitedMethod = config.anchorVisitedBlendMethod
        anchorvisitedMethod = defaultAnchorvisitedMethod
        cursorStyle = AnchorDecorationStyle(shape: config.cursorStyle) ?? .square
        cursorBrushColor = config.cursorBrushColor
        cursorPenColor = config.cursorPenColor
        cursorFontColor = config.cursorFontColor
        cursorMethod = AnchorRasterOperation(name: config.cursorBlendMethod) ?? .none
    }

    /// `\n[half]` / `\n[パーセント]` / 通常 `\n` の改行を1つ追加し、垂直送り倍率を記録する。
    func appendNewline(advance: CGFloat) {
        synchronizeLineAlignments()
        synchronizeLineVAlignments()
        text += "\n"
        lineAdvances.append(advance)
        lineAlignments.append(.left)
        lineVAlignments.append(textVAlign)
        textAlign = .left
    }

    /// `\n` 系タグの指定文字列（"half" / "150" / "-250" / "150%" 等）から送り倍率を求める。
    /// UKADOC: `\n[half]` は通常の半分、`\n[パーセント]` は行高に対するパーセント（負値は戻る）。
    static func newlineAdvance(for type: String) -> CGFloat {
        let trimmed = type.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "half" { return 0.5 }
        let percent = trimmed.hasSuffix("%") ? String(trimmed.dropLast()) : trimmed
        if let value = Double(percent) {
            return CGFloat(value / 100.0)
        }
        return 1.0
    }

    /// 末尾の指定文字数だけ削除し、改行送り・アンカー範囲を整合させる（`\c[char,N]` 相当）。
    func truncateSuffixCharacters(_ count: Int) {
        guard count > 0, !text.isEmpty else { return }
        let start = text.index(text.endIndex, offsetBy: -min(count, text.count))
        removeText(in: NSRange(start..<text.endIndex, in: text))
    }

    /// 末尾の指定行数だけ削除し、改行送り・アンカー範囲を整合させる（`\c[line,N]` 相当）。
    func truncateSuffixLines(_ count: Int) {
        clearLines(count, start: nil)
    }

    /// 指定位置から文字を削除する。`start == nil` は現在カーソル（本文末尾）からの削除。
    /// start は仕様どおり0オリジンの表示文字位置で、inline画像のプレースホルダーも1文字として扱う。
    func clearCharacters(_ count: Int, start: Int?) {
        guard count > 0, !text.isEmpty else { return }
        guard let start else {
            truncateSuffixCharacters(count)
            return
        }
        guard start >= 0, start < text.count else { return }
        let lower = text.index(text.startIndex, offsetBy: start)
        let upper = text.index(lower, offsetBy: min(count, text.distance(from: lower, to: text.endIndex)))
        removeText(in: NSRange(lower..<upper, in: text))
    }

    /// 指定行から行を削除する。改行とカーソル移動を行の境界とし、空行は数えない。
    func clearLines(_ count: Int, start: Int?) {
        guard count > 0, !text.isEmpty else { return }
        let nsText = text as NSString
        let length = nsText.length
        var lineRanges: [NSRange] = []
        var cursor = 0
        let boundaries = textPositions.map(\.offset).filter { $0 <= length } + [length]
        for boundary in boundaries {
            while cursor < boundary {
                let newline = nsText.range(of: "\n", options: [], range: NSRange(location: cursor, length: boundary - cursor))
                let end = newline.location == NSNotFound ? boundary : newline.location
                if end > cursor {
                    lineRanges.append(NSRange(location: cursor, length: end - cursor))
                }
                cursor = newline.location == NSNotFound ? boundary : end + 1
            }
        }
        guard !lineRanges.isEmpty else { return }

        let firstLine = start.map { max(0, $0) } ?? max(0, lineRanges.count - count)
        guard firstLine < lineRanges.count else { return }
        let lastLine = min(lineRanges.count - 1, firstLine + count - 1)
        let firstRange = lineRanges[firstLine]
        let lastRange = lineRanges[lastLine]
        var deleteStart = firstRange.location
        var deleteEnd = NSMaxRange(lastRange)

        if deleteEnd < length, nsText.character(at: deleteEnd) == 0x0A {
            // 中間の行を消す場合は後続区切りを消し、前後の行を連結する。
            deleteEnd += 1
        } else if deleteStart > 0, nsText.character(at: deleteStart - 1) == 0x0A {
            // 末尾の行を消す場合は直前の区切りを消す。
            deleteStart -= 1
        }
        removeText(in: NSRange(location: deleteStart, length: deleteEnd - deleteStart))
    }

    /// 行 index（0始まり）の直前に適用する垂直送り倍率。先頭行は 1.0。
    func leadingAdvance(forLineIndex index: Int) -> CGFloat {
        guard index > 0 else { return 1.0 }
        let advanceIndex = index - 1
        guard advanceIndex < lineAdvances.count else { return 1.0 }
        return lineAdvances[advanceIndex]
    }

    func moveTextCursor(to origin: CGPoint) {
        let offset = text.utf16.count
        if textPositions.last?.offset == offset { textPositions.removeLast() }
        textPositions.append(TextPosition(offset: offset, origin: origin))
        cursorX = origin.x
        cursorY = origin.y
        resetCurrentLineAlignment()
    }

    var textStyle: TextStyle {
        TextStyle(name: fontName, size: fontSize, weight: fontWeight, italic: fontItalic,
                  underline: fontUnderline, strike: fontStrike, subscripted: fontSubscript,
                  superscripted: fontSuperscript, color: fontColor, shadowColor: shadowColor,
                  shadow: shadowStyle, outlineWidth: outlineWidth, embeddedFont: embeddedFont)
    }

    var hasTextShadow: Bool {
        textStyle.castsShadow || textStyleBoundaries.contains { $0.style.castsShadow }
    }

    /// Each boundary is a UTF-16 start offset. Changes at the same offset apply only once.
    func recordTextStyleChange(from previous: TextStyle) {
        let current = textStyle
        guard current != previous, !text.isEmpty else { return }
        if textStyleBoundaries.isEmpty {
            textStyleBoundaries.append(TextStyleBoundary(offset: 0, style: previous))
        }
        let offset = text.utf16.count
        if textStyleBoundaries.last?.offset == offset { textStyleBoundaries.removeLast() }
        if textStyleBoundaries.last?.style != current {
            textStyleBoundaries.append(TextStyleBoundary(offset: offset, style: current))
        }
    }

    private func styleIndex(at offset: Int) -> Int? {
        guard !textStyleBoundaries.isEmpty else { return nil }
        var lower = 0
        var upper = textStyleBoundaries.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            if textStyleBoundaries[middle].offset <= offset {
                lower = middle
            } else {
                upper = middle
            }
        }
        return lower
    }

    func textStyle(at offset: Int) -> TextStyle {
        styleIndex(at: offset).map { textStyleBoundaries[$0].style } ?? textStyle
    }

    func styledTextRanges(in range: NSRange) -> [StyledTextRange] {
        guard range.length > 0 else { return [] }
        guard let first = styleIndex(at: range.location) else {
            return [StyledTextRange(range: range, style: textStyle)]
        }
        let end = NSMaxRange(range)
        var start = range.location
        var index = first
        var runs: [StyledTextRange] = []
        while start < end {
            let next = index + 1 < textStyleBoundaries.count ? min(end, textStyleBoundaries[index + 1].offset) : end
            runs.append(StyledTextRange(range: NSRange(location: start, length: next - start),
                                        style: textStyleBoundaries[index].style))
            start = next
            index += 1
        }
        return runs
    }

    private let cachedMetrics = BalloonTextMetrics()
    var textMetrics: BalloonTextMetrics {
        cachedMetrics.updateScale(x: scaleX, y: scaleY)
        return cachedMetrics
    }

    var textFont: NSFont { textMetrics.face(for: textStyle).font }
    var textLineHeight: CGFloat { textMetrics.face(for: textStyle).height }

    func textLineHeight(at offset: Int, defaultHeight: CGFloat) -> CGFloat {
        guard let index = styleIndex(at: offset) else { return defaultHeight }
        return textMetrics.face(for: textStyleBoundaries[index].style).height
    }

    func currentTextCursor(font: NSFont, lineHeight: CGFloat) -> CGPoint {
        let source = text as NSString
        let offset = min(textPositions.last?.offset ?? 0, source.length)
        let origin = textPositions.last?.origin ?? .zero
        let tail = source.substring(from: offset).components(separatedBy: "\n")
        let last = tail.last ?? ""
        let length = last.utf16.count
        let start = source.length - length
        let runs = textStyleBoundaries.isEmpty ? [] : styledTextRanges(in: NSRange(location: start, length: length))
        let width = textMetrics.width(of: last, font: font, runs: runs, start: start)
        guard tail.count > 1 else { return CGPoint(x: origin.x + width, y: origin.y) }
        let line = lineIndex(in: source, at: offset)
        let advances = (1..<tail.count).reduce(CGFloat(0)) { $0 + leadingAdvance(forLineIndex: line + $1) }
        return CGPoint(x: width, y: origin.y + lineHeight * advances)
    }

    func positionedTextRuns() -> [TextRun] {
        let source = text as NSString
        guard textPositions.first.map({ $0.offset < source.length }) == true else { return [] }
        var runs: [TextRun] = []
        var start = 0
        var line = 0
        var origin = CGPoint.zero
        for position in textPositions where position.offset < source.length {
            if start < position.offset {
                let range = NSRange(location: start, length: position.offset - start)
                runs.append(TextRun(range: range, origin: origin, firstLine: line))
                line += source.substring(with: range).utf16.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
            }
            start = position.offset
            origin = position.origin
        }
        runs.append(TextRun(range: NSRange(location: start, length: source.length - start), origin: origin, firstLine: line))
        return runs
    }

    /// 行 index のテキストを、アンカー範囲 / 非アンカーに分割したセグメントを返す。
    /// アンカーセグメントには所属する `anchors` の index（重複時は最後に追加された方）を添える。
    func anchorSegments(lineIndex: Int) -> [BalloonTextSegment] {
        let lines = text.components(separatedBy: "\n")
        guard lineIndex >= 0, lineIndex < lines.count else { return [] }
        let start = lines.prefix(lineIndex).reduce(0) { $0 + $1.utf16.count + 1 }
        return anchorSegments(in: NSRange(location: start, length: lines[lineIndex].utf16.count))
    }

    func anchorSegments(in range: NSRange) -> [BalloonTextSegment] {
        let source = text as NSString
        let start = range.location
        let lineLength = range.length
        guard !anchors.isEmpty else {
            return [BalloonTextSegment(text: source.substring(with: range), isAnchor: false, anchorIndex: nil)]
        }
        guard lineLength > 0 else { return [] }

        // この行と交差するアンカー範囲（重複時は後のアンカーを優先）をマージした区間境界を構築する。
        var boundaries: [(offset: Int, isAnchorStart: Bool, anchorIndex: Int)] = []
        for (index, anchor) in anchors.enumerated() {
            let aStart = max(anchor.range.location, start)
            let aEnd = min(anchor.range.location + anchor.range.length, start + lineLength)
            guard aEnd > aStart else { continue }
            boundaries.append((aStart - start, true, index))
            boundaries.append((aEnd - start, false, index))
        }
        boundaries.sort { $0.offset < $1.offset }
        guard !boundaries.isEmpty else { return [BalloonTextSegment(text: source.substring(with: range), isAnchor: false, anchorIndex: nil)] }

        // 区間ごとに属するアンカーを決定（深度管理で入れ子対応、同深度競合は後勝ち）。
        var spans: [(start: Int, end: Int, anchorIndex: Int)] = []
        var candidates: [Int] = []
        var cursor = 0
        var idx = 0
        while idx < boundaries.count {
            let offset = boundaries[idx].offset
            if offset > cursor {
                let active = candidates.last ?? -1
                spans.append((cursor, offset, active))
            }
            while idx < boundaries.count && boundaries[idx].offset == offset {
                let boundary = boundaries[idx]
                if boundary.isAnchorStart {
                    candidates.append(boundary.anchorIndex)
                } else if let found = candidates.lastIndex(of: boundary.anchorIndex) {
                    candidates.remove(at: found)
                }
                idx += 1
            }
            cursor = offset
        }
        if cursor < lineLength {
            let active = candidates.last ?? -1
            spans.append((cursor, lineLength, active))
        }

        var segments: [BalloonTextSegment] = []
        for span in spans where span.end > span.start {
            let nsText = source.substring(with: NSRange(location: start + span.start, length: span.end - span.start))
            if span.anchorIndex >= 0 {
                segments.append(BalloonTextSegment(text: nsText, isAnchor: true, anchorIndex: span.anchorIndex))
            } else {
                segments.append(BalloonTextSegment(text: nsText, isAnchor: false, anchorIndex: nil))
            }
        }
        return segments.filter { !$0.text.isEmpty }
    }

    /// `\_a` 開始位置（UTF-16）以降のアンカー文字範囲。
    func anchorRange(from textStart: Int) -> NSRange {
        let length = max(0, (text as NSString).length - textStart)
        return NSRange(location: textStart, length: length)
    }

    /// `\_a` 開始位置以降のアンカー表示テキスト。
    func anchorText(in textStart: Int) -> String {
        (text as NSString).substring(from: min(max(0, textStart), (text as NSString).length))
    }

    /// テキスト短縮後に範囲外へ出たアンカーを切り詰め/除去する。
    private func removeText(in range: NSRange) {
        let oldText = text
        let oldLength = (oldText as NSString).length
        guard let safeRange = range.intersection(NSRange(location: 0, length: oldLength)),
              safeRange.length > 0 else { return }

        let deletionEnd = NSMaxRange(safeRange)
        let oldNewlineCount = (oldText as NSString).components(separatedBy: "\n").count - 1
        let oldAdvances = lineAdvances
        let oldAlignments = normalizedLineAlignments(for: oldText, fallback: textAlign)
        let oldVAlignments = normalizedLineVAlignments(for: oldText, fallback: textVAlign)
        let oldNewlineOffsets: [Int] = {
            var offsets: [Int] = []
            var search = 0
            let nsText = oldText as NSString
            while search < oldLength {
                let found = nsText.range(of: "\n", options: [], range: NSRange(location: search, length: oldLength - search))
                guard found.location != NSNotFound else { break }
                offsets.append(found.location)
                search = found.location + 1
            }
            return offsets
        }()

        let mutable = NSMutableString(string: oldText)
        mutable.deleteCharacters(in: safeRange)
        text = mutable as String

        if text.isEmpty {
            textPositions.removeAll()
            textStyleBoundaries.removeAll()
            cursorX = 0
            cursorY = 0
        } else {
            textPositions = textPositions.reduce(into: []) { result, position in
                let offset = transformedBoundary(position.offset, deletion: safeRange)
                if result.last?.offset == offset { result.removeLast() }
                result.append(TextPosition(offset: offset, origin: position.origin))
            }
            textStyleBoundaries = textStyleBoundaries.reduce(into: []) { result, boundary in
                let offset = transformedBoundary(boundary.offset, deletion: safeRange)
                if result.last?.offset == offset { result.removeLast() }
                if result.last?.style != boundary.style {
                    result.append(TextStyleBoundary(offset: offset, style: boundary.style))
                }
            }
            // Deleting the suffix can expose a different style at the cursor. New text
            // continues with the current script style.
            if let last = textStyleBoundaries.last {
                recordTextStyleChange(from: last.style)
            }
        }

        if oldNewlineCount > 0 {
            lineAdvances = oldNewlineOffsets.enumerated().compactMap { index, offset in
                guard offset < safeRange.location || offset >= deletionEnd else { return nil }
                return index < oldAdvances.count ? oldAdvances[index] : 1.0
            }
        } else {
            lineAdvances.removeAll()
        }
        lineAlignments = remappedLineAlignments(
            oldText: oldText,
            oldAlignments: oldAlignments,
            deletion: safeRange,
            newText: text
        )
        textAlign = lineAlignments.last ?? .left
        lineVAlignments = remappedLineVAlignments(
            oldText: oldText,
            oldAlignments: oldVAlignments,
            deletion: safeRange,
            newText: text
        )
        textVAlign = lineVAlignments.last ?? .top

        let deletedLength = safeRange.length
        balloonImages = balloonImages.compactMap { image in
            guard let offset = image.inlineTextOffset else { return image }
            if offset >= safeRange.location && offset < deletionEnd { return nil }
            var adjusted = image
            if offset >= deletionEnd {
                adjusted.inlineTextOffset = offset - deletedLength
            }
            return adjusted
        }

        anchors = anchors.compactMap { anchor in
            let oldStart = anchor.range.location
            let oldEnd = NSMaxRange(anchor.range)
            let newStart = transformedBoundary(oldStart, deletion: safeRange)
            let newEnd = transformedBoundary(oldEnd, deletion: safeRange)
            guard newEnd > newStart else { return nil }
            let newRange = NSRange(location: newStart, length: newEnd - newStart)
            let newAnchorText = (text as NSString).substring(with: newRange)
            return BalloonAnchorRange(
                id: anchor.id,
                references: anchor.references,
                text: newAnchorText,
                range: newRange,
                pluginOrigin: anchor.pluginOrigin,
                originPluginID: anchor.originPluginID,
                visited: anchor.visited,
                choiceIndex: anchor.choiceIndex
            )
        }
    }

    private func transformedBoundary(_ offset: Int, deletion: NSRange) -> Int {
        if offset <= deletion.location { return offset }
        if offset >= NSMaxRange(deletion) { return offset - deletion.length }
        return deletion.location
    }

    /// 本文の行数に合わせて既存の寄せ履歴を補完する。
    private func normalizedLineAlignments(for source: String, fallback: BalloonTextAlign) -> [BalloonTextAlign] {
        let lineCount = max(1, source.components(separatedBy: "\n").count)
        return (0..<lineCount).map { index in
            if lineAlignments.indices.contains(index) {
                return lineAlignments[index]
            }
            return index == lineCount - 1 ? fallback : .left
        }
    }

    private func normalizedLineVAlignments(for source: String, fallback: BalloonTextVAlign) -> [BalloonTextVAlign] {
        let lineCount = max(1, source.components(separatedBy: "\n").count)
        return (0..<lineCount).map { index in
            if lineVAlignments.indices.contains(index) {
                return lineVAlignments[index]
            }
            return fallback
        }
    }

    /// 削除後の各行が、削除前のどの行から続いたかを使って寄せ履歴を再構成する。
    private func remappedLineAlignments(
        oldText: String,
        oldAlignments: [BalloonTextAlign],
        deletion: NSRange,
        newText: String
    ) -> [BalloonTextAlign] {
        let oldNSString = oldText as NSString
        let newLineStarts = lineStartOffsets(in: newText)
        return newLineStarts.map { newStart in
            let oldOffset = min(
                oldNSString.length,
                newStart < deletion.location ? newStart : newStart + deletion.length
            )
            let oldLineIndex = lineIndex(in: oldNSString, at: oldOffset)
            return oldAlignments.indices.contains(oldLineIndex) ? oldAlignments[oldLineIndex] : .left
        }
    }

    private func remappedLineVAlignments(
        oldText: String,
        oldAlignments: [BalloonTextVAlign],
        deletion: NSRange,
        newText: String
    ) -> [BalloonTextVAlign] {
        let oldNSString = oldText as NSString
        let newLineStarts = lineStartOffsets(in: newText)
        return newLineStarts.map { newStart in
            let oldOffset = min(
                oldNSString.length,
                newStart < deletion.location ? newStart : newStart + deletion.length
            )
            let oldLineIndex = lineIndex(in: oldNSString, at: oldOffset)
            return oldAlignments.indices.contains(oldLineIndex) ? oldAlignments[oldLineIndex] : .top
        }
    }

    private func lineStartOffsets(in source: String) -> [Int] {
        var offset = 0
        return source.components(separatedBy: "\n").map { line in
            defer { offset += (line as NSString).length + 1 }
            return offset
        }
    }

    private func lineIndex(in source: NSString, at offset: Int) -> Int {
        let clampedOffset = min(max(0, offset), source.length)
        var lineIndex = 0
        var searchStart = 0
        while searchStart < clampedOffset {
            let newline = source.range(
                of: "\n",
                options: [],
                range: NSRange(location: searchStart, length: clampedOffset - searchStart)
            )
            guard newline.location != NSNotFound else { break }
            lineIndex += 1
            searchStart = newline.location + 1
        }
        return lineIndex
    }
}

/// `\_a[...]...\_a` の範囲分割でバルーン本文の1セグメントを表す（アンカー/非アンカー）。
struct BalloonTextSegment: Equatable {
    let text: String
    let isAnchor: Bool
    /// 所属する `BalloonViewModel.anchors` の index（非アンカーは nil）。
    let anchorIndex: Int?
}

/// `\f[anchorstyle]` 等で指定するアンカー装飾の形状（UKADOC 形状指定: square / underline / square+underline / none）。
enum AnchorDecorationStyle: Equatable, Sendable {
    case none
    case underline
    case square
    case squareUnderline

    /// 形状指定文字列（大文字小文字・前後空白を許容）を解析する。
    /// `none` / `underline` / `square` / `square+underline` を返し、`default` や未知値は nil。
    init?(shape: String) {
        switch shape.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "none": self = .none
        case "underline": self = .underline
        case "square": self = .square
        case "square+underline": self = .squareUnderline
        default: return nil
        }
    }
}

/// アンカー1状態の装飾定義（形状・塗り色・枠線/下線色）。UKADOC の brush（矩形内塗り）と pen（枠・下線）に対応。
struct AnchorDecoration: Equatable {
    var style: AnchorDecorationStyle
    var fontColor: NSColor
    var brushColor: NSColor
    var penColor: NSColor
    var rasterOperation: AnchorRasterOperation = .none
}

/// `\_a[ID,...]...\_a` の1範囲のアンカー表現。
/// 表示テキストと文字範囲を保持し、クリック時にどのアンカーのアクションを実行するかを決定できる。
struct BalloonAnchorRange: Equatable {
    let id: String
    let references: [String]
    let text: String
    let range: NSRange
    let pluginOrigin: Bool
    let originPluginID: String?
    /// クリック済み（訪問済み）かどうか。true のとき `anchorvisited*` 装飾で描画する。
    var visited: Bool
    /// `\q` の選択肢をバルーン本文に描いた範囲なら、その `pendingChoices` の番号。通常のアンカーは nil。
    let choiceIndex: Int?

    init(id: String, references: [String], text: String, range: NSRange, pluginOrigin: Bool = false,
         originPluginID: String? = nil, visited: Bool = false, choiceIndex: Int? = nil) {
        self.id = id
        self.references = references
        self.text = text
        self.range = range
        self.pluginOrigin = pluginOrigin
        self.originPluginID = originPluginID
        self.visited = visited
        self.choiceIndex = choiceIndex
    }
}


// MARK: - GhostManager

/// 呼出し・切替・再読込の理由を対象ゴーストの起動処理へ渡す。
struct GhostBootRequest {
    let eventID: EventID
    let references: [String]
    let isReload: Bool

    init(eventID: EventID, references: [String], isReload: Bool = false) {
        self.eventID = eventID
        self.references = references
        self.isReload = isReload
    }

    static let reload = GhostBootRequest(eventID: .OnBoot, references: [], isReload: true)
}

/// 前回の Ourin プロセスが異常終了した場合に、次の OnBoot へ渡す復旧情報。
struct GhostBootRecovery: Equatable {
    let previousGhostName: String
}

struct GhostBootResult {
    let eventID: String
    let script: String
    let shellName: String
    let succeeded: Bool
    let isNewBoot: Bool

    init(
        eventID: String,
        script: String,
        shellName: String,
        succeeded: Bool,
        isNewBoot: Bool = true
    ) {
        self.eventID = eventID
        self.script = script
        self.shellName = shellName
        self.succeeded = succeeded
        self.isNewBoot = isNewBoot
    }
}

/// Manages the lifecycle and display of a single ghost.
class GhostManager: NSObject, SakuraScriptEngineDelegate {

    struct CachedRuntime {
        let runtime: GhostShioriRuntime
        let context: ShioriRuntimeLoadContext
    }

    // MARK: - Properties

    let ghostURL: URL
    /// SHIORIへ`uniqueid`として通知し、Owned SSTPの照合に使うセッション固有ID。
    let sstpUniqueID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    /// FMO全行の接頭辞に使う、ゴースト単位のセッション固有ID。
    let fmoID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var keyboardGamepad = KeyboardGamepad()
    /// 現在ロード中のSHIORIランタイム。YAYAは後方互換用の yayaAdapter からも参照できる。
    var shioriRuntime: GhostShioriRuntime? {
        didSet {
            if oldValue !== shioriRuntime {
                keyboardGamepad = shioriRuntime.flatMap { KeyboardGamepad.restore(runtime: $0) } ?? KeyboardGamepad()
            }
        }
    }
    var yayaAdapter: YayaAdapter?
    var ghostMakotoTranslator: MakotoTranslator?
    var shellMakotoTranslator: MakotoTranslator?
    let sakuraEngine = SakuraScriptEngine()
    var eventToken: UUID?
    /// デスクトップ配置用の画面構成 observer。ゴースト終了時に必ず解除する。
    var screenChangeObserver: NSObjectProtocol?
    private(set) var didShutdown = false
    // SHIORI Resource はゴースト別名前空間で保持する（複数ゴースト同時起動時の汚染防止）。
    // lazy: ghostURL 確定後（init 完了後）の初回アクセスで生成する。
    lazy var resourceManager = ResourceManager(ghostKey: ghostURL.lastPathComponent)
    var ghostConfig: GhostConfiguration?
    var activeShellName: String = "master"
    /// 現在のシェルの `seriko.use_self_alpha` 設定。
    var surfaceTransparencyMode: SurfaceTransparencyMode = .legacy
    var lastSntpServerDate: Date?
    var lastSntpServerDateTime: String?
    var lastSntpTimezone: String?
    var lastSntpMeasurement: SNTPMeasurement?
    var lastSntpServer: String?
    var pendingSntpCorrection = false
    var lastBiffUnreadCounts: [String: Int] = [:]

    /// 追加ゴーストの起動スクリプト再生完了時に呼び出すコールバック。
    private var bootCompletion: ((GhostManager, GhostBootResult) -> Void)?
    private var pendingBootResult: GhostBootResult?

    // Window management
    var characterWindows: [Int: NSWindow] = [:] // Support multiple scopes (0=master, 1=partner)
    var osuwariTracker: OsuwariTracker?
    var explicitStayOnTopScopes: Set<Int> = []
    /// 既定配置（保存位置もユーザー／スクリプトの移動も無い）にあるスコープと、その時に置いた左端 X。
    /// サーフェスの大きさが決まるたびに実際の幅で「左隣」へ並べ直す（UKADOC の defaultleft 未指定時の既定）。
    var defaultLayoutLeftEdges: [Int: CGFloat] = [:]
    /// 既定配置の並べ直し中は、その移動を「ユーザーが動かした」と見なさない。
    var isApplyingDefaultLayout = false
    var balloonWindows: [Int: NSWindow] = [:]
    /// `resetballoonpos` のプログラム移動をユーザー移動として保存しない。
    var isResettingBalloonPositions = false
    /// `save,wallpaper` と `restore,wallpaper` の同一セッション内バックアップ。
    var savedWallpaperURLs: [String: URL] = [:]
    var surfaceTestWindow: NSWindow?
    /// SakuraScript が開く補助ウィンドウ（ログ／アドレスバー／ビューア等）。
    /// ゴーストごとに保持し、再度開いたときは既存ウィンドウを再利用する。
    var utilityWindows: [String: NSWindow] = [:]
    /// `set,tasktrayicon` が所有するゴースト単位のメニューバーアイコン。
    /// Dock のアプリアイコンを書き換えるのではなく、macOS の通知領域相当へ表示する。
    var taskTrayStatusItem: NSStatusItem?
    var taskTrayAnimationTimer: Timer?
    /// TeachBox はスクリプトから閉じられる必要があるため、NSAlert の
    /// ブロッキングモーダルではなく専用ウィンドウとして保持する。
    var teachBoxTextField: NSTextField?
    var teachBoxProgrammaticClose = false
    /// ScriptBox / TextAreaBox の非モーダル入力窓（`\![close,scriptbox|textareabox]` で ID ごとに閉じる）。
    var scriptTextDialogs: [ScriptTextDialog] = []
    /// 開いている入力ボックス（モーダルにしない。\![close,inputbox] で ID ごとに閉じる）。
    var activeInputDialogs: [ModelessInputDialog] = []
    /// GhostManager+TextArea.swift のモーダル textareabox（`openTextAreaBox` 直呼び用）。
    var activeTextAreaAlert: NSAlert?
    var activeTextAreaID: String?
    var textAreaCloseRequested = false
    /// 現在表示中の CommunicateBox をスクリプトから閉じるためのモーダル参照。
    var activeCommunicateAlert: NSAlert?
    var communicateDialogCloseRequested = false
    var activeChoiceAlert: NSAlert?
    weak var activeSystemDialogWindow: NSWindow?
    static weak var systemColorPanelOwner: GhostManager?

    /// `open,backlogviewer` 用の発言履歴。ゴースト単位で上限付き保持する。
    var backlogEntries: [GhostBacklogEntry] = []

    /// 使用率ストアのセッションが開始済みか。テストやロード前の表示は統計へ混入させない。
    var usageSessionStarted = false
    var usageStore = RateOfUseStore.shared
    var sessionDefaults = UserDefaults.standard

    // ViewModels
    var characterViewModels: [Int: CharacterViewModel] = [:] // One per scope
    var balloonViewModels: [Int: BalloonViewModel] = [:]

    // Balloon configuration and image loader
    var balloonConfig: BalloonConfig? {
        // 切り替え（\![change,balloon]・\![reload,descript] など）で、作成済みのバルーンの既定スタイルも新しい設定にする。
        didSet { applyBalloonConfigDefaultsToBalloonViewModels(previous: oldValue) }
    }
    var balloonImageLoader: BalloonImageLoader?
    var activeBalloonDirectoryURL: URL?
    var explicitlySelectedBalloonDirectoryURL: URL?
    /// Inject an isolated suite in tests; selections are never written into ghost files.
    var balloonSelectionDefaults: UserDefaults = .standard

    var currentScope: Int = 0
    var balloonTextCancellables: [Int: AnyCancellable] = [:]

    // Context tracking for URL/email commands
    fileprivate var pendingURL: String?
    fileprivate var pendingEmail: String?

    // Typing playback state
    enum PlaybackUnit {
        case textToken(String)
        case text(Character)
        case textChunk(String)
        case speak(String)
        case speakTextToken(String)
        case startAnimation(id: Int, wait: Bool)
        case setScaling([String])
        case setAlpha([String])
        case newline
        case newlineVariation(String)
        case scope(Int)
        case surface(Int)
        case surfaceNamed(String)
        case balloonImage([String])
        case wait(TimeInterval)
        case waitUntil(TimeInterval) // seconds from precise base
        case waitForAudio
        case waitForHTTP(UUID)
        case waitForSyncObject(name: String, timeout: TimeInterval, generation: UInt64)
        case waitForVisualEffect(String)
        case waitForMove(scope: Int, id: UUID)
        case waitAnimation(Int) // wait until SERIKO animation ID completes
        case resetPrecise
        case clickWait(noclear: Bool)
        case end
        case toggleQuickMode
        case setQuickMode(Bool)
        case voiceCommand([String])
        case moveAway
        case moveClose
        case bootGhost
        case bootAllGhosts
        case executeSNTPApply
        case executeSNTP
        case playSound(String)
        case deferredCommand(() -> Void) // Deferred command to execute after script completes
        case embeddedEvent(event: String, references: [String], security: ShioriSecurityContext)
        /// `\![embedrestart,...]`: 後続を捨て、イベントの結果を先頭から実行する。
        case embedRestart(event: String, references: [String], security: ShioriSecurityContext)
    }
    /// The next unit is at the end of the front stack. Each appended unit crosses
    /// stacks at most once and releases its captures as soon as playback consumes it.
    struct PlaybackQueue: RandomAccessCollection {
        private var front: [PlaybackUnit] = []
        private var back: [PlaybackUnit] = []

        var startIndex: Int { 0 }
        var endIndex: Int { front.count + back.count }
        subscript(position: Int) -> PlaybackUnit {
            if position < front.count { return front[front.count - 1 - position] }
            return back[position - front.count]
        }

        mutating func append(_ unit: PlaybackUnit) { back.append(unit) }
        mutating func append(contentsOf other: Self) { back.append(contentsOf: other) }
        mutating func prepend(_ unit: PlaybackUnit) { front.append(unit) }
        mutating func prependCharacters(_ characters: ArraySlice<Character>) {
            for character in characters.reversed() { front.append(.text(character)) }
        }
        mutating func removeAll() { self = Self() }

        mutating func popFirst() -> PlaybackUnit? {
            if front.isEmpty {
                swap(&front, &back)
                front.reverse()
            }
            return front.popLast()
        }

        /// HTTP/RSS commands append their wait units to the tail during playback.
        mutating func prioritizeAppendedUnits(after previousCount: Int) {
            guard count > previousCount else { return }
            for _ in previousCount..<count { front.append(back.removeLast()) }
        }
    }
    var playbackQueue = PlaybackQueue()
    var isPlaying: Bool = false
    private var waitingForTranslatedReply = false
    // Keep the original tail separate from notifications appended during
    // the GET. A successful embedrestart discards only the former.
    private var pendingEmbeddedTail: PlaybackQueue?
    var waitingForScriptReply: Bool { waitingForTranslatedReply || pendingEmbeddedTail != nil }
    var hasPendingScriptPlayback: Bool { isPlaying || !playbackQueue.isEmpty }
    /// OnVanishSelected の応答を再生中で、完了後に消滅処理を続ける状態。
    /// 元スクリプトと表示用スクリプトを分け、OnVanishButtonHold の Reference0 は
    /// SHIORI の返答本文、Reference2 は実際に表示したスクリプトの進捗から作る。
    var vanishSelectedSourceScript: String?
    var vanishSelectedDisplayScript: String?
    var vanishSelectedCompletion: (() -> Void)?
    var vanishLastClickAt: Date?
    var vanishLastClickScope: Int?
    /// 非同期待機コールバックが古いスクリプトのキューを再開しないための世代番号。
    private(set) var playbackGeneration: UInt64 = 0
    /// Scoped to token emission; each queued event captures its source independently.
    private var emittedScriptSecurity: ShioriSecurityContext = .local
    private var quickMode: Bool = false
    /// `\__w[絶対時刻]` の基準。テストから読めるよう setter だけ private。
    private(set) var preciseBase: Date = Date()
    private let defaultTypingInterval: TimeInterval = 0.1
    private var typingInterval: TimeInterval = 0.1
    /// `\![set,serikotalk,...]` は永続設定ではなく現在スクリプトだけの上書き。
    var serikoTalkEnabledForScript: Bool?
    private var syncEnabled: Bool = false
    private var syncScopes: Set<Int> = []
    var pendingClick: Bool? = nil
    /// `\_a[ID,...]` 開始から `\_a` 閉じまでの範囲アンカー構築中の状態。
    /// textStart は開始時点のバルーン本文の UTF-16 文字数（閉じタグ時点との差分がアンカー範囲になる）。
    private var pendingAnchorOpen: (id: String, references: [String], pluginOrigin: Bool, originPluginID: String?, textStart: Int)?
    
    // Append mode flag - when true, balloon text is not cleared on script start
    private var appendModeEnabled: Bool = false
    
    // Sound playback tracking
    var currentSounds: [SoundPlayer] = []
    var namedSounds: [String: [SoundPlayer]] = [:]
    var preloadedSounds: [String: [SoundPlayer]] = [:]
    var videoPlayers: [String: VideoPlayerWindow] = [:]
    var preloadedVideos: [String: [VideoPreloadPlayer]] = [:]
    var importedSurfaceTimers: [String: Timer] = [:]
    var importedSurfaceTokensByOwner: [String: String] = [:]
    var animAddSurfaceTimers: [String: Timer] = [:]
    var animAddSurfaceTokensByScope: [Int: Set<String>] = [:]
    var nextAnimAddSurfaceToken: UInt64 = 0

    // Sakura Script \__v 音声合成制御。自動読み上げは既定で無効にし、明示指定時だけ使う。
    // `voiceAlternateText` は次のテキストトークン1つにだけ適用し、\__v 終了タグで解除する。
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var localSpeech: LocalSpeechSynthesis?
    private var voiceSynthesisEnabled = false
    private var voiceAlternateText: String?
    private var voiceAlternateConsumed = false
    
    // Animation engine
    var animationEngine: AnimationEngine = AnimationEngine()
    var surfaceAliases: [Int: Int] = [:]
    var surfaceNameAliases: [String: Int] = [:]   // \s[alias] 用: 文字列別名 → サーフェスID
    var surfaceAliasCandidatesByScope: [Int: [String: [Int]]] = [:]
    var surfaceAliasDefinitionContent: String?
    var surfaceAliasDefinitionPath: String?
    private let surfaceDefinitionLock = NSLock()
    private var surfaceDefinitionSource: (shell: URL, text: String)?
    private var cachedSurfaceDefinitions: [Int: SerikoSurfaceDefinition] = [:]
    private var cachedSurfaceTable: SurfaceTable?
    /// サーフェス定義を作り直すたびに進む。定義から派生したキャッシュの失効判定に使う。
    private var cachedSurfaceDefinitionGeneration: UInt64 = 0
    var surfaceDefinitionGeneration: UInt64 { surfaceDefinitionLock.withLock { cachedSurfaceDefinitionGeneration } }
    var parsedSurfaceDefs: [Int: SerikoSurfaceDefinition] {
        get { surfaceDefinitionLock.withLock { cachedSurfaceDefinitions } }
        set {
            surfaceDefinitionLock.withLock {
                cachedSurfaceDefinitions = newValue
                surfaceDefinitionSource = nil
                cachedSurfaceDefinitionGeneration &+= 1
            }
        }
    }
    var surfaceTable: SurfaceTable? { surfaceDefinitionLock.withLock { cachedSurfaceTable } }

    func cacheSurfaceDefinitions(shell: URL, content: String, table: SurfaceTable?) {
        surfaceDefinitionLock.withLock {
            if surfaceDefinitionSource?.shell != shell || surfaceDefinitionSource?.text != content {
                cachedSurfaceDefinitions = SerikoParser.parseSurfaces(content)
                surfaceDefinitionSource = (shell, content)
                cachedSurfaceDefinitionGeneration &+= 1
            }
            cachedSurfaceTable = table
        }
    }

    func surfaceDefinitionSnapshot(for shell: URL) -> (definitions: [Int: SerikoSurfaceDefinition], table: SurfaceTable?) {
        surfaceDefinitionLock.withLock {
            guard surfaceDefinitionSource?.shell == nil || surfaceDefinitionSource?.shell == shell else { return ([:], nil) }
            return (cachedSurfaceDefinitions, cachedSurfaceTable)
        }
    }
    let surfaceImageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    /// スコープごとの最新サーフェス要求。非同期ロード完了後に古い要求が表示を復活させないために使う。
    var surfaceRequestGenerationByScope: [Int: UInt64] = [:]
    /// バルーンが閉じてから OnSurfaceRestore を送るまでの秒数（SSP は 15 秒）。テストでは短くする。
    var surfaceRestoreDelay: TimeInterval = 15
    /// トークをバルーンに表示してから、まだ OnSurfaceRestore を送っていない。
    var surfaceRestorePending = false
    /// バルーンが閉じた後の OnSurfaceRestore 待ち。新しいトークの表示で取り消す。
    var surfaceRestoreTimer: Timer?
    var waitingForAnimation: Int? = nil  // Animation ID we're waiting for

    // Window management (used by Window extension)
    var windowMoves: [Int: WindowMove] = [:]
    var moveEpoch: UInt64 = 0
    var stickyWindowRelationships: [Int: Set<Int>] = [:] // Master scope -> follower scopes
    var stickyWindowOffsets: [Int: [Int: CGPoint]] = [:] // Master scope -> follower scope -> initial relative origin
    /// sticky 窓の親窓移動を見る didMove observer（Master scope -> token）。
    /// `removeObserver(_:name:object:)` はセレクタで区別できず、窓位置の保存・バルーン追従用の
    /// `characterWindowDidChangeFrame` の購読まで外してしまうため、sticky 用だけをトークンで解除する。
    var stickyWindowObservers: [Int: NSObjectProtocol] = [:]
    var windowZOrderScopes: [Int]? = nil // Persisted z-order group for windows created later
    var pendingWindowStateReasons: [Int: String] = [:] // Scope -> reason for the next minimize/restore notification
    var serikoScaleFactorsByScope: [Int: [Int: CGPoint]] = [:] // scope -> animationID -> x/y multiplier
    /// PROPERTY の animation.num 用。実行開始時の scope とIDを保持する。
    var activeAnimationIDsByScope: [Int: Set<Int>] = [:]
    /// 「出してすぐ消える」SERIKO 上書きアニメーションの合成状態（GhostManager+SerikoStamp）。
    let serikoStamps = SerikoStampState()
    /// `bind+runonce` が完了した最終フレームを保持している animation ID。
    /// サーフェスまたは dressup が変わるまで表示を残すために使う。
    var persistentSerikoAnimationIDsByScope: [Int: Set<Int>] = [:]
    /// 画面引き継ぎイベントの直前モニター状態（scopeごと）。
    /// displayIDをwire値と分離して保持し、同一形状のモニター間でも移動を検出する。
    var displayHandoverStates: [Int: DisplaySnapshot] = [:]
    /// 起動時のOnDisplayHandover(init)を同一scopeへ二重送信しないための集合。
    var sentInitialDisplayHandoverScopes: Set<Int> = []

    // Choice dialog state (used by System extension)
    struct PendingChoice {
        let title: String
        let action: ChoiceAction
        let pluginOrigin: Bool
        let originPluginID: String?
    }
    var pendingChoices: [PendingChoice] = []
    var choiceHasCancelOption: Bool = false
    var choiceTimeout: TimeInterval? = nil
    /// 選択肢タイムアウトの Reference0 に渡す、選択肢を含む実行中スクリプト。
    var choiceSourceScript: String = ""
    /// \* 指定（このスクリプトの選択肢をタイムアウトさせない）
    var choiceTimeoutDisabled: Bool = false
    /// バルーン本文に描いた `\q` 選択肢の番号（SSP 互換のインライン選択肢）。
    var inlineChoiceIndices: Set<Int> = []
    /// インライン選択肢の時間切れタイマー（`choiceTimeout`、`\*` で無効）。
    var inlineChoiceTimer: Timer?
    /// シェル descript.txt の `sakura.balloon.*` / `kero.balloon.*` / `charN.balloon.*`（offsetx/y・alignment）。
    var shellBalloonSettings: [String: String] = [:]
    var shellOverlapRatios: [String: Int] = [:]
    let overlapImageBounds = NSMapTable<NSImage, NSValue>.weakToStrongObjects()
    var shellDesktopAlignmentDescriptors: [String: String] = [:]
    /// 自動配置でバルーン窓を動かしている間は、その移動を「ユーザーが動かした位置」として保存しない。
    var isAutoPositioningBalloons = false
    var localEventTimers: [String: Timer] = [:]
    // Per-scope script settings reset at \e; keep the displayed talk's values
    // until its final waits and click continuations have actually completed.
    var pendingBalloonTimeouts: [Int: TimeInterval] = [:]
    /// Only one link or choice can be under the pointer in a given balloon.
    var hoveredAnchorsByScope: [Int: BalloonAnchorRange] = [:]
    var remoteEventTimers: [String: Timer] = [:]
    var pluginEventTimers: [String: Timer] = [:]
    /// オンラインマーカーのスコープ別アニメーションタイマー。
    var onlineMarkerTimers: [Int: Timer] = [:]
    /// `set,scaling` / `set,alpha` の時間変化をスコープ単位で管理する。
    /// 新しい指定が来たときは、古い補間を中断して最新の目標値へ切り替える。
    var visualEffectAnimationTimers: [String: Timer] = [:]
    /// \![execute,websocket,URL] で開いた WebSocket 接続（URL 文字列でキー）
    var webSockets: [String: GhostWebSocket] = [:]
    /// \![execute,http-stream*,URL] で開始した HTTP ストリーミング要求（URL 文字列でキー）。\![cancel,http,URL] で中断する。
    var httpStreamingTasks: [String: URLSessionDataTask] = [:]
    /// 同じゴーストから同一 URL への二重取得を、種類とイベント名を問わず抑止する。
    var httpRequestRunners: [String: HTTPDataTaskRunner] = [:]
    /// `\![execute,filewatch]` の監視（初回の監視開始時に作る）。
    var fileWatchRegistry: FileWatchRegistry?
    /// 再生中のスクリプトが SSTP など外部から送られたものか（`runTranslatedScript` で更新）。
    var currentPlaybackIsExternal = false
    var icalRequests: [String: UUID] = [:]
    /// URLドロップの実ダウンロードはゴースト単位で一件だけ実行し、終了まで delegate を保持する。
    var activeURLDropTransferID: UUID?
    var activeURLDropTask: URLSessionDownloadTask?
    var activeURLDropSession: URLSession?
    var activeURLDropDelegate: URLDropDownloadDelegate?
    /// `--sync` HTTP/RSS 要求が完了するまで SakuraScript を停止するための待機集合。
    var pendingHTTPWaits: Set<UUID> = []
    var selectModeActive: Bool = false
    var selectModeScope: Int = 0
    var selectModeName: String = "rect"
    var quickSessionEnabled: Bool = false
    var collisionModeActive: Bool = false
    var passiveModeActive: Bool = false
    var inductionModeActive: Bool = false
    var noUserBreakModeActive: Bool = false
    /// \t タイムクリティカルセクション中（スクリプトブレークまたは \e まで、マウス系イベント通知を抑止）
    var timeCriticalActive: Bool = false
    /// 他ゴーストのサーフェス変更を OnOtherSurfaceChange で受け取るか。
    /// `\![set,othersurfacechange,...]` の有効期間はゴーストのセッション中のみ。
    var observesOtherSurfaceChange: Bool = false

    struct PluginTalkNotificationContext {
        let script: String
        var reasons: Set<String>
        let eventID: String
        let references: [String]
        let securityLevel: PluginSecurityLevel
    }
    var pendingPluginTalkAfter: PluginTalkNotificationContext?
    var isEmittingPluginTalk = false
    var currentScriptIsPluginOrigin = false
    var sstpEventCommunicator: (any SSTPEventCommunicator)?
    /// 解析中の送信元。nobreak で複数の応答が並ぶため、配送先はタグごとに保持する。
    private var pluginScriptOriginID: String?
    var currentPluginID: String? { currentScriptIsPluginOrigin ? pluginScriptOriginID : nil }

    // 終了シーケンス管理（OnClose 応答再生 → \- → 終了確定）
    var isShuttingDown: Bool = false
    var awaitingTerminateReply: Bool = false
    var didFinalizeTermination: Bool = false
    var terminateAfterPlayback: Bool = false
    /// OnCloseAll を複数ゴーストへ送るアプリ終了シーケンスの完了通知。
    /// `\-` を含む応答でも NSApplication を先に終了させず、AppDelegate が全ゴーストの
    /// 応答再生完了を集約してから終了を確定する。
    var closeSequenceCompletion: (() -> Void)?
    /// OnDestroy の Reference0（UKADOC: リロード時のみ "reload"、通常終了は Reference なし）
    private var pendingDestroyReason: String?

    // OnOffscreen / OnOverlap の遷移検出用の直前状態（UKADOC Reference1 に渡す）。
    // nil = 未サンプル（初回 tick でベースラインを確立し、イベントは発火しない）
    var lastOffscreenRef0: String?
    var lastOverlapRef0: String?

    // Dressup configuration
    var dressupConfigurations: [DressupConfig] = []
    var dressupBindGroupsByScope: [Int: [Int: DressupBindGroupMeta]] = [:]
    var dressupDefaultsAppliedScopes: Set<Int> = []
    var dressupBindOptionsByScope: [Int: [String: DressupBindOptions]] = [:]
    var dressupMenuItemsByScope: [Int: [Int: Int]] = [:] // scope -> menuIndex -> bindgroupID

    enum ChoiceAction {
        case event(id: String, references: [String])
        case script(String)
    }

    /// 選択肢選択時に発火するイベントの仕様上の分岐。
    ///
    /// `On` で始まる ID は指定イベントを直接発火し、通常の ID は
    /// `OnChoiceSelectEx` でトークが返らなければ `OnChoiceSelect` を発火する。`script:` は
    /// SHIORI イベントを発火せず、指定された SakuraScript を実行する。
    enum ChoiceSelectionDispatch: Equatable {
        case directEvent(id: String, references: [String])
        case choiceEvents(label: String, choiceID: String, extendedReferences: [String])
        case script(String)
    }

    static func choiceSelectionDispatch(title: String, action: ChoiceAction) -> ChoiceSelectionDispatch {
        switch action {
        case .event(let id, let references):
            if id.hasPrefix("On") {
                return .directEvent(id: id, references: references)
            }
            return .choiceEvents(label: title, choiceID: id, extendedReferences: references)
        case .script(let script):
            return .script(script)
        }
    }

    // Dressup configuration types
    struct DressupConfig {
        let category: String
        let parts: [DressupPartBinding]
    }

    struct DressupPartBinding {
        let partName: String
        let surfaceID: Int
        let x: Int
        let y: Int
        let overlay: Bool
    }

    struct DressupBindGroupMeta: Equatable {
        let scope: Int
        let bindGroupID: Int
        let category: String
        let part: String
        let thumbnail: String?
        let isDefault: Bool
        var additionalAnimationIDs: [Int] = []
    }

    /// MAYUNA の `*.bindoption*.group` に対応するカテゴリ単位の制約。
    /// 未知のオプションも通知情報から失わないが、状態遷移に影響するのは
    /// UKADOC で定義されている `mustselect` と `multiple` のみ。
    struct DressupBindOptions: Equatable {
        let options: [String]

        init(options: [String]) {
            var normalized: [String] = []
            for option in options {
                let value = option.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !value.isEmpty, !normalized.contains(value) else { continue }
                normalized.append(value)
            }
            self.options = normalized
        }

        var mustSelect: Bool { options.contains("mustselect") }
        var allowsMultiple: Bool { options.contains("multiple") }
        var serialized: String { options.joined(separator: ",") }
    }

    // MARK: - Initialization

    init(ghostURL: URL) {
        // NSWindow 生成や WindowCommandStorage 等の共有 static 状態をロックなしで触るため、
        // メインスレッド専用。別スレッドで生成するとヒープ破壊として遅れて表面化する。
        assert(Thread.isMainThread, "GhostManager must be created on the main thread")
        self.ghostURL = ghostURL
        super.init()
        self.sakuraEngine.delegate = self
        // `\![set,property,...]` は sakuraEngine.propertyManager 経由で書き込まれる。
        // デフォルトの SakuraScriptEngine() は独立した PropertyManager インスタンスを持つため、
        // ここで PropertyManager.shared に差し替えないと、SSTPDispatcher/ResourceBridge 等
        // 他の全読み取り経路（.shared 参照）から SET した値が一切見えなくなる。
        self.sakuraEngine.propertyManager = PropertyManager.shared
        PropertyManager.shared.bindCurrentGhostRuntime(self)

        // Load saved username into environment expander
        if let username = resourceManager.username {
            sakuraEngine.envExpander.username = username
        }
        
        // Load persistent character names
        loadPersistentCharacterNames()
        
        // Setup animation engine callbacks
        setupAnimationCallbacks()

        // Load dressup configuration
        loadDressupConfiguration()

        // Setup screen change observer for desktop alignment
        setupScreenChangeObserver()
    }

    deinit {
        removeScreenChangeObserver()
        // Swift Testing/Task の所有権解放はバックグラウンドスレッドで起こり得る。
        // deinit から AppKit の停止処理を呼ぶと、stopAllVideos() などがメインキューへ
        // self の weak capture を登録する途中で objc_initWeak が abort するため、
        // UI を含む終了処理は明示的な shutdown() に限定する。
        // メインスレッドでの解放時だけは、従来どおり最後の保険として実行する。
        if Thread.isMainThread {
            shutdown()
        } else {
            // deinit はバックグラウンドスレッドでも起こり得るため、状態プロパティを
            // 書き換えず、保持している URLSession だけを停止する。
            activeURLDropTask?.cancel()
            activeURLDropSession?.invalidateAndCancel()
        }
    }

    /// NotificationCenter の block observer は `removeObserver(self)` では解除されないため、
    /// ゴースト単位で保持したトークンを明示的に破棄する。
    func removeScreenChangeObserver() {
        guard let observer = screenChangeObserver else { return }
        NotificationCenter.default.removeObserver(observer)
        screenChangeObserver = nil
    }

    /// `currentghost.scope(ID).scaling` が返す実効倍率を、SET/SERIKO 後の ViewModel から組み立てる。
    /// 単一倍率時は百分率を返し、非等方倍率時は横・縦をカンマ区切りで保持する。
    func propertyScopeScaling(for scope: Int) -> String? {
        guard let viewModel = characterViewModels[scope] else { return nil }
        return Self.propertyScalingValue(x: viewModel.scaleX, y: viewModel.scaleY)
    }

    /// `currentghost.scope(ID).*` のうち、実行中状態を持つプロパティを返す。
    /// 静的な PropertyProvider のスナップショットでは、サーフェス切替やアニメーション開始後の
    /// 値を返せないため、ここから CharacterViewModel / 実行中アニメーションを直接参照する。
    func propertyScopeValue(for scope: Int, property: String) -> String? {
        switch property {
        case "surface.num":
            guard let viewModel = characterViewModels[scope] else { return nil }
            return String(viewModel.currentSurfaceID)
        case "animation.num":
            var activeIDs = activeAnimationIDsByScope[scope] ?? []
            // 自動発火や旧AnimationEngineの完了通知前でも、現在の実状態を反映する。
            if scope == currentScope {
                activeIDs.formUnion(serikoExecutor.activeAnimations.keys)
                activeIDs.formUnion(animationEngine.activeAnimationIDs)
            }
            return activeIDs.sorted().map(String.init).joined(separator: ",")
        case "scaling":
            return propertyScopeScaling(for: scope)
        case "rect":
            // 窓の矩形を「左,上,右,下」で返す。座標は主画面の左上を原点とする下向きのスクリーン座標。
            guard let frame = characterWindows[scope]?.frame else { return nil }
            return Self.propertyRectValue(frame: frame,
                                          primaryScreenHeight: NSScreen.screens.first?.frame.height ?? frame.maxY)
        default:
            return nil
        }
    }

    static func propertyRectValue(frame: CGRect, primaryScreenHeight: CGFloat) -> String {
        let left = Int(frame.minX.rounded())
        let top = Int((primaryScreenHeight - frame.maxY).rounded())
        let right = left + Int(frame.width.rounded())
        let bottom = top + Int(frame.height.rounded())
        return "\(left),\(top),\(right),\(bottom)"
    }

    /// `currentghost.scope(ID).surface.num` / `animation.num` のSETを実ランタイムへ反映する。
    @discardableResult
    func setPropertyScopeValue(for scope: Int, property: String, value: String) -> Bool {
        applyScopePropertySideEffect(
            key: "currentghost.scope(\(scope)).\(property)",
            value: value
        )
    }

    /// `currentghost.balloon.scope(ID).scaling` が返す実効倍率を、表示中バルーンから読む。
    func propertyBalloonScopeScaling(for scope: Int) -> String? {
        guard let viewModel = balloonViewModels[scope] else { return nil }
        return Self.propertyScalingValue(x: viewModel.scaleX, y: viewModel.scaleY)
    }

    private static func propertyScalingValue(x: Double, y: Double) -> String? {
        guard x.isFinite, y.isFinite else { return nil }
        let xPercent = x * 100.0
        let yPercent = y * 100.0
        if x == y {
            return String(xPercent)
        }
        return "\(xPercent),\(yPercent)"
    }
    
    // MARK: - Character Name Persistence
    
    func loadPersistentCharacterNames() {
        let defaults = sessionDefaults
        
        if let savedSakuraName = defaults.string(forKey: "OurinSakuraName") {
            sakuraEngine.envExpander.selfname = savedSakuraName
            Log.debug("[GhostManager] Loaded sakura name: \(savedSakuraName)")
        }
        
        if let savedKeroName = defaults.string(forKey: "OurinKeroName") {
            sakuraEngine.envExpander.keroname = savedKeroName
            Log.debug("[GhostManager] Loaded kero name: \(savedKeroName)")
        }
    }
    
    /// descript.txt の `sakura.name` / `kero.name` を `%selfname` / `%keroname` に反映する。
    /// OnBoot / OnFirstBoot の応答は OnNotifySelfInfo による保存値の更新より先に展開されるため、
    /// 保存値（初回は未設定、別ゴーストの後は前回の名前）ではなく、このゴースト自身の名前を先に設定する。
    /// UserDefaults の共有キーには書き込まない（ゴースト別の値で他ゴーストの保存値を上書きしない）。
    func applyCharacterNames(from config: GhostConfiguration) {
        sakuraEngine.envExpander.selfname = config.sakuraName
        sakuraEngine.envExpander.keroname = config.keroName ?? ""
    }

    func loadDressupConfiguration() {
        dressupConfigurations.removeAll()
        dressupDefaultsAppliedScopes.removeAll()
        dressupBindGroupsByScope.removeAll()
        dressupBindOptionsByScope.removeAll()
        dressupMenuItemsByScope.removeAll()
        surfaceTransparencyMode = .legacy
        var alignmentDescriptors: [String: String] = [:]
        var ratios: [String: Int] = [:]
        defer {
            if Thread.isMainThread {
                shellOverlapRatios = ratios
                shellDesktopAlignmentDescriptors = alignmentDescriptors
            } else {
                DispatchQueue.main.async { [weak self, alignmentDescriptors, ratios] in
                    self?.shellOverlapRatios = ratios
                    self?.shellDesktopAlignmentDescriptors = alignmentDescriptors
                }
            }
        }
        // Load dressup configuration from shell descript.txt
        guard let shellPath = loadShellPath() else { return }
        let descriptPath = shellPath.appendingPathComponent("descript.txt")

        let content = (try? Data(contentsOf: descriptPath)).flatMap(EncodingAdapter.decodeTextDefinition)

        guard let fileContent = content else {
            Log.debug("[GhostManager] Failed to load shell descript.txt")
            return
        }

        let shellDescriptor = LegacyDescriptor.parseDictionary(fileContent)
        surfaceTransparencyMode = SurfaceTransparencyMode.parse(shellDescriptor["seriko.use_self_alpha"])
        shellBalloonSettings = shellDescriptor.filter { $0.key.lowercased().contains(".balloon.") }
        applyShellBalloonEdits()
        ratios = GhostConfiguration.overlapRatios(from: shellDescriptor)
        alignmentDescriptors = shellDescriptor.filter {
            $0.key == "seriko.alignmenttodesktop" || $0.key.hasSuffix(".seriko.alignmenttodesktop")
        }

        let parsed = Self.parseDressupMetadata(content: fileContent)
        let partsByCategory = parsed.partsByCategory

        if partsByCategory.isEmpty {
            Log.debug("[GhostManager] No dressup configuration found in descript.txt")
        } else {
            let configs = partsByCategory
                .map { DressupConfig(category: $0.key, parts: $0.value) }
                .sorted { $0.category < $1.category }
            dressupConfigurations.append(contentsOf: configs)
            let totalParts = configs.reduce(0) { $0 + $1.parts.count }
            Log.debug("[GhostManager] Dressup configuration loaded: categories=\(configs.count), parts=\(totalParts)")
        }

        for (scope, groups) in parsed.bindGroupNameByScope {
            for (id, groupValue) in groups {
                let meta = DressupBindGroupMeta(
                    scope: scope,
                    bindGroupID: id,
                    category: groupValue.category,
                    part: groupValue.part,
                    thumbnail: groupValue.thumbnail,
                    isDefault: parsed.bindGroupDefaultByScope[scope]?[id] ?? false,
                    additionalAnimationIDs: parsed.bindGroupAddIDsByScope[scope]?[id] ?? []
                )
                dressupBindGroupsByScope[scope, default: [:]][id] = meta
            }
        }
        dressupBindOptionsByScope = parsed.bindOptionsByScope
        dressupMenuItemsByScope = parsed.menuItemsByScope
    }

    static func parseDressupMetadata(content: String) -> (
        partsByCategory: [String: [DressupPartBinding]],
        bindGroupNameByScope: [Int: [Int: (category: String, part: String, thumbnail: String?)]],
        bindGroupDefaultByScope: [Int: [Int: Bool]],
        bindGroupAddIDsByScope: [Int: [Int: [Int]]],
        bindOptionsByScope: [Int: [String: DressupBindOptions]],
        menuItemsByScope: [Int: [Int: Int]]
    ) {
        var partsByCategory: [String: [DressupPartBinding]] = [:]
        var bindGroupNameByScope: [Int: [Int: (category: String, part: String, thumbnail: String?)]] = [:]
        var bindGroupDefaultByScope: [Int: [Int: Bool]] = [:]
        var bindGroupAddIDsByScope: [Int: [Int: [Int]]] = [:]
        var bindOptionsByScope: [Int: [String: DressupBindOptions]] = [:]
        var menuItemsByScope: [Int: [Int: Int]] = [:]

        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            guard !trimmedLine.isEmpty, !trimmedLine.hasPrefix("//") else { continue }

            if trimmedLine.lowercased().hasPrefix("dressup,") {
                let components = trimmedLine.split(separator: ",", maxSplits: 5)
                if components.count >= 4 {
                    let category = String(components[1]).trimmingCharacters(in: .whitespaces)
                    let partName = String(components[2]).trimmingCharacters(in: .whitespaces)
                    let surfaceID = Int(components[3]) ?? 0
                    let x = components.count >= 5 ? Int(components[4]) ?? 0 : 0
                    let y = components.count >= 6 ? Int(components[5]) ?? 0 : 0

                    let binding = DressupPartBinding(
                        partName: partName,
                        surfaceID: surfaceID,
                        x: x,
                        y: y,
                        overlay: true
                    )
                    partsByCategory[category, default: []].append(binding)
                }
                continue
            }

            let segments = trimmedLine.split(separator: ",", maxSplits: 1).map(String.init)
            guard !segments.isEmpty else { continue }
            let key = segments[0].trimmingCharacters(in: .whitespaces)
            let value = segments.count > 1 ? segments[1].trimmingCharacters(in: .whitespaces) : ""

            if let parsed = parseBindGroupNameKey(key) {
                let fields = value.split(separator: ",", maxSplits: 2).map { String($0).trimmingCharacters(in: .whitespaces) }
                if fields.count >= 2 {
                    let thumbnail = fields.count >= 3 && !fields[2].isEmpty ? fields[2] : nil
                    bindGroupNameByScope[parsed.scope, default: [:]][parsed.bindGroupID] = (
                        category: fields[0],
                        part: fields[1],
                        thumbnail: thumbnail
                    )
                }
                continue
            }

            if let parsed = parseBindGroupDefaultKey(key) {
                let flag = value == "1" || value.lowercased() == "true"
                bindGroupDefaultByScope[parsed.scope, default: [:]][parsed.bindGroupID] = flag
                continue
            }

            if key.lowercased().hasSuffix(".addid"),
               let parsed = parseBindGroupDefaultKey(String(key.dropLast(6)) + ".default") {
                let ids = value.split(separator: ",").compactMap {
                    Int($0.trimmingCharacters(in: .whitespaces))
                }
                // シェルによっては同じ addid キーをアニメーションごとに繰り返す。
                bindGroupAddIDsByScope[parsed.scope, default: [:]][parsed.bindGroupID, default: []] += ids
                continue
            }

            if let parsed = parseBindOptionGroupKey(key) {
                let fields = value.split(separator: ",", maxSplits: 1).map {
                    String($0).trimmingCharacters(in: .whitespaces)
                }
                guard let category = fields.first, !category.isEmpty else { continue }
                let optionValues = fields.dropFirst().flatMap { field in
                    field.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
                }
                bindOptionsByScope[parsed, default: [:]][category] = DressupBindOptions(options: optionValues)
                continue
            }

            if let parsed = parseMenuItemKey(key), let bindID = Int(value) {
                menuItemsByScope[parsed.scope, default: [:]][parsed.menuIndex] = bindID
            }
        }

        return (partsByCategory, bindGroupNameByScope, bindGroupDefaultByScope, bindGroupAddIDsByScope, bindOptionsByScope, menuItemsByScope)
    }

    private static func parseBindGroupNameKey(_ key: String) -> (scope: Int, bindGroupID: Int)? {
        guard let regex = try? NSRegularExpression(pattern: #"^(sakura|kero|char\d+)\.bindgroup(\d+)\.name$"#, options: [.caseInsensitive]) else {
            return nil
        }
        let nsKey = key as NSString
        guard let match = regex.firstMatch(in: key, range: NSRange(location: 0, length: nsKey.length)),
              let scopeRange = Range(match.range(at: 1), in: key),
              let idRange = Range(match.range(at: 2), in: key),
              let bindGroupID = Int(key[idRange]) else {
            return nil
        }
        return (scopeTokenToID(String(key[scopeRange])), bindGroupID)
    }

    private static func parseBindGroupDefaultKey(_ key: String) -> (scope: Int, bindGroupID: Int)? {
        guard let regex = try? NSRegularExpression(pattern: #"^(sakura|kero|char\d+)\.bindgroup(\d+)\.default$"#, options: [.caseInsensitive]) else {
            return nil
        }
        let nsKey = key as NSString
        guard let match = regex.firstMatch(in: key, range: NSRange(location: 0, length: nsKey.length)),
              let scopeRange = Range(match.range(at: 1), in: key),
              let idRange = Range(match.range(at: 2), in: key),
              let bindGroupID = Int(key[idRange]) else {
            return nil
        }
        return (scopeTokenToID(String(key[scopeRange])), bindGroupID)
    }

    private static func parseBindOptionGroupKey(_ key: String) -> Int? {
        guard let regex = try? NSRegularExpression(
            pattern: #"^(sakura|kero|char\d+)\.bindoption\d*\.group$"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let nsKey = key as NSString
        guard let match = regex.firstMatch(in: key, range: NSRange(location: 0, length: nsKey.length)),
              let scopeRange = Range(match.range(at: 1), in: key) else {
            return nil
        }
        return (scopeTokenToID(String(key[scopeRange])))
    }

    private static func parseMenuItemKey(_ key: String) -> (scope: Int, menuIndex: Int)? {
        guard let regex = try? NSRegularExpression(pattern: #"^(sakura|kero|char\d+)\.menuitem(\d+)$"#, options: [.caseInsensitive]) else {
            return nil
        }
        let nsKey = key as NSString
        guard let match = regex.firstMatch(in: key, range: NSRange(location: 0, length: nsKey.length)),
              let scopeRange = Range(match.range(at: 1), in: key),
              let indexRange = Range(match.range(at: 2), in: key),
              let menuIndex = Int(key[indexRange]) else {
            return nil
        }
        return (scopeTokenToID(String(key[scopeRange])), menuIndex)
    }

    private static func scopeTokenToID(_ token: String) -> Int {
        let lowered = token.lowercased()
        if lowered == "sakura" { return 0 }
        if lowered == "kero" { return 1 }
        if lowered.hasPrefix("char"), let value = Int(lowered.dropFirst(4)) {
            return value
        }
        return 0
    }
    
    func saveCharacterNames(sakuraName: String, keroName: String?) {
        let defaults = sessionDefaults
        defaults.set(sakuraName, forKey: "OurinSakuraName")
        if let kero = keroName {
            defaults.set(kero, forKey: "OurinKeroName")
        }
        if let config = ghostConfig {
            // OnNotifySelfInfo は全セッションへ配られるため、他ゴーストの名前で自分の値を上書きしない。
            applyCharacterNames(from: config)
        } else {
            sakuraEngine.envExpander.selfname = sakuraName
            if let kero = keroName {
                sakuraEngine.envExpander.keroname = kero
            }
        }
        Log.debug("[GhostManager] Saved character names - Sakura: \(sakuraName), Kero: \(keroName ?? "none")")
    }

    // MARK: - Public API

    /// descript.txtのSHIORI指定から、実装言語に依存しないロード入力を作る。
    /// YAYA の設定があれば辞書用の基準を用意し、モジュールの検索基準は保持する。
    func makeShioriLoadContext(moduleName: String, ghostRoot: URL) -> ShioriRuntimeLoadContext {
        let communication = ShioriCommunicationOptions(
            version: ghostConfig?.shioriVersion,
            encoding: ghostConfig?.shioriEncoding,
            forceEncoding: ghostConfig?.shioriForceEncoding,
            escapeUnknown: ghostConfig?.shioriEscapeUnknown ?? false,
            cache: ghostConfig?.shioriCache ?? false
        )
        let context = ShioriRuntimeLoadContext(
            ghostURL: ghostURL,
            ghostRoot: ghostRoot,
            moduleName: moduleName,
            nativeModuleOverride: ShioriRuntimeFactory.usesNativeOverride(moduleName: moduleName, configuration: ghostConfig),
            communication: communication
        )
        return context.nativeModuleOverride ? context : prepareYayaDictionaries(context)
    }

    /// SSP はゴーストごとに ghost/master/profile を作って設定を置く。辞書にはそれがある前提で
    /// ファイルを置くものがある（Taromati2 の PROFILE_PATH）ので、SHIORI を読む前に用意する。
    static func prepareProfileDirectory(ghostRoot: URL) {
        let profile = ghostRoot.appendingPathComponent("profile", isDirectory: true)
        guard FileManager.default.fileExists(atPath: ghostRoot.path) else { return }
        do {
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        } catch {
            Log.info("[GhostManager] Could not create profile folder: \(error.localizedDescription)")
        }
    }

    /// 共通Factoryとload(context:)を通じてSHIORIを生成・ロードする。
    func createLoadedShioriRuntime(moduleName: String, ghostRoot: URL, isReload: Bool = false,
                                   initialized: (ShioriRuntimeResponse?) -> Void = { _ in }) -> GhostShioriRuntime? {
        let context = makeShioriLoadContext(moduleName: moduleName, ghostRoot: ghostRoot)
        guard let runtime = ShioriRuntimeFactory.makeRuntime(context: context) else {
            Log.info("[GhostManager] Failed to create SHIORI runtime for \(moduleName)")
            return nil
        }
        runtime.resourceManager = resourceManager
        guard runtime.load(context: context) else {
            Log.info("[GhostManager] Failed to load SHIORI runtime: \(moduleName)")
            runtime.unload()
            return nil
        }
        // The runtime must finish its initialization notification before it receives boot events.
        let initialization = runtime.request(
            method: "NOTIFY",
            id: EventID.OnInitialize.rawValue,
            headers: ShioriSecurityContext.local.shioriHeaders(),
            refs: isReload ? ["reload"] : [],
            timeout: 2.0
        )
        guard runtime.isLoaded else {
            Log.info("[GhostManager] SHIORI transport closed during initialization: \(moduleName)")
            runtime.unload()
            return nil
        }
        initialized(initialization)
        return runtime
    }

    static func notifyShioriDestruction(_ runtime: GhostShioriRuntime, reason: String?) {
        _ = runtime.request(
            method: "NOTIFY",
            id: EventID.OnDestroy.rawValue,
            headers: ShioriSecurityContext.local.shioriHeaders(),
            refs: reason.map { [$0] } ?? [],
            timeout: 1.0
        )
    }

    func start(
        bootRequest: GhostBootRequest? = nil,
        bootRecovery: GhostBootRecovery? = nil,
        completion: ((GhostManager, GhostBootResult) -> Void)? = nil
    ) {
        Log.info("[GhostManager] start() called for ghost at: \(ghostURL.path)")
        bootCompletion = completion
        pendingBootResult = nil
        setupWindows()
        setupRightClickMenu()
        Log.debug("[GhostManager] Windows setup complete")

        // Load the initial real surface immediately when the shell asset is available.
        DispatchQueue.main.async {
            self.updateSurface(id: 0)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let ghostRoot = self.ghostURL.appendingPathComponent("ghost/master", isDirectory: true)
            Log.debug("[GhostManager] Ghost root: \(ghostRoot.path)")
            Self.prepareProfileDirectory(ghostRoot: ghostRoot)
            // Load ghost configuration from descript.txt
            if let config = GhostConfiguration.load(from: ghostRoot) {
                self.ghostConfig = config
                self.activeShellName = config.defaultShellDirectory.isEmpty ? "master" : config.defaultShellDirectory
                // OnBoot / OnFirstBoot の応答の %selfname / %keroname は OnNotifySelfInfo より先に展開される。
                self.applyCharacterNames(from: config)
                DispatchQueue.main.async {
                    AppDelegate.resolve()?.recordActiveGhostForCrashRecovery(name: config.name, manager: self)
                }
                self.reloadMakotoTranslators()
                self.loadDressupConfiguration()
                Log.info("[GhostManager] Loaded ghost configuration: \(config.name)")
                Log.debug("[GhostManager]   - Sakura: \(config.sakuraName), Kero: \(config.keroName ?? "none")")
                Log.debug("[GhostManager]   - SHIORI: \(config.shiori)")
                Log.debug("[GhostManager]   - Default shell: \(config.defaultShellDirectory)")

                // Apply configuration settings to environment
                self.applyGhostConfiguration(config, ghostRoot: ghostRoot)
                DispatchQueue.main.async {
                    self.applyDefaultDressupBindings(for: self.currentScope)
                }
                
                // Initialization notifies (hwnd, capability, OnNotifySelfInfo etc.)
                // are sent later after EventBridge registration and window creation.
            } else {
                Log.info("[GhostManager] Failed to load ghost configuration from descript.txt")
            }

            // Resolve the selection on the same thread as live balloon changes.
            // This also keeps the session's base directory and the initial
            // AppKit view models in sync before OnNotifySelfInfo is sent.
            DispatchQueue.main.sync {
                _ = self.loadStartupBalloon()
            }

            let moduleName = ShioriRuntimeFactory.moduleName(for: self.ghostConfig)
            Log.info("[GhostManager] Loading configured SHIORI: \(moduleName)")
            let loadStart = Date()
            let context = self.makeShioriLoadContext(moduleName: moduleName, ghostRoot: ghostRoot)
            let appDelegate: AppDelegate? = Thread.isMainThread
                ? AppDelegate.resolve()
                : DispatchQueue.main.sync { AppDelegate.resolve() }
            let cachedRuntime = appDelegate?.shioriRuntimeCache.take(context: context)
            let isReload = bootRequest?.isReload == true
            let runtime: GhostShioriRuntime
            var initialization: ShioriRuntimeResponse?
            if let cachedRuntime, !isReload {
                runtime = cachedRuntime
                runtime.resourceManager = self.resourceManager
                _ = runtime.request(
                    method: "NOTIFY",
                    id: "OnCacheRestore",
                    headers: ["Charset": "UTF-8", "SecurityLevel": "local", "Sender": "Ourin"],
                    refs: [],
                    timeout: 1.0
                )
                Log.info("[GhostManager] Restored cached SHIORI runtime: \(moduleName)")
            } else {
                if let cachedRuntime {
                    Self.notifyShioriDestruction(cachedRuntime, reason: "reload")
                    cachedRuntime.unload()
                }
                guard let loaded = self.createLoadedShioriRuntime(
                    moduleName: moduleName, ghostRoot: ghostRoot, isReload: isReload,
                    initialized: { initialization = $0 }
                ) else {
                    DispatchQueue.main.async {
                        self.finishBootIfNeeded(with: GhostBootResult(
                            eventID: bootRequest?.eventID.rawValue ?? "",
                            script: "",
                            shellName: self.activeShellName,
                            succeeded: false
                        ))
                    }
                    return
                }
                runtime = loaded
            }
            let loadTime = Date().timeIntervalSince(loadStart)
            Log.debug("[GhostManager] SHIORI load complete (kind=\(runtime.kind.rawValue)) in \(String(format: "%.2f", loadTime))s")

            // load成功後にだけ保持・イベント登録する。失敗したruntimeを配送先に残さない。
            let previousBootCount: Int? = DispatchQueue.main.sync {
                guard !self.didShutdown else { return nil }
                self.shioriRuntime = runtime
                self.yayaAdapter = runtime as? YayaAdapter
                self.eventToken = EventBridge.shared.register(runtime: runtime, ghostManager: self)
                self.emitInitialDisplayHandoverEvents()
                self.initializeKeyboardGamepad(initialization)
                let defaults = self.sessionDefaults
                let total = defaults.integer(forKey: "OurinBootCount")
                defaults.set(total + 1, forKey: "OurinBootCount")
                guard let config = self.ghostConfig else { return total }
                let previous = self.usageStore.beginSession(
                    identifier: self.ghostURL.standardizedFileURL.path,
                    name: config.name,
                    sakuraname: config.sakuraName,
                    keroname: config.keroName ?? ""
                )
                self.usageSessionStarted = true
                // Preserve the explicit first-start reset after a successful vanish.
                return total == 0 ? 0 : previous
            }
            guard let bootCount = previousBootCount else {
                Self.notifyShioriDestruction(runtime, reason: nil)
                runtime.unload()
                return
            }

            // Start EventBridge immediately after OnBoot load (dictionary loading completed).
            // 実ゴーストのロード完了をシステムイベント有効化の唯一の集約点とし、標準の自動イベント
            // （タイマー/入力/スリープ/ディスプレイ等）をここで有効にする。以前は既定 false のため、
            // 名前入力ダイアログ経路（GhostManager+Display）を通らないと自動イベントが queue のみに
            // 留まる経路があった。テスト時のみ副作用を避けるため明示的に無効化する。
            let enableAutoEvents = !GhostManager.isRunningUnderTests
            Log.info("[GhostManager] Starting EventBridge after OnBoot load (autoEvents=\(enableAutoEvents))")
            // SSP は basewareversion・OnNotifySelfInfo などの起動時通知を OnBoot より前に送り、
            // ゴーストは OnBoot の中でその値（ベースウェア名、現在のシェル名など）を使う。
            // 配送先の登録は済んでいるので、起動イベントの前にここで同期的に送る。
            DispatchQueue.main.sync {
                guard !self.didShutdown else { return }
                self.startEventBridgeIfNeeded(enableAutoEvents: enableAutoEvents)
                if let config = self.ghostConfig {
                    self.sendInitializationNotifies(config: config)
                }
            }

            // Request the boot script with a timeout; keep the already loaded surface visible meanwhile.
            Log.info("[GhostManager] Requesting boot script (initial lifecycle event/OnFirstBoot/OnBoot)...")
            let sem = DispatchSemaphore(value: 0)

            DispatchQueue.global(qos: .userInitiated).async {
                let result = self.obtainBootScript(
                    using: runtime,
                    bootCount: bootCount,
                    initialRequest: bootRequest,
                    bootRecovery: bootRecovery
                )
                if let result {
                    let trimmed = result.script.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        // A boot script can include private dialogue or a URL with credentials.
                        NSLog("[GhostManager] Boot script resolved (len=\(trimmed.count))")
                        DispatchQueue.main.async {
                            self.pendingBootResult = GhostBootResult(
                                eventID: result.eventID,
                                script: trimmed,
                                shellName: result.shellName,
                                succeeded: true
                            )
                            self.runScript(trimmed, translationContext: .init(eventID: result.eventID))
                        }
                    } else {
                        NSLog("[GhostManager] Boot script is whitespace-only after trim; skipping display")
                        DispatchQueue.main.async {
                            self.finishBootIfNeeded(with: result)
                        }
                    }
                } else {
                    DispatchQueue.main.async {
                        self.finishBootIfNeeded(with: GhostBootResult(
                            eventID: bootRequest?.eventID.rawValue ?? "",
                            script: "",
                            shellName: self.activeShellName,
                            succeeded: true
                        ))
                    }
                }
                sem.signal()
            }

            // If OnBoot takes too long, just wait - EventBridge is already started
            let timeout: DispatchTime = .now() + .seconds(5)
            if sem.wait(timeout: timeout) == .timedOut {
                Log.info("[GhostManager] OnBoot timed out (5s). EventBridge already running; keeping the current surface.")
            }

            // 起動スクリプトで作られた窓を含めて、窓ハンドルだけを通知し直す。
            DispatchQueue.main.async {
                guard !self.didShutdown else { return }
                self.sendWindowHandleNotify()
                NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
            }
        }
    }

    /// 起動済みゴーストへ、呼出し／切替の初期ライフサイクル GET を送る。
    ///
    /// 追加起動と同じ `OnGhostCalled` / `OnGhostChanged` → `OnBoot` のフォールバックを
    /// 使うが、既存ゴーストは「新規起動」として扱わない。返答スクリプトの再生完了後に
    /// completion を呼ぶため、`OnGhostCallComplete` 等の後続イベントを順序保証できる。
    func requestLifecycleEvent(
        _ request: GhostBootRequest,
        completion: @escaping (GhostManager, GhostBootResult) -> Void
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.requestLifecycleEvent(request, completion: completion)
            }
            return
        }

        bootCompletion = completion
        pendingBootResult = nil
        guard let runtime = shioriRuntime else {
            finishBootIfNeeded(with: GhostBootResult(
                eventID: request.eventID.rawValue,
                script: "",
                shellName: activeShellName,
                succeeded: false,
                isNewBoot: false
            ))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result = self.obtainBootScript(
                using: runtime,
                bootCount: 1,
                initialRequest: request,
                bootRecovery: nil
            )
            DispatchQueue.main.async {
                let existingResult = GhostBootResult(
                    eventID: result?.eventID ?? request.eventID.rawValue,
                    script: result?.script ?? "",
                    shellName: result?.shellName ?? self.activeShellName,
                    succeeded: true,
                    isNewBoot: false
                )
                let trimmed = existingResult.script.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.finishBootIfNeeded(with: existingResult)
                    return
                }
                self.pendingBootResult = existingResult
                self.runScript(trimmed, translationContext: .init(eventID: existingResult.eventID))
            }
        }
    }

    @discardableResult
    func shutdown(preserveRuntimeForCache: Bool = false) -> CachedRuntime? {
        guard !didShutdown else { return nil }
        didShutdown = true
        discardPlayback()
        surfaceRequestGenerationByScope.removeAll()
        // 開いたままの入力ボックスは、結果のイベントを送らずに閉じる。
        activeInputDialogs.forEach { $0.dismiss() }
        cancelActiveURLDropDownload()
        cancelAllHTTPRequests()
        for socket in Array(webSockets.values) { socket.close(normal: false) }
        discardWindowMoves()
        fileWatchRegistry?.cancelAll()
        fileWatchRegistry = nil
        osuwariTracker?.stop()
        vanishSelectedSourceScript = nil
        vanishSelectedDisplayScript = nil
        vanishSelectedCompletion = nil
        vanishLastClickAt = nil
        vanishLastClickScope = nil
        if usageSessionStarted {
            usageStore.endSession(identifier: ghostURL.standardizedFileURL.path)
            usageSessionStarted = false
        }
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
        removeScreenChangeObserver()
        removeStickyWindowObservers()
        NotificationCenter.default.removeObserver(self)
        if let config = ghostConfig,
           let dispatcher = AppDelegate.resolve()?.pluginDispatcher {
            dispatcher.onGhostExit(
                windows: characterWindows.sorted(by: { $0.key < $1.key }).map { $0.value },
                ghostName: config.name,
                shellName: activeShellName,
                ghostID: fmoID,
                path: ghostURL.path
            )
        }
        for timer in localEventTimers.values {
            timer.invalidate()
        }
        localEventTimers.removeAll()
        hoveredAnchorsByScope.removeAll()
        cancelSurfaceRestoreTimer()
        surfaceRestorePending = false
        for timer in remoteEventTimers.values {
            timer.invalidate()
        }
        remoteEventTimers.removeAll()
        for timer in pluginEventTimers.values {
            timer.invalidate()
        }
        pluginEventTimers.removeAll()
        for timer in onlineMarkerTimers.values {
            timer.invalidate()
        }
        onlineMarkerTimers.removeAll()
        for timer in visualEffectAnimationTimers.values {
            timer.invalidate()
        }
        visualEffectAnimationTimers.removeAll()
        taskTrayAnimationTimer?.invalidate()
        taskTrayAnimationTimer = nil
        if let taskTrayStatusItem {
            NSStatusBar.system.removeStatusItem(taskTrayStatusItem)
            self.taskTrayStatusItem = nil
        }
        balloonTextCancellables.removeAll()
        for viewModel in balloonViewModels.values {
            viewModel.onlineModeActive = false
            viewModel.onlineMarkerIndex = 0
        }
        shutdownSerikoLoop()
        stopAllImportedSurfaceAnimations()
        stopAllAnimAddSurfaceAnimations()
        for window in Array(characterWindows.values) + Array(balloonWindows.values) {
            closeOwnedWindow(window)
        }
        if let surfaceTestWindow { closeOwnedWindow(surfaceTestWindow) }
        surfaceTestWindow = nil
        teachBoxProgrammaticClose = true
        for dialog in scriptTextDialogs { dialog.dismiss() }
        for w in utilityWindows.values {
            w.orderOut(nil)
            closeOwnedWindow(w)
        }
        utilityWindows.removeAll()
        clearBacklog()
        teachBoxTextField = nil
        teachBoxProgrammaticClose = false
        characterWindows.removeAll()
        balloonWindows.removeAll()
        stopAllVideos()
        // AVSpeechSynthesizer の状態参照自体が内部の Default QoS 処理を待つことがある。
        // `\__v` を一度も有効化していないゴーストの終了では問い合わせ不要であり、
        // UI/テストスレッドから不要な priority inversion を発生させない。
        if voiceSynthesisEnabled || localSpeech?.isBusy == true {
            stopSpeechSynthesis()
        }
        // OnDestroy（NOTIFY、UKADOC）: SHIORI unload の直前に対象ゴーストへのみ直接送信する。
        // EventBridge.notify は autoEventsEnabled=false 時にキュー滞留し、全セッションへ
        // ブロードキャストされるためここでは使わない（OnClose と同じ直接送信の流儀）。
        let runtimeToCache = preserveRuntimeForCache && pendingDestroyReason == nil && ghostConfig?.shioriCache == true
            ? shioriRuntime : nil
        let cached: CachedRuntime?
        if let runtime = runtimeToCache {
            sendKeyboardGamepad(keyboardGamepad.releaseAll())
            keyboardGamepad.suspend(runtime: runtime)
            _ = runtime.request(
                method: "NOTIFY",
                id: "OnCacheSuspend",
                headers: ["Charset": "UTF-8", "SecurityLevel": "local", "Sender": "Ourin"],
                refs: [],
                timeout: 1.0
            )
            let ghostRoot = ghostURL.appendingPathComponent("ghost/master", isDirectory: true)
            let moduleName = ShioriRuntimeFactory.moduleName(for: ghostConfig)
            cached = CachedRuntime(
                runtime: runtime,
                context: makeShioriLoadContext(moduleName: moduleName, ghostRoot: ghostRoot)
            )
            runtime.resourceManager = nil
        } else {
            if let runtime = shioriRuntime {
                Self.notifyShioriDestruction(runtime, reason: pendingDestroyReason)
            } else {
                _ = BridgeToSHIORI.handle(event: "OnDestroy", references: pendingDestroyReason.map { [$0] } ?? [])
            }
            cached = nil
        }
        pendingDestroyReason = nil
        unloadMakotoTranslators()
        if runtimeToCache == nil {
            shioriRuntime?.unload()
        }
        shioriRuntime = nil
        yayaAdapter = nil
        if let token = eventToken { EventBridge.shared.unregister(token); eventToken = nil }
        return cached
    }

    private func closeOwnedWindow(_ window: NSWindow) {
        // This manager owns the Swift reference until it clears the window collection.
        window.isReleasedWhenClosed = false
        window.close()
    }

    // MARK: - Scripting

    /// 今すぐトークを再生してよい状態かどうか（OnSecondChange 等の Reference3 / GET・NOTIFY 切替に使用）。
    /// 選択肢は \e で再生が終わった後もクリック・タイムアウトまで有効。
    func canPlayTalkNow() -> Bool {
        !didShutdown && !isShuttingDown && !hasPendingScriptPlayback && pendingChoices.isEmpty && pendingClick == nil
            && !timeCriticalActive && !passiveModeActive && !inductionModeActive
    }

    // MARK: - Termination sequence

    /// 終了シーケンスを開始する。指定した終了イベントを GET で送り、応答スクリプト
    /// （お別れトーク、通常は末尾 \-）を再生してから終了する（UKADOC）。
    /// - Parameters:
    ///   - eventID: 終了イベント（通常は OnClose、アプリ全体終了時は OnCloseAll）
    ///   - reason: 終了イベントの Reference0（user / system 等）
    ///   - replyToTermination: applicationShouldTerminate から呼ばれた場合 true（reply で完了を通知する）
    ///   - completion: OnCloseAll 等でアプリ側が全ゴーストの完了を集約する場合のコールバック
    /// - Returns: シーケンスを開始した場合 true（既に終了処理中なら false）
    @discardableResult
    func beginCloseSequence(
        eventID: String = EventID.OnClose.rawValue,
        reason: String = "user",
        replyToTermination: Bool = false,
        completion: (() -> Void)? = nil
    ) -> Bool {
        guard !isShuttingDown, !didShutdown else { return false }
        isShuttingDown = true
        // Invalidate pending speech callbacks. The close completion belongs
        // to the reply below, never to a previous script draining meanwhile.
        discardPlayback()
        Log.info("[GhostManager] Close sequence started (reason: \(reason))")

        DispatchQueue.global(qos: .userInitiated).async { [runtime = shioriRuntime] in
            let reply: (id: String, text: String)
            if let runtime {
                let hdrs: [String: String] = ["Charset": "UTF-8", "SecurityLevel": "local", "Sender": "Ourin"]
                func request(_ id: String) -> ShioriRuntimeResponse? {
                    runtime.request(method: "GET", id: id, headers: hdrs, refs: [reason], timeout: 4.0)
                }
                var response = request(eventID)
                var id = eventID
                // UKADOC: a ghost can implement only OnClose. Do not retry
                // a timeout or an error as a second, unrelated close request.
                if eventID == EventID.OnCloseAll.rawValue, response?.ok == true, response?.status == 204 {
                    id = EventID.OnClose.rawValue
                    response = request(id)
                }
                reply = (id, response?.ok == true && response?.status == 200 ? response?.value ?? "" : "")
            } else {
                reply = (eventID, BridgeToSHIORI.handle(event: eventID, references: [reason]))
            }
            DispatchQueue.main.async {
                guard !self.didShutdown else { return }
                let script = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let context = ScriptTranslationContext(eventID: reply.id, references: [reason])
                let play: (String) -> Void = { translated in
                    guard !self.didShutdown else { return }
                    // Only arm the completion once translation is finished.
                    // A draining queue must not unload the SHIORI mid-request.
                    self.awaitingTerminateReply = replyToTermination
                    self.closeSequenceCompletion = completion
                    guard !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        self.finishCloseSequence()
                        return
                    }
                    self.terminateAfterPlayback = replyToTermination && completion == nil
                    self.runTranslatedScript(translated, translationContext: context)
                }
                if script.isEmpty || Self.shouldIgnoreNumericEventResponse(script, eventID: reply.id) {
                    play("")
                } else if let runtime, runtime.deferredScriptTimeout != nil {
                    self.translateDeferredScript(script, context: context, runtime: runtime, completion: play)
                } else {
                    play(self.translateForDisplay(script, context: context))
                }
            }
        }
        return true
    }

    /// 終了イベントの応答が空、または再生完了した時点の共通出口。
    func finishCloseSequence() {
        if let completion = closeSequenceCompletion {
            closeSequenceCompletion = nil
            completion()
            return
        }
        finalizeTermination()
    }

    /// ゴースト終了を確定する（\- ハンドラ／OnClose 応答再生完了から呼ばれる）。
    func finalizeTermination() {
        guard !didFinalizeTermination else { return }
        didFinalizeTermination = true
        isShuttingDown = true
        Log.info("[GhostManager] Finalizing ghost termination")
        DispatchQueue.main.async {
            if self.awaitingTerminateReply {
                self.awaitingTerminateReply = false
                NSApp.reply(toApplicationShouldTerminate: true)
            } else {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    // MARK: - Entity reference / Jump

    /// \&[ID] の実体参照を解決する。数値文字参照（#NNN / #xHHHH）と主要な名前付き実体に対応。
    static func resolveEntityReference(_ id: String) -> String? {
        // 数値文字参照: #123 / #x30A2 / 0x30A2
        if id.hasPrefix("#") || id.lowercased().hasPrefix("0x") {
            var body = id.hasPrefix("#") ? String(id.dropFirst()) : String(id.dropFirst(2))
            var radix = 10
            if body.lowercased().hasPrefix("x") {
                body = String(body.dropFirst())
                radix = 16
            } else if id.lowercased().hasPrefix("0x") {
                radix = 16
            }
            guard let value = UInt32(body, radix: radix), let scalar = UnicodeScalar(value) else { return nil }
            return String(scalar)
        }
        // 名前付き実体（HTML互換の主要なもの）
        let named: [String: String] = [
            "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
            "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–"
        ]
        return named[id.lowercased()]
    }

    /// \j[ID] - ジャンプタグ。スクリプト内ラベルは SakuraScriptEngine 側で解決済み。
    /// URL/ファイルはオープン、それ以外は指定 ID の SHIORI GET として扱う。
    private func resolveJumpFileURL(_ target: String) -> URL? {
        guard let url = URL(string: target), url.isFileURL else { return nil }

        // UKADOC の `file:///name` は ghost/master からの相対指定としても使われる。
        // まず実在する絶対パスを尊重し、存在しない単一スラッシュのパスだけを
        // ghost/master 相対へ解決する。これにより file:///Users/... の絶対指定も失わない。
        let absoluteURL = URL(fileURLWithPath: url.path).standardizedFileURL
        if FileManager.default.fileExists(atPath: absoluteURL.path) {
            return absoluteURL
        }

        let relativePath = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("../"),
              relativePath != ".." else { return absoluteURL }
        return ghostURL
            .appendingPathComponent("ghost/master", isDirectory: true)
            .appendingPathComponent(relativePath)
    }

    func handleJumpCommand(args: [String], security: ShioriSecurityContext = .local) {
        guard let target = args.first?.trimmingCharacters(in: .whitespaces), !target.isEmpty else {
            Log.info("[GhostManager] \\j with no target (ignored)")
            return
        }
        let lowered = target.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
            // URLジャンプ: 既定ブラウザで開く
            playbackQueue.append(.deferredCommand {
                if let url = URL(string: target) {
                    Log.info("[GhostManager] \\j opening URL: \(target)")
                    NSWorkspace.shared.open(url)
                }
            })
        } else if lowered.hasPrefix("file://") {
            playbackQueue.append(.deferredCommand {
                if let url = self.resolveJumpFileURL(target) {
                    Log.info("[GhostManager] \\j opening file: \(target)")
                    NSWorkspace.shared.open(url)
                }
            })
        } else {
            // IDジャンプ: On* に限定せず、指定された任意の SHIORI ID へ GET する。
            // 旧実装は On* 以外を無視しており、ゴースト固有イベントを壊していた。
            let references = Array(args.dropFirst())
            let headers = security == .local ? ["Charset": "UTF-8"] : security.shioriHeaders()
            playbackQueue.append(.deferredCommand { [weak self] in
                guard let self else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let runtime = self.shioriRuntime,
                          let r = runtime.request(method: "GET", id: target, headers: headers, refs: references, timeout: 3.0),
                          r.ok, let v = r.value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
                        Log.info("[GhostManager] \\j[\(target)] event jump returned no script")
                        return
                    }
                    DispatchQueue.main.async {
                        self.runScript(
                            v,
                            translationContext: .init(eventID: target, references: references,
                                                      securityLevel: security.level, securityOrigin: security.origin)
                        )
                    }
                }
            })
        }
    }

    func reloadMakotoTranslators() {
        unloadMakotoTranslators()
        let ghostRoot = ghostURL.appendingPathComponent("ghost/master", isDirectory: true)
        let ghostModuleName = ghostConfig?.makoto?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "makoto.dll"
        if !ghostModuleName.isEmpty {
            let moduleName = ghostModuleName
            ghostMakotoTranslator = MakotoTranslator(moduleName: moduleName, base: ghostRoot)
            if ghostMakotoTranslator == nil, ghostConfig?.makoto != nil {
                Log.info("[GhostManager] MAKOTO module could not be loaded: \(moduleName)")
            }
        }
        if let shellRoot = loadShellPath() {
            let descriptor = YayaBackend.parseDescript(url: shellRoot.appendingPathComponent("descript.txt"))
            let shellModuleName = descriptor["makoto"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "makoto.dll"
            if !shellModuleName.isEmpty {
                let moduleName = shellModuleName
                shellMakotoTranslator = MakotoTranslator(moduleName: moduleName, base: shellRoot)
                if shellMakotoTranslator == nil, descriptor["makoto"] != nil {
                    Log.info("[GhostManager] Shell MAKOTO module could not be loaded: \(moduleName)")
                }
            }
        }
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
    }

    func unloadMakotoTranslators() {
        ghostMakotoTranslator?.unload()
        shellMakotoTranslator?.unload()
        ghostMakotoTranslator = nil
        shellMakotoTranslator = nil
    }

    /// UKADOC順序: 環境変数展開 → OnTranslate → ghost MAKOTO → shell MAKOTO。
    func translateForDisplay(_ script: String, context: ScriptTranslationContext) -> String {
        let expanded = sakuraEngine.expandEnvironment(in: script)
        let bypassRequested = context.reasons.contains("notranslate")
        let forcedForSSTP = context.isSSTP && ghostConfig?.sstpAlwaysTranslate == true
        guard !bypassRequested || forcedForSSTP else { return expanded }
        let translated = shioriRuntime.map { Self.requestTranslation(expanded, context: context, runtime: $0) }
        return translateWithMakoto(translated ?? expanded)
    }

    private static func requestTranslation(_ expanded: String, context: ScriptTranslationContext,
                                           runtime: GhostShioriRuntime) -> String {
        var headers = [
            "Charset": "UTF-8",
            "SecurityLevel": context.securityLevel,
            "Sender": context.sender
        ]
        if let origin = context.securityOrigin, !origin.isEmpty { headers["SecurityOrigin"] = origin }
        if let reasons = context.reasonHeader { headers["Reference1"] = reasons }
        if let eventID = context.eventID, !eventID.isEmpty { headers["Reference2"] = eventID }
        if let references = context.sourceReferencesHeader { headers["Reference3"] = references }
        guard let response = runtime.request(
            method: "GET", id: "OnTranslate", headers: headers, refs: [expanded],
            timeout: runtime.deferredScriptTimeout ?? 2
        ), response.ok, response.status == 200, let value = response.value else { return expanded }
        guard shouldAcceptTranslationResponse(original: expanded, candidate: value) else {
            Log.info("[GhostManager] Ignoring numeric OnTranslate response for non-numeric script")
            return expanded
        }
        return value
    }

    private func translateWithMakoto(_ script: String) -> String {
        var translated = script
        if let value = ghostMakotoTranslator?.translate(translated) {
            translated = value
        }
        if let value = shellMakotoTranslator?.translate(translated) {
            translated = value
        }
        return translated
    }

    /// Expansion and both MAKOTO translators belong to the manager. Only
    /// the potentially slow SHIORI call leaves main. These local playback
    /// callbacks do not accept SSTP translation flags.
    private func translateDeferredScript(_ script: String, context: ScriptTranslationContext,
                                         runtime: GhostShioriRuntime, completion: @escaping (String) -> Void) {
        let expanded = sakuraEngine.expandEnvironment(in: script)
        let generation = playbackGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let value = Self.requestTranslation(expanded, context: context, runtime: runtime)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.didShutdown else { return }
                guard self.shioriRuntime === runtime, self.playbackGeneration == generation else {
                    completion("")
                    return
                }
                completion(self.translateWithMakoto(value))
            }
        }
    }

    private enum TranslatedCallback { case property, raise }

    /// Suspend this script while waiting for a local GET and its translation.
    /// A raise runs its answer before the tail. Property callbacks follow the
    /// existing notification rules for scripts containing only commands.
    private func deferTranslatedReply(_ kind: TranslatedCallback, runtime: GhostShioriRuntime,
                                      timeout: TimeInterval, event: String, references: [String],
                                      security: ShioriSecurityContext) {
        let generation = playbackGeneration
        let context = ScriptTranslationContext(eventID: event, references: references,
                                              securityLevel: security.level, securityOrigin: security.origin)
        waitingForTranslatedReply = true
        let resume: (String) -> Void = { [weak self] script in
            guard let self, !self.didShutdown, self.playbackGeneration == generation else { return }
            self.waitingForTranslatedReply = false
            if !script.isEmpty, self.shioriRuntime === runtime {
                switch kind {
                case .property:
                    self.runTranslatedNotifyScript(script, security: security, translationContext: context)
                case .raise:
                    let following = self.playbackQueue
                    self.playbackQueue.removeAll()
                    self.runTranslatedScript(script, security: security, translationContext: context)
                    self.playbackQueue.append(contentsOf: following)
                }
            }
            self.processNextUnit(generation: generation)
        }
        // Capture this ghost's status at dispatch, before handing the request
        // to a worker that must not consult AppKit while holding the DLL lock.
        let headers = security.shioriHeaders(status: shioriStatusFlags())
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply = runtime.request(method: "GET", id: event, headers: headers,
                                        refs: references, timeout: timeout)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.didShutdown, self.playbackGeneration == generation else { return }
                guard self.shioriRuntime === runtime, reply?.ok == true, reply?.status == 200,
                      let value = reply?.value else {
                    resume("")
                    return
                }
                let script = kind == .raise ? value.trimmingCharacters(in: .whitespacesAndNewlines) : value
                guard !script.isEmpty,
                      !Self.shouldIgnoreNumericEventResponse(script, eventID: event) else {
                    resume("")
                    return
                }
                self.translateDeferredScript(script, context: context, runtime: runtime, completion: resume)
            }
        }
    }

    private func deferEmbeddedReply(runtime: GhostShioriRuntime, timeout: TimeInterval, event: String,
                                    references: [String], security: ShioriSecurityContext, restart: Bool) {
        let generation = playbackGeneration
        pendingEmbeddedTail = playbackQueue
        playbackQueue.removeAll()
        let headers = security.shioriHeaders(status: shioriStatusFlags())
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply = runtime.request(method: "GET", id: event, headers: headers,
                                        refs: references, timeout: timeout)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.didShutdown, self.playbackGeneration == generation,
                      let tail = self.pendingEmbeddedTail else { return }
                self.pendingEmbeddedTail = nil
                let appended = self.playbackQueue
                self.playbackQueue.removeAll()
                let response = self.shioriRuntime === runtime && reply?.status == 200 ? reply : nil
                let emitted = self.emitEmbeddedResponse(response, event: event, security: security)
                guard !self.didShutdown, self.playbackGeneration == generation else { return }
                if !restart || !emitted { self.playbackQueue.append(contentsOf: tail) }
                self.playbackQueue.append(contentsOf: appended)
                self.processNextUnit(generation: generation)
            }
        }
    }

    func runScript(_ script: String, translationContext: ScriptTranslationContext = .baseware) {
        Log.debug("[GhostManager] runScript length=\(script.utf8.count)")
        guard !Self.shouldIgnoreNumericEventResponse(script, eventID: translationContext.eventID) else {
            Log.info("[GhostManager] Ignoring numeric SHIORI event response: event=\(translationContext.eventID ?? "unknown") value=\(script.trimmingCharacters(in: .whitespacesAndNewlines))")
            return
        }
        let translated = translateForDisplay(script, context: translationContext)
        runTranslatedScript(
            translated,
            security: .init(level: translationContext.securityLevel, origin: translationContext.securityOrigin),
            queueAppendDuringPlayback: translationContext.eventID == EventID.OnSoundSpectrum.rawValue,
            translationContext: translationContext
        )
    }

    /// SHIORIのイベント応答はSakura Scriptであり、裸の数値は会話本文ではなく
    /// YAYA等が返す制御値として扱う。通常の本文「0」は保持しつつ、On*イベントの
    /// 数値応答だけを再生境界で止める。
    static func shouldIgnoreNumericEventResponse(_ value: String, eventID: String?) -> Bool {
        guard let eventID,
              eventID.lowercased().hasPrefix("on") else { return false }
        return isNumericOnlyScript(value)
    }

    /// OnTranslate の異常な裸数値で、元の Sakura Script 全体を置換しない。
    /// 元の本文自体が数値だけの場合は、正当な翻訳結果として受け入れる。
    static func shouldAcceptTranslationResponse(original: String, candidate: String) -> Bool {
        // OnTranslate を定義しない辞書（YAYA の標準フレームワークのみ）は空値を返す。
        // 空値は「変換なし」として扱い、再生する台本を空に置き換えない。
        let originalIsBlank = original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let candidateIsBlank = candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if candidateIsBlank && !originalIsBlank { return false }
        return !isNumericOnlyScript(candidate) || isNumericOnlyScript(original)
    }

    private static func isNumericOnlyScript(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Double(trimmed) != nil else { return false }
        return trimmed.contains(where: \.isNumber)
    }

    /// 既にOnTranslate/MAKOTOを通過したスクリプトを再生する。
    /// SSTP応答と実再生で同じ翻訳結果を共有し、二重翻訳を避けるための内部境界。
    /// - Parameters:
    ///   - security: SHIORI へ折り返す SecurityLevel / SecurityOrigin。
    ///   - isExternal: SSTP など外部から送られたスクリプトか。外部から実行できない
    ///     コマンド（`\![open,file]`・`\![execute,filewatch]` 等）の判定に使う（#253）。
    func runTranslatedScript(_ script: String, security: ShioriSecurityContext = .local, isExternal: Bool) {
        var context = ScriptTranslationContext.baseware
        context.isSSTP = isExternal
        runTranslatedScript(script, security: security, translationContext: context)
    }

    func runTranslatedScript(_ script: String, security: ShioriSecurityContext = .local,
                             queueAppendDuringPlayback: Bool = false,
                             translationContext: ScriptTranslationContext = .baseware) {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let tokens = sakuraEngine.parse(script: trimmed, expandEnvironment: false)
        if tokens.first == .appendMode,
           appendKeepsInlineChoices(tokens) || (queueAppendDuringPlayback && hasPendingScriptPlayback) {
            playbackQueue.append(.deferredCommand { [weak self] in
                self?.playQueuedAppendScript(trimmed, tokens: tokens, security: security, context: translationContext)
            })
            startPlaybackIfNeeded()
            return
        }

        // Reset playback state and balloon text for new script
        discardPlayback()
        currentPlaybackIsExternal = translationContext.isSSTP
        recordTranslatedScriptStart(trimmed, tokens: tokens, context: translationContext, security: security)
        quickMode = false
        preciseBase = Date()
        resetVoiceSynthesisState()
        // 新しいスクリプト開始 = スクリプトブレーク扱い: タイムクリティカル区間と \* 指定を解除
        timeCriticalActive = false
        choiceTimeoutDisabled = false
        pendingAnchorOpen = nil
        cancelInlineChoices()
        // `\C` は本文の再生前に判定しないと、通常のスクリプト開始処理で
        // 直前のバルーンを消してしまう。仕様上は先頭指定でスコープ0へ追記する。
        if tokens.first == .appendMode {
            appendModeEnabled = true
            currentScope = 0
        } else {
            // スクリプトは必ず本体側（スコープ 0）から始まる。直前のスクリプトが \1 のまま終わっていても持ち越さない。
            currentScope = 0
            for (scope, vm) in balloonViewModels {
                cancelBalloonHover(scope: scope)
                vm.resetBalloonContent()
            }
        }
        resetScriptScopedBalloonSettings()
        emitOwnedPlaybackTokens(tokens, security: security)
        startPlaybackIfNeeded()
    }

    /// A timer or hover reply can use \C\1\c to clear an explanation while
    /// leaving the menu in \0 clickable. Judge the scopes, not the event name.
    private func appendKeepsInlineChoices(_ tokens: [SakuraScriptEngine.Token]) -> Bool {
        guard !inlineChoiceIndices.isEmpty else { return false }
        var scope = 0
        for token in tokens.dropFirst() {
            switch token {
            case .scope(let id): scope = id
            case .command(name: "c", args: _), .balloon(-1):
                if balloonViewModels[scope]?.anchors.contains(where: { $0.choiceIndex != nil }) == true {
                    return false
                }
            case .choiceCancel, .choiceLegacy, .choiceQueue, .choiceQueueContent, .command(name: "q", args: _):
                return false
            default: break
            }
        }
        return true
    }

    private func recordTranslatedScriptStart(_ script: String, tokens: [SakuraScriptEngine.Token],
                                             context: ScriptTranslationContext, security: ShioriSecurityContext,
                                             preservingChoices: Bool = false) {
        if !preservingChoices { choiceSourceScript = script }
        // Backlog and plugin notifications expand text variables themselves.
        let displayTokens = script.utf8.contains(0x25) ? nil : tokens
        recordBacklog(from: script, displayTokens: displayTokens)
        beginPluginTalkNotification(script: script, source: context, security: security,
                                    hasText: displayTokens.map(SakuraScriptEngine.containsText))
    }

    private func emitOwnedPlaybackTokens(_ tokens: [SakuraScriptEngine.Token], security: ShioriSecurityContext) {
        let previousPluginOrigin = currentScriptIsPluginOrigin
        currentScriptIsPluginOrigin = false
        emitPlaybackTokens(tokens, security: security)
        currentScriptIsPluginOrigin = previousPluginOrigin
    }

    /// An append that leaves the current menu intact preserves its timeout source.
    /// Emit its commands only when earlier scripts have reached their end.
    private func playQueuedAppendScript(_ script: String, tokens: [SakuraScriptEngine.Token],
                                        security: ShioriSecurityContext, context: ScriptTranslationContext) {
        let generation = playbackGeneration
        finalizePendingAnchorIfNeeded()
        emitPluginTalkAfterIfNeeded()
        guard generation == playbackGeneration else { return }
        recordTranslatedScriptStart(script, tokens: tokens, context: context, security: security,
                                    preservingChoices: !inlineChoiceIndices.isEmpty)
        guard generation == playbackGeneration else { return }
        currentScope = 0
        quickMode = false
        preciseBase = Date()
        timeCriticalActive = false
        resetVoiceSynthesisState()
        resetScriptScopedBalloonSettings()
        let remaining = playbackQueue.count
        currentPlaybackIsExternal = context.isSSTP
        emitOwnedPlaybackTokens(tokens, security: security)
        playbackQueue.prioritizeAppendedUnits(after: remaining)
    }

    /// Run a script originating from NOTIFY. If the script contains no visible text
    /// tokens, keep the current balloon text and apply only commands (surface/scope/etc.).
    func runNotifyScript(_ script: String, translationContext: ScriptTranslationContext = .baseware) {
        guard !Self.shouldIgnoreNumericEventResponse(script, eventID: translationContext.eventID) else {
            Log.info("[GhostManager] Ignoring numeric SHIORI notify response: event=\(translationContext.eventID ?? "unknown") value=\(script.trimmingCharacters(in: .whitespacesAndNewlines))")
            return
        }
        let translated = translateForDisplay(script, context: translationContext)
        runTranslatedNotifyScript(translated, security: .init(level: translationContext.securityLevel,
                                                              origin: translationContext.securityOrigin),
                                  translationContext: translationContext)
    }

    /// 既に翻訳済みのNOTIFY由来スクリプトを、再翻訳せず適用する。
    func runTranslatedNotifyScript(_ script: String, security: ShioriSecurityContext = .local,
                                   translationContext: ScriptTranslationContext = .baseware) {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentPlaybackIsExternal = translationContext.isSSTP
        choiceSourceScript = trimmed
        let hasText = sakuraEngine.containsTextInPreprocessedScript(trimmed)
        if hasText {
            choiceSourceScript = trimmed
            recordBacklog(from: trimmed)
            // New visible text: cancel pending playback and clear balloon
            discardPlayback()
            cancelInlineChoices()
            beginPluginTalkNotification(script: trimmed, source: translationContext, security: security, hasText: true)
            quickMode = false
            preciseBase = Date()
            timeCriticalActive = false
            choiceTimeoutDisabled = false
            pendingAnchorOpen = nil
            // 本文のある応答は新しいスクリプトの開始。直前のスコープを持ち越さず本体側から始める。
            currentScope = 0
            for vm in balloonViewModels.values {
                vm.resetBalloonContent()
            }
            resetScriptScopedBalloonSettings()
            resetVoiceSynthesisState()
        } else {
            // NOTIFY に本文がない場合も、設定コマンドだけをこのスクリプトの
            // 有効範囲として扱い、前のスクリプトの一時設定を持ち越さない。
            resetScriptScopedBalloonSettings()
        }
        if !hasText, translationContext.eventID == EventID.OnCommunicate.rawValue {
            // A command-only reply can be the signal for a subscribed plugin.
            // Keep any visible talk's pending "after" notification untouched.
            beginPluginTalkNotification(script: trimmed, source: translationContext, security: security, hasText: false)
        }
        let previousPluginOrigin = currentScriptIsPluginOrigin
        currentScriptIsPluginOrigin = false
        emitPlaybackTokens(sakuraEngine.parse(script: trimmed, expandEnvironment: false), security: security)
        currentScriptIsPluginOrigin = previousPluginOrigin
        startPlaybackIfNeeded()
    }

    func emitPlaybackTokens(_ tokens: [SakuraScriptEngine.Token], security: ShioriSecurityContext) {
        let previous = emittedScriptSecurity
        emittedScriptSecurity = security
        defer { emittedScriptSecurity = previous }
        sakuraEngine.emit(tokens)
    }

    func runPluginScript(_ script: String, options: Set<String>, originPluginID: String? = nil,
                         translationContext: ScriptTranslationContext = .baseware) {
        var source = translationContext
        source.reasons.formUnion(options.intersection(["plugin-script", "plugin-event", "notranslate"]))
        if !source.reasons.contains("plugin-event") { source.reasons.insert("plugin-script") }
        let trimmed = translateForDisplay(script, context: source)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentPlaybackIsExternal = false
        choiceSourceScript = trimmed
        recordBacklog(from: trimmed)
        let previousID = pluginScriptOriginID
        pluginScriptOriginID = originPluginID
        defer { pluginScriptOriginID = previousID }
        if options.contains("nobreak") {
            if hasPendingScriptPlayback {
                playbackQueue.append(.deferredCommand { [weak self, source] in
                    self?.emitPluginTalkAfterIfNeeded()
                    self?.beginPluginTalkNotification(script: trimmed, source: source)
                })
            } else {
                beginPluginTalkNotification(script: trimmed, source: source)
            }
            let previousPluginOrigin = currentScriptIsPluginOrigin
            currentScriptIsPluginOrigin = true
            sakuraEngine.runPreprocessed(script: trimmed)
            currentScriptIsPluginOrigin = previousPluginOrigin
            startPlaybackIfNeeded()
        } else {
            discardPlayback()
            cancelInlineChoices()
            beginPluginTalkNotification(script: trimmed, source: source)
            quickMode = false
            preciseBase = Date()
            timeCriticalActive = false
            choiceTimeoutDisabled = false
            pendingAnchorOpen = nil
            for vm in balloonViewModels.values {
                vm.resetBalloonContent()
            }
            resetScriptScopedBalloonSettings()
            resetVoiceSynthesisState()
            let previousPluginOrigin = currentScriptIsPluginOrigin
            currentScriptIsPluginOrigin = true
            sakuraEngine.runPreprocessed(script: trimmed)
            currentScriptIsPluginOrigin = previousPluginOrigin
            startPlaybackIfNeeded()
        }
    }

    func matchesPluginTarget(_ token: String) -> Bool {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        var candidates = [
            ghostURL.path,
            ghostURL.standardizedFileURL.path,
            ghostURL.lastPathComponent,
            ghostConfig?.name,
            ghostConfig?.id,
            ghostConfig?.title,
            ghostConfig?.sakuraName,
            ghostConfig?.keroName
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        candidates.append(contentsOf: characterWindows.values.map { String($0.windowNumber).lowercased() })
        return candidates.contains(normalized)
    }

    private func beginPluginTalkNotification(script: String, source: ScriptTranslationContext,
                                             security: ShioriSecurityContext = .local, hasText: Bool? = nil) {
        guard !source.isPrivateInput else { return }
        let visible = hasText ?? sakuraEngine.containsText(in: script)
        let communicate = source.eventID == EventID.OnCommunicate.rawValue
        guard visible || communicate else { return }
        var reasons = source.reasons.intersection(PluginFrame.talkReasons)
        if communicate { reasons.insert("communicate") }
        let external = security.level != "local" || source.securityLevel != "local"
        let context = PluginTalkNotificationContext(
            script: script, reasons: reasons, eventID: source.eventID ?? "", references: source.references,
            securityLevel: external ? .external : .local
        )
        if visible { pendingPluginTalkAfter = context }
        emitPluginTalkNotification(context, phase: .before)
        if !visible { emitPluginTalkNotification(context, phase: .after) }
    }

    private func emitPluginTalkAfterIfNeeded(interrupted: Bool = false) {
        guard var context = pendingPluginTalkAfter else { return }
        pendingPluginTalkAfter = nil
        if interrupted { context.reasons.insert("break") }
        emitPluginTalkNotification(context, phase: .after)
    }

    private func emitPluginTalkNotification(_ context: PluginTalkNotificationContext, phase: PluginOtherGhostTalkTiming) {
        guard !isEmittingPluginTalk,
              let dispatcher = AppDelegate.resolve()?.pluginDispatcher else { return }
        isEmittingPluginTalk = true
        defer { isEmittingPluginTalk = false }
        let ghostName = ghostConfig?.name ?? ghostURL.lastPathComponent
        let baseName = ghostConfig?.sakuraName ?? ghostName
        dispatcher.onOtherGhostTalk(
            ghostName: ghostName,
            baseName: baseName,
            reasons: context.reasons.sorted().joined(separator: ","),
            eventID: context.eventID,
            script: context.script,
            refs: context.references,
            securityLevel: context.securityLevel,
            phase: phase
        )
    }

    /// `\![sound,*]` のメディア副作用を、本文と同じ再生順序で実行する。
    /// `sound,wait` だけは待機ユニットとして直接キューへ積むため、ここには到達しない。
    private func executeSoundCommand(args: [String]) {
        guard args.count >= 2 else { return }
        let subcmd = args[1].lowercased()
        switch subcmd {
        case "play":
            guard args.count >= 3 else { return }
            let filename = args[2]
            let options = Array(args.dropFirst(3))
            if GhostManager.isVideoFile(filename) {
                playVideo(filename: filename, loop: false, options: options)
            } else {
                playSound(filename: filename, loop: false, options: options)
            }
        case "load":
            guard args.count >= 3 else { return }
            let filename = args[2]
            let options = Array(args.dropFirst(3))
            if GhostManager.isVideoFile(filename) {
                loadVideo(filename: filename, options: options)
            } else {
                loadSound(filename: filename, options: options)
            }
        case "loop":
            guard args.count >= 3 else { return }
            let filename = args[2]
            let options = Array(args.dropFirst(3))
            if GhostManager.isVideoFile(filename) {
                playVideo(filename: filename, loop: true, options: options)
            } else {
                playSound(filename: filename, loop: true, options: options)
            }
        case "cdplay":
            let track = args.count >= 3 ? args[2] : ""
            let filename = track.isEmpty ? "audio-cd" : "audio-cd-track-\(track)"
            Log.info("[GhostManager] sound,cdplay is unavailable on macOS: track=\(track)")
            notifySoundError(command: "cdplay", filename: filename, code: -2, message: "audio_cd_unsupported")
        case "pause":
            let filename = args.count >= 3 ? args[2] : nil
            if let filename, GhostManager.isVideoFile(filename) {
                pauseVideo(filename: filename)
            } else {
                pauseSound(filename: filename)
                if filename == nil {
                    pauseVideo(filename: nil)
                }
            }
        case "resume":
            let filename = args.count >= 3 ? args[2] : nil
            if let filename, GhostManager.isVideoFile(filename) {
                resumeVideo(filename: filename)
            } else {
                resumeSound(filename: filename)
                if filename == nil {
                    resumeVideo(filename: nil)
                }
            }
        case "stop":
            if args.count >= 3 {
                let filename = args[2]
                if GhostManager.isVideoFile(filename) {
                    stopVideo(filename: filename)
                } else {
                    stopSound(filename: filename)
                }
            } else {
                stopAllSounds()
            }
        case "option":
            guard args.count >= 3 else { return }
            applySoundOptions(filename: args[2], options: Array(args.dropFirst(3)))
        default:
            break
        }
    }

    /// `\![anim,*]` のアニメーション制御を再生キュー上で実行する。
    private func executeAnimationCommand(args: [String]) {
        guard args.count >= 2 else { return }
        let subcmd = args[1].lowercased()
        func animationID() -> Int? {
            guard args.count >= 3 else { return nil }
            return Int(args[2]) ?? serikoExecutor.animationID(named: args[2])
        }
        switch subcmd {
        case "clear":
            if let animID = animationID() {
                handleAnimClear(id: animID)
            }
        case "pause":
            if let animID = animationID() {
                handleAnimPause(id: animID)
            }
        case "resume":
            if let animID = animationID() {
                handleAnimResume(id: animID)
            }
        case "stop":
            if let animID = animationID() {
                handleAnimClear(id: animID)
            } else if args.count == 2 {
                handleAnimStop()
            }
        case "offset":
            if args.count >= 5,
               let overlayID = animationID(),
               let x = Int(args[3]),
               let y = Int(args[4]) {
                handleAnimOffset(id: overlayID, x: x, y: y)
            }
        case "add":
            guard args.count >= 4 else { return }
            let addType = args[2].lowercased()
            if addType == "overlay" {
                if let surfaceID = Int(args[3]) {
                    if let sequence = parseAnimAddOverlaySequence(args: Array(args.dropFirst(3))) {
                        handleAnimAddOverlaySequence(
                            frames: sequence.frames,
                            timing: sequence.timing,
                            blendMode: .normal
                        )
                    } else {
                        let x = args.count >= 6 ? Int(args[4]) : nil
                        let y = args.count >= 6 ? Int(args[5]) : nil
                        handleAnimAddOverlay(id: surfaceID, x: x, y: y)
                    }
                }
            } else if addType == "overlayfast" {
                if let surfaceID = Int(args[3]) {
                    if let sequence = parseAnimAddOverlaySequence(args: Array(args.dropFirst(3))) {
                        handleAnimAddOverlaySequence(
                            frames: sequence.frames,
                            timing: sequence.timing,
                            blendMode: .overlayFast
                        )
                    } else {
                        let x = args.count >= 6 ? Int(args[4]) : nil
                        let y = args.count >= 6 ? Int(args[5]) : nil
                        handleAnimAddOverlayFast(id: surfaceID, x: x, y: y)
                    }
                }
            } else if addType == "base" {
                if let surfaceID = Int(args[3]) {
                    handleAnimAddBase(id: surfaceID)
                }
            } else if addType == "move" {
                if args.count >= 5,
                   let moveX = Int(args[3]),
                   let moveY = Int(args[4]) {
                    handleAnimAddMove(x: moveX, y: moveY)
                }
            } else if addType == "bind" {
                if let surfaceID = Int(args[3]) {
                    handleSurfaceOverlay(surfaceID: surfaceID, type: .bind)
                }
            } else if addType == "text", let parameters = AnimAddTextParameters.parse(args) {
                addTextAnimation(
                    x: parameters.x,
                    y: parameters.y,
                    width: parameters.width,
                    height: parameters.height,
                    text: parameters.text,
                    time: parameters.time,
                    r: parameters.red,
                    g: parameters.green,
                    b: parameters.blue,
                    size: parameters.size,
                    font: parameters.font
                )
            }
        default:
            // 旧仕様の \![anim,pauseID] / \![anim,stopID]。
            if subcmd.hasPrefix("pause"),
               let animID = Int(subcmd.dropFirst("pause".count)) {
                handleAnimPause(id: animID)
            } else if subcmd.hasPrefix("stop"),
                      let animID = Int(subcmd.dropFirst("stop".count)) {
                handleAnimClear(id: animID)
            }
        }
    }

    /// `\![lock,*]` の再描画・移動ロックを再生キュー上で実行する。
    private func executeLockCommand(args: [String]) {
        guard args.count >= 2 else { return }
        let subcmd = args[1].lowercased()
        switch subcmd {
        case "repaint":
            let manual = args.count >= 3 && args[2].lowercased() == "manual"
            guard let vm = characterViewModels[currentScope] else { return }
            vm.repaintLocked = true
            vm.manualRepaintLock = manual
        case "balloonrepaint":
            let manual = args.count >= 3 && args[2].lowercased() == "manual"
            guard let vm = balloonViewModels[currentScope] else { return }
            vm.repaintLocked = true
            vm.manualRepaintLock = manual
            Log.debug("[GhostManager] Balloon repaint locked: \(manual)")
        case "balloonmove":
            guard let vm = balloonViewModels[currentScope] else { return }
            vm.balloonMoveLocked = true
            Log.debug("[GhostManager] Balloon move locked")
        default:
            break
        }
    }

    /// `\![unlock,*]` の再描画・移動ロックを再生キュー上で解除する。
    private func executeUnlockCommand(args: [String]) {
        guard args.count >= 2 else { return }
        let subcmd = args[1].lowercased()
        switch subcmd {
        case "repaint":
            guard let vm = characterViewModels[currentScope] else { return }
            vm.repaintLocked = false
            vm.manualRepaintLock = false
        case "balloonrepaint":
            guard let vm = balloonViewModels[currentScope] else { return }
            vm.repaintLocked = false
            vm.manualRepaintLock = false
            Log.debug("[GhostManager] Balloon repaint unlocked")
        case "balloonmove":
            guard let vm = balloonViewModels[currentScope] else { return }
            vm.balloonMoveLocked = false
            Log.debug("[GhostManager] Balloon move unlocked")
        default:
            break
        }
    }

    /// 外部（SSTP）由来スクリプトでも実行してよい `\![execute,*]`。
    /// filewatch / schedule-* は各処理側で外部由来を拒否する。
    static let externallyAllowedExecuteSubcommands: Set<String> = [
        "resetwindowpos", "resetballoonpos", "headline",
        "filewatch", "schedule-add", "schedule-delete", "schedule-get"
    ]

    /// 外部（SSTP）由来スクリプトに許可しないコマンドを拒否し、OnSecurityWarning で知らせる。
    func rejectExternalScriptCommand(_ command: String) {
        Log.info("[GhostManager] Refused external script command: \(command)")
        EventBridge.shared.notifyCustom("OnSecurityWarning", refs: [
            "source": "external_script_denied",
            "detail": command
        ])
    }

    /// 外部（SSTP）由来スクリプトに許可しない `\![open,*]`。
    /// ローカルのファイル・アプリを開く操作と、HTTP 送受信を行う操作。
    static let externallyDeniedOpenSubcommands: Set<String> = [
        "file", "editor", "explorer", "http", "send", "pictureviewer", "archiveviewer"
    ]

    static func isExternallyAllowedOpenCommand(_ args: [String]) -> Bool {
        guard args.count >= 2 else { return true }
        return !externallyDeniedOpenSubcommands.contains(args[1].lowercased())
    }

    /// 外部（SSTP）由来スクリプトから開いてよい URL か。`file:` やアプリ起動用の独自スキームは開かせない。
    static func isExternallyOpenableURL(_ target: String) -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = browserURL(for: trimmed), !url.isFileURL,
              let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// `\![execute,*]` の外部連携・ファイル操作を再生キュー上で実行する。
    /// - Parameter isExternal: コマンドを含むスクリプトが SSTP など外部由来か。
    func executeSakuraScriptExecuteCommand(args: [String], isExternal: Bool) {
        guard args.count >= 2 else { return }
        let subcmd = args[1].lowercased()
        if isExternal && !Self.externallyAllowedExecuteSubcommands.contains(subcmd) {
            rejectExternalScriptCommand("execute,\(subcmd)")
            return
        }
        if subcmd == "resetwindowpos" {
            executeResetWindowPos()
        } else if subcmd == "resetballoonpos" {
            resetBalloonPositions()
        } else if subcmd == "headline" {
            executeHeadline(name: args.count >= 3 ? args[2] : "")
        } else if subcmd.hasPrefix("http-stream-") || subcmd == "http-stream" {
            executeCommandAtPlaybackPosition {
                executeHTTPStreaming(subcommand: subcmd, params: Array(args.dropFirst(2)))
            }
        } else if subcmd.hasPrefix("http-") {
            executeCommandAtPlaybackPosition {
                executeHTTP(subcommand: subcmd, params: Array(args.dropFirst(2)))
            }
        } else if subcmd == "ical-get" || subcmd == "ical-post" {
            executeCommandAtPlaybackPosition {
                executeICal(subcommand: subcmd, params: Array(args.dropFirst(2)))
            }
        } else if subcmd.hasPrefix("rss-") {
            executeCommandAtPlaybackPosition {
                executeRSS(subcommand: subcmd, params: Array(args.dropFirst(2)))
            }
        } else if subcmd == "extractarchive" {
            executeExtractArchive(params: Array(args.dropFirst(2)))
        } else if subcmd == "compressarchive" {
            executeCompressArchive(params: Array(args.dropFirst(2)))
        } else if subcmd == "dumpsurface" {
            executeDumpSurface(params: Array(args.dropFirst(2)))
        } else if subcmd == "install" {
            executeInstall(params: Array(args.dropFirst(2)))
        } else if subcmd == "createnar" {
            executeCreateNar()
        } else if subcmd == "createupdatedata" {
            executeCreateUpdateData()
        } else if subcmd == "emptyrecyclebin" {
            executeEmptyRecycleBin()
        } else if subcmd == "ping" {
            executePing(params: Array(args.dropFirst(2)))
        } else if subcmd == "nslookup" {
            executeNslookup(params: Array(args.dropFirst(2)))
        } else if subcmd == "websocket" {
            executeWebSocket(params: Array(args.dropFirst(2)))
        } else if subcmd == "filewatch" {
            executeFileWatch(params: Array(args.dropFirst(2)), isExternal: isExternal)
        } else if subcmd == "schedule-add" || subcmd == "schedule-delete" || subcmd == "schedule-get" {
            executeGhostSchedule(subcommand: subcmd, arguments: Array(args.dropFirst(2)), isExternal: isExternal)
        }
    }

    /// `\![clipboard,*]` を実行時に評価する。
    private func executeClipboardCommand(args: [String], security: ShioriSecurityContext) {
        guard args.count >= 2 else { return }
        let subcmd = args[1].lowercased()
        if subcmd == "set" || subcmd == "copy" {
            setClipboardText(args.count >= 3 ? args[2] : "")
        } else if subcmd == "get" || subcmd == "paste" {
            let text = getClipboardText()
            if args.count >= 3 {
                _ = requestDialogEvent(eventID: args[2], references: [text], security: security == .local ? nil : security)
            } else {
                EventBridge.shared.notifyCustom("OnClipboardRead", refs: ["text": text], security: security)
            }
        } else if subcmd == "clear" {
            clearClipboard()
        }
    }

    /// `\![systemmessage,*]` / `\![system,message,*]` を実行時に評価する。
    private func executeSystemMessageCommand(first: String, args: [String]) {
        let offset = first == "systemmessage" ? 1 : 2
        let title = args.count > offset ? args[offset] : ""
        let body = args.count > offset + 1 ? args[offset + 1] : ""
        let level = args.count > offset + 2 ? args[offset + 2] : "info"
        postSystemMessage(title: title, body: body, level: level)
    }

    /// 実行中に追加された待機ユニットを、後続本文より前へ戻す。
    /// HTTP/RSS は完了待ちを関数内で再生キュー末尾へ追加するため、遅延実行時も
    /// コマンド位置で待機しないと、後続本文がネットワーク完了を追い越してしまう。
    private func executeCommandAtPlaybackPosition(_ command: () -> Void) {
        let generation = playbackGeneration
        let followingCount = playbackQueue.count
        command()
        guard generation == playbackGeneration else { return }
        playbackQueue.prioritizeAppendedUnits(after: followingCount)
    }

    // MARK: - SakuraScriptEngineDelegate

    func sakuraEngine(_ engine: SakuraScriptEngine, didEmit token: SakuraScriptEngine.Token) {
        // Enqueue tokens for playback with per-character typing delay for text
        switch token {
        case .scope(let id):
            playbackQueue.append(.scope(id))
        case .surface(let id):
            playbackQueue.append(.surface(id))
        case .surfaceNamed(let name):
            playbackQueue.append(.surfaceNamed(name))
        case .text(let text):
            // Display text character by character with typing effect
            playbackQueue.append(.textToken(text))
            enqueueSpeech(for: text)
        case .newline:
            playbackQueue.append(.newline)
        case .newlineVariation(let type):
            // 可変改行も通常の改行と同じ再生キューに積む。
            // runPreprocessed はトークン列を同期的に列挙するため、ここで直接 ViewModel を
            // 更新すると、先行する文字より先に改行を適用したり、VM 未生成時に改行を落としたりする。
            playbackQueue.append(.newlineVariation(type))
        case .balloon(let id):
            // \bN or \b[ID] - change balloon ID
            Log.debug("[GhostManager] Switching to balloon ID: \(id)")
            playbackQueue.append(.deferredCommand { [weak self] in
                guard let self else { return }
                self.switchBalloon(to: id, scope: self.currentScope)
            })
        case .balloonWithFallback(let primary, let fallbacks):
            // \b[ID1,--fallback=ID2,...] - use the first installed balloon surface.
            let candidates = [primary] + fallbacks
            Log.debug("[GhostManager] Switching to balloon ID with fallbacks: \(candidates)")
            playbackQueue.append(.deferredCommand { [weak self] in
                guard let self else { return }
                self.switchBalloon(to: candidates, scope: self.currentScope)
            })
            
        case .appendMode:
            // \C - append to previous balloon
            Log.debug("[GhostManager] Append mode enabled - will not clear balloon text")
            appendModeEnabled = true
            // Append mode keeps the current balloon open and adds new text
            // The balloon view will continue displaying the previous content
         case .end:
            playbackQueue.append(.end)
        case .animation(let id, let wait):
            // \i[ID] or \i[ID,wait] - play surface animation
            // アニメーション開始自体も本文と同じ再生順序に置く。
            playbackQueue.append(.startAnimation(id: id, wait: wait))
        // New token types - added for comprehensive Sakura Script support
        case .wait:
            // \t - タイムクリティカルセクション（UKADOC）。
            // スクリプトブレークまたは \e までマウス系イベント通知を抑止する（ポーズではない）。
            playbackQueue.append(.deferredCommand { [weak self] in
                self?.timeCriticalActive = true
            })

        case .endConversation(let clearBalloon):
            // \x or \x[noclear] - End conversation
            playbackQueue.append(.clickWait(noclear: !clearBalloon))

        case .choiceCancel:
            // \z - Choice cancellation
            Log.debug("[GhostManager] Choice cancel marker")
            choiceHasCancelOption = true

        case .choiceMarker:
            // \* - このスクリプトの選択肢をタイムアウトさせない（UKADOC）
            Log.debug("[GhostManager] \\* - disabling choice timeout for this script")
            choiceTimeout = nil
            choiceTimeoutDisabled = true

        case .anchor:
            // \a - 旧仕様: OnAITalk（ランダムトーク）を発生させる（UKADOC）。
            // GET で送り、返値スクリプトがあれば再生する。
            Log.debug("[GhostManager] \\a - raising OnAITalk (legacy)")
            playbackQueue.append(.deferredCommand { [weak self] in
                guard let self else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let runtime = self.shioriRuntime,
                          let r = runtime.request(method: "GET", id: "OnAITalk", timeout: 3.0), r.ok,
                          let v = r.value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
                    DispatchQueue.main.async {
                        self.runScript(
                            v,
                            translationContext: .init(eventID: "OnAITalk")
                        )
                    }
                }
            })

        case .choiceLineBr:
            // \- - 当該ゴーストの終了（UKADOC）。先行テキストの表示後に終了処理を行う。
            Log.info("[GhostManager] \\- - ghost termination requested by script")
            playbackQueue.append(.deferredCommand { [weak self] in
                guard let self else { return }
                if self.closeSequenceCompletion != nil {
                    self.finishCloseSequence()
                } else {
                    self.finalizeTermination()
                }
            })

        case .choiceLegacy(let title, let id, let numbered):
            // 旧式 q[ID][title] / q*[ID][title]。* は表示上の通し番号。
            let displayTitle = numbered ? "\(pendingChoices.count + 1). \(title)" : title
            pendingChoices.append(PendingChoice(
                title: displayTitle,
                action: .event(id: id, references: []),
                pluginOrigin: currentScriptIsPluginOrigin,
                originPluginID: currentPluginID
            ))

        case .moveAway:
            // \4 - 相方キャラクターから離れる方向へ移動（UKADOC）
            playbackQueue.append(.moveAway)

        case .moveClose:
            // \5 - 相方キャラクターと接触する距離まで移動（UKADOC）
            playbackQueue.append(.moveClose)
        
        case .bootGhost:
            // \+ - Boot/call other ghost via SSTP
            // The ghost name should be specified in a following command or in context
            Log.debug("[GhostManager] Boot ghost command - attempting to boot ghost via SSTP")
            playbackQueue.append(.bootGhost)
        
        case .bootAllGhosts:
            // \_+ - sequential ghost switch (UKADOC). This is separate from
            // bootAllGhosts(), which remains an internal broadcast helper.
            Log.debug("[GhostManager] Sequential ghost switch command")
            playbackQueue.append(.bootAllGhosts)
        
        case .openPreferences:
            // \v - このスクリプト以降、最前面表示（stay-on-top）にする（UKADOC）。
            // 旧実装の「設定ウィンドウを開く」は誤り。
            playbackQueue.append(.deferredCommand { [weak self] in
                self?.setWindowState(state: "stayontop")
            })
        
        case .openURL:
            // \6 - execute SNTP correction action (ukadoc semantics)
            playbackQueue.append(.executeSNTPApply)
        
        case .openEmail:
            // \7 - begin SNTP sequence (same family as \![executesntp])
            playbackQueue.append(.executeSNTP)
        
        case .playSound(let filename):
            // \8[filename] - Play sound file
            playbackQueue.append(.playSound(filename))
        
        case .choiceQueue(let title, let id, let references):
            // A text-only \__q[...]…\__q is a balloon range, just like \q.
            // Keep the legacy queue for a standalone tag with no display text.
            if title.isEmpty {
                registerChoice(title: title, id: id, references: references)
            } else {
                handleChoiceCommand(args: [title, id] + references)
            }

        case .choiceQueueContent(let title, let id, let references, let body):
            let index = registerChoice(title: title, id: id, references: references)
            var start: Int?
            playbackQueue.append(.deferredCommand { [weak self] in
                guard let self else { return }
                start = self.getBalloonVM(for: self.currentScope).text.utf16.count
            })
            for element in body {
                switch element {
                case .text, .newline, .newlineVariation, .command("_l", _), .command("f", _), .command("_u", _):
                    sakuraEngine(engine, didEmit: element)
                case .command("_b", let args):
                    playbackQueue.append(.deferredCommand { [weak self] in
                        self?.handleBalloonImage(args: args, insideGhost: true)
                    })
                default:
                    continue
                }
            }
            playbackQueue.append(.deferredCommand { [weak self] in
                guard let self, let start else { return }
                self.attachChoiceAnchor(index: index, start: start, to: self.getBalloonVM(for: self.currentScope))
            })
        
        case .command(let name, let args):
            // SakuraScript タグは大文字小文字を区別する（\_V=再生完了待ち と \_v=再生 は別タグ）。
            // 下の switch は小文字化して照合するため、大文字を含むタグはここで先に分岐する。
            if name == "_V" {
                // \_V - 現在の音声・効果音・動画が完了するまで待つ。
                playbackQueue.append(.waitForAudio)
                break
            }
            switch name.lowercased() {
            case "w":
                if let first = args.first, let n = Int(first) {
                    if n >= 0 {
                        // \wN は1桁、Ourin拡張の \w[N] は数値全体。どちらも 50ms 単位。
                        playbackQueue.append(.wait(Double(n) * 0.05))
                    }
                } else {
                    // No arg: default pause
                    playbackQueue.append(.wait(defaultTypingInterval))
                }
            case "_w":
                if let first = args.first, let ms = Double(first) {
                    playbackQueue.append(.wait(ms/1000.0))
                }
            case "__w":
                if let first = args.first?.lowercased() {
                    if first == "clear" {
                        playbackQueue.append(.resetPrecise)
                    } else if first == "animation" {
                        // \__w[animation,ID] – wait until SERIKO animation with ID completes
                        if args.count >= 2, let animID = Int(args[1]) {
                            playbackQueue.append(.waitAnimation(animID))
                        }
                    } else if let ms = Double(first) {
                        playbackQueue.append(.waitUntil(ms/1000.0))
                    }
                }
            case "x":
                let noclear = (args.first?.lowercased() == "noclear")
                playbackQueue.append(.clickWait(noclear: noclear))
            case "_q":
                playbackQueue.append(.toggleQuickMode)
            case "__t":
                // \__t メタタグ: 教えてダイアログを開く（\![open,teachbox] と同等）
                playbackQueue.append(.deferredCommand {
                    self.showTeachBoxDialog()
                })
            case "__c":
                // \__c メタタグ: CommunicateBox を開く（\![open,communicatebox] と同等）
                playbackQueue.append(.deferredCommand {
                    self.showCommunicateBoxDialog(timeoutMs: nil, initialText: "")
                })
            case "_n":
                // \_n: 次の \_n まで自動折り返しを抑止する。
                // パース時ではなく再生キュー上で反映し、範囲内の本文だけに適用する。
                playbackQueue.append(.deferredCommand { [weak self] in
                    guard let self else { return }
                    let vm = self.getBalloonVM(for: self.currentScope)
                    vm.wordWrapEnabled.toggle()
                    Log.debug("[GhostManager] \\_n word wrap: \(vm.wordWrapEnabled)")
                })
            case "__v":
                // \__v[disable]...\__v / \__v[alternate,よみ]...\__v
                // パースだけで捨てず、後続テキストの音声合成状態へ反映する。
                playbackQueue.append(.voiceCommand(args))
            case "!":
                let security = emittedScriptSecurity
                if security.level != "local", Self.isTransferCommand(args) { return }
                Log.debug("[GhostManager] ! command=\(args.first ?? "") arguments=\(args.count)")
                if let first = args.first?.lowercased() {
                    if first == "gamepad" {
                        playbackQueue.append(.deferredCommand { [weak self, weak pad = keyboardGamepad] in
                            guard let self, let pad, self.keyboardGamepad === pad else { return }
                            self.sendKeyboardGamepad(pad.command(args, security: security))
                        })
                    } else if first == "raise" {
                        // \![raise,イベント名,Reference0,Reference1,...]
                        // raise は GET の返答スクリプトを現在のゴーストへ反映する。
                        if args.count >= 2 {
                            let eventName = args[1]
                            let refs = Array(args.dropFirst(2))
                            playbackQueue.append(.deferredCommand { [weak self] in
                                guard let self, !eventName.isEmpty else { return }
                                if let runtime = self.shioriRuntime, let timeout = runtime.deferredRaiseTimeout {
                                    self.deferTranslatedReply(.raise, runtime: runtime, timeout: timeout, event: eventName,
                                                              references: refs, security: security)
                                    return
                                }
                                self.dispatchLocalEvent(
                                    event: eventName,
                                    references: refs,
                                    notifyOnly: false,
                                    preserveFollowingPlayback: true,
                                    security: security
                                )
                            })
                        }
                    } else if first == "notify", args.count >= 2 {
                        // \![notify,event,ref0,ref1,...]
                        let eventName = args[1]
                        let refs = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.dispatchLocalEvent(event: eventName, references: refs, notifyOnly: true,
                                                     security: security)
                        })
                    } else if first == "raiseother", args.count >= 3 {
                        // \![raiseother,ghost,event,ref0,ref1,...]
                        let ghostSpec = args[1]
                        let eventName = args[2]
                        let refs = Array(args.dropFirst(3))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.raiseOtherGhostEvent(ghostSpec: ghostSpec, event: eventName, references: refs,
                                                       notifyOnly: false, security: security)
                        })
                    } else if first == "embed", args.count >= 2 {
                        // \![embed,event,ref0,ref1,...]
                        let eventName = args[1]
                        let refs = Array(args.dropFirst(2))
                        playbackQueue.append(.embeddedEvent(event: eventName, references: refs, security: security))
                    } else if first == "embedrestart", args.count >= 2 {
                        // \![embedrestart,event,ref0,ref1,...]（SSP 2.9.43）
                        let eventName = args[1]
                        let refs = Array(args.dropFirst(2))
                        playbackQueue.append(.embedRestart(event: eventName, references: refs, security: security))
                    } else if first == "timerraise", args.count >= 4 {
                        // \![timerraise,ms,repeat,event,ref0,ref1,...]
                        let intervalMs = Int(args[1]) ?? 0
                        let repeatSpec = args[2]
                        let eventName = args[3]
                        let refs = Array(args.dropFirst(4))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.scheduleLocalEventTimer(intervalMs: intervalMs, repeatSpec: repeatSpec, event: eventName,
                                                          references: refs, notifyOnly: false, security: security)
                        })
                    } else if first == "timernotify", args.count >= 4 {
                        // \![timernotify,ms,repeat,event,ref0,ref1,...]
                        let intervalMs = Int(args[1]) ?? 0
                        let repeatSpec = args[2]
                        let eventName = args[3]
                        let refs = Array(args.dropFirst(4))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.scheduleLocalEventTimer(intervalMs: intervalMs, repeatSpec: repeatSpec, event: eventName,
                                                          references: refs, notifyOnly: true, security: security)
                        })
                    } else if first == "timerraiseother", args.count >= 5 {
                        // \![timerraiseother,ms,repeat,ghost,event,ref0,ref1,...]
                        let intervalMs = Int(args[1]) ?? 0
                        let repeatSpec = args[2]
                        let ghostSpec = args[3]
                        let eventName = args[4]
                        let refs = Array(args.dropFirst(5))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.scheduleTimerRaiseOther(intervalMs: intervalMs, repeatSpec: repeatSpec, ghostSpec: ghostSpec,
                                                         event: eventName, references: refs, notifyOnly: false, security: security)
                        })
                    } else if first == "raiseplugin", args.count >= 3 {
                        // \![raiseplugin,plugin,event,ref0,ref1,...]
                        let pluginSpec = args[1]
                        let eventName = args[2]
                        let refs = Array(args.dropFirst(3))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.dispatchPluginEvent(pluginSpec: pluginSpec, event: eventName, references: refs, notifyOnly: false)
                        })
                    } else if first == "timerraiseplugin", args.count >= 5 {
                        // \![timerraiseplugin,ms,repeat,plugin,event,ref0,ref1,...]
                        let intervalMs = Int(args[1]) ?? 0
                        let repeatSpec = args[2]
                        let pluginSpec = args[3]
                        let eventName = args[4]
                        let refs = Array(args.dropFirst(5))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.scheduleTimerPluginEvent(intervalMs: intervalMs, repeatSpec: repeatSpec, pluginSpec: pluginSpec, event: eventName, references: refs, notifyOnly: false)
                        })
                    } else if first == "notifyother", args.count >= 3 {
                        // \![notifyother,ghost,event,ref0,ref1,...]
                        let ghostSpec = args[1]
                        let eventName = args[2]
                        let refs = Array(args.dropFirst(3))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.raiseOtherGhostEvent(ghostSpec: ghostSpec, event: eventName, references: refs,
                                                       notifyOnly: true, security: security)
                        })
                    } else if first == "timernotifyother", args.count >= 5 {
                        // \![timernotifyother,ms,repeat,ghost,event,ref0,ref1,...]
                        let intervalMs = Int(args[1]) ?? 0
                        let repeatSpec = args[2]
                        let ghostSpec = args[3]
                        let eventName = args[4]
                        let refs = Array(args.dropFirst(5))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.scheduleTimerRaiseOther(intervalMs: intervalMs, repeatSpec: repeatSpec, ghostSpec: ghostSpec,
                                                         event: eventName, references: refs, notifyOnly: true, security: security)
                        })
                    } else if first == "notifyplugin", args.count >= 3 {
                        // \![notifyplugin,plugin,event,ref0,ref1,...]
                        let pluginSpec = args[1]
                        let eventName = args[2]
                        let refs = Array(args.dropFirst(3))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.dispatchPluginEvent(pluginSpec: pluginSpec, event: eventName, references: refs, notifyOnly: true)
                        })
                    } else if first == "timernotifyplugin", args.count >= 5 {
                        // \![timernotifyplugin,ms,repeat,plugin,event,ref0,ref1,...]
                        let intervalMs = Int(args[1]) ?? 0
                        let repeatSpec = args[2]
                        let pluginSpec = args[3]
                        let eventName = args[4]
                        let refs = Array(args.dropFirst(5))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.scheduleTimerPluginEvent(intervalMs: intervalMs, repeatSpec: repeatSpec, pluginSpec: pluginSpec, event: eventName, references: refs, notifyOnly: true)
                        })
                    } else if first == "change", args.count >= 3 {
                        // \![change,ghost|shell|balloon,target]
                        let target = args[1].lowercased()
                        let value = args[2]
                        let options = Array(args.dropFirst(3))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            switch target {
                            case "ghost":
                                self.switchGhost(named: value, options: options)
                            case "shell":
                                _ = self.switchShell(named: value, raiseEvent: options.contains("--option=raise-event"), security: security)
                            case "balloon":
                                _ = self.switchBalloon(named: value, scope: self.currentScope, raiseEvent: true, security: security)
                            default:
                                Log.info("[GhostManager] Unsupported change target: \(target)")
                            }
                        })
                    } else if first == "call", args.count >= 3 {
                        // \![call,ghost,target(,--option=raise-event)]
                        let target = args[1].lowercased()
                        let value = args[2]
                        let options = Array(args.dropFirst(3))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self, target == "ghost" else { return }
                            self.callGhost(named: value, options: options)
                        })
                    } else if first == "get", args.count >= 2 {
                        let getType = args[1].lowercased()
                        if getType == "property", args.count >= 4 {
                            // \![get,property,イベント名,プロパティ名,...]
                            // UKADOC: 指定イベントをGETで発生させ、各プロパティ値を
                            // Reference0以降へ1つずつ渡す。
                            let eventName = args[2]
                            let propertyKeys = Array(args.dropFirst(3))
                            playbackQueue.append(.deferredCommand { [weak self] in
                                guard let self, !self.didShutdown, !eventName.isEmpty else { return }
                                let references = self.sakuraEngine.propertyManager.references(for: propertyKeys, from: self)
                                Log.debug("[GhostManager] Property get: \(propertyKeys.count) values, raising GET event: \(eventName)")
                                // A 204/empty GET is a complete result. Do not deliver the
                                // same callback again as a dialog fallback NOTIFY.
                                if let runtime = self.shioriRuntime {
                                    if let timeout = runtime.deferredScriptTimeout {
                                        self.deferTranslatedReply(.property, runtime: runtime, timeout: timeout, event: eventName,
                                                                references: references, security: security)
                                        return
                                    }
                                    guard let reply = runtime.request(method: "GET", id: eventName,
                                            headers: security.shioriHeaders(status: self.shioriStatusFlags()),
                                            refs: references, timeout: 4),
                                          reply.ok, reply.status == 200, let script = reply.value, !script.isEmpty,
                                          !self.didShutdown, self.shioriRuntime === runtime else { return }
                                    self.runNotifyScript(script, translationContext: .init(
                                        eventID: eventName, references: references,
                                        securityLevel: security.level, securityOrigin: security.origin))
                                } else {
                                    let params = Dictionary(uniqueKeysWithValues: references.enumerated().map {
                                        ("Reference\($0.offset)", $0.element)
                                    })
                                    EventBridge.shared.requestCustom(eventName, params: params, to: self, security: security)
                                }
                            })
                        } else {
                            let eventByGetType: [String: String] = [
                                "word": "OnGetWord",
                                "string": "OnGetString",
                                "integer": "OnGetInteger",
                                "wordcount": "OnGetWordCount",
                                "wordposition": "OnGetWordPosition"
                            ]
                            if let eventID = eventByGetType[getType] {
                                let references = Array(args.dropFirst(2))
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    guard let self else { return }
                                    Log.debug("[GhostManager] Dispatching SHIORI GET event: \(eventID), refs=\(references.count)")
                                    _ = self.requestDialogEvent(eventID: eventID, references: references,
                                                                security: security == .local ? nil : security)
                                })
                            }
                        }
                    } else if first == "set", args.count >= 3, args[1].lowercased() == "property" {
                        // \![set,property,プロパティ名,値]
                        // Set property value
                        let propertyKey = args[2]
                        let propertyValue = args.count >= 4 ? args[3] : ""
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            let success = self.sakuraEngine.propertyManager.set(propertyKey, value: propertyValue)
                            Log.debug("[GhostManager] Property set: \(propertyKey) = \(propertyValue), success: \(success)")
                        })
                    } else if first == "save", args.count >= 2, args[1].lowercased() == "wallpaper" {
                        // \![save,wallpaper] - save the current desktop wallpaper URLs
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.saveWallpaper()
                        })
                    } else if first == "restore", args.count >= 2, args[1].lowercased() == "wallpaper" {
                        // \![restore,wallpaper] - restore the saved desktop wallpaper URLs
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.restoreWallpaper()
                        })
                    } else if first == "quicksection", args.count >= 2 {
                        let v = args[1].lowercased()
                        playbackQueue.append(.setQuickMode(v == "1" || v == "true"))
                    } else if first == "wait", args.count >= 2, args[1].lowercased() == "syncobject" {
                        let name = args.count >= 3 ? args[2] : ""
                        let timeout = args.count >= 4 ? (Double(args[3]) ?? 0) : 0
                        let delay = timeout <= 0 ? TimeInterval.infinity : timeout/1000.0
                        playbackQueue.append(.waitForSyncObject(
                            name: name,
                            timeout: delay,
                            generation: playbackGeneration
                        ))
                    } else if first == "wait", args.count >= 2, args[1].lowercased() == "timer" {
                        // \![wait,timer,ms]
                        if args.count >= 3, let ms = Double(args[2]) {
                            playbackQueue.append(.wait(max(0, ms / 1000.0)))
                        }
                    } else if first == "signal", args.count >= 2, args[1].lowercased() == "syncobject" {
                        let name = args.count >= 3 ? args[2] : ""
                        playbackQueue.append(.deferredCommand {
                            SyncCenter.shared.signal(name: name)
                        })
                    } else if first == "input", args.count >= 2 {
                        // Compatibility aliases: \![input,*]
                        let inputType = args[1].lowercased()
                        let rawInputArguments = Array(args.dropFirst(2))
                        let parsed = parseCommandArguments(rawInputArguments)
                        let inputOptions = inputDialogOptions(from: rawInputArguments)
                        let id = parsed.positionals.first ?? parsed.options["id"] ?? "input"
                        let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                            ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)

                        if inputType == "textbox" || inputType == "text" {
                            let initialText = parsed.options["text"]
                                ?? (parsed.positionals.count >= 3 ? parsed.positionals[2] : "")
                            playbackQueue.append(.deferredCommand {
                                self.showInputBoxDialog(id: id, timeoutMs: timeoutMs, initialText: initialText, options: inputOptions)
                            })
                        } else if inputType == "pass" || inputType == "password" {
                            let initialText = parsed.options["text"]
                                ?? (parsed.positionals.count >= 3 ? parsed.positionals[2] : "")
                            playbackQueue.append(.deferredCommand {
                                self.showPasswordInputDialog(id: id, timeoutMs: timeoutMs, initialText: initialText, options: inputOptions)
                            })
                        } else if inputType == "date" {
                            let csv = parsed.options["text"]?.split(separator: ",").map(String.init) ?? []
                            let year = csv.count >= 1 ? Int(csv[0]) : (parsed.positionals.count >= 3 ? Int(parsed.positionals[2]) : nil)
                            let month = csv.count >= 2 ? Int(csv[1]) : (parsed.positionals.count >= 4 ? Int(parsed.positionals[3]) : nil)
                            let day = csv.count >= 3 ? Int(csv[2]) : (parsed.positionals.count >= 5 ? Int(parsed.positionals[4]) : nil)
                            playbackQueue.append(.deferredCommand {
                                self.showDateInputDialog(id: id, timeoutMs: timeoutMs, year: year, month: month, day: day, options: inputOptions)
                            })
                        } else if inputType == "choice" {
                            let choices = parsed.positionals.count >= 3
                                ? Array(parsed.positionals.dropFirst(2))
                                : parsed.options["choices"]?.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } ?? []
                            playbackQueue.append(.deferredCommand {
                                self.showChoiceInputDialog(id: id, timeoutMs: timeoutMs, choices: choices, options: inputOptions)
                            })
                        } else if inputType == "capture" {
                            // Minimal compatibility: route to text input and raise OnUserInput.
                            let initialText = parsed.options["text"]
                                ?? (parsed.positionals.count >= 3 ? parsed.positionals[2] : "")
                            playbackQueue.append(.deferredCommand {
                                self.showInputBoxDialog(id: id, timeoutMs: timeoutMs, initialText: initialText, options: inputOptions)
                            })
                        }
                    } else if first == "file", args.count >= 2 {
                        let fileAction = args[1].lowercased()
                        if fileAction == "open" {
                            let eventID = args.count >= 3 ? args[2] : ""
                            playbackQueue.append(.deferredCommand {
                                self.showSystemDialog(type: "open", parameters: ["--id=\(eventID)"])
                            })
                        } else if fileAction == "save" {
                            let eventID = args.count >= 3 ? args[2] : ""
                            playbackQueue.append(.deferredCommand {
                                self.showSystemDialog(type: "save", parameters: ["--id=\(eventID)"])
                            })
                        }
                    } else if first == "hide" {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.setCurrentWindowHidden(true)
                        })
                    } else if first == "show" {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.setCurrentWindowHidden(false)
                        })
                    } else if first == "focus" {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.focusCurrentWindow()
                        })
                    } else if first == "b" {
                        // \![b] compatibility: bring/focus current window.
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.focusCurrentWindow()
                        })
                    } else if first == "minimize" {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.setWindowState(state: "minimize")
                        })
                    } else if first == "maximize" {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.maximizeCurrentWindow()
                        })
                    } else if ["*", "#", "x", "<", ">"].contains(first) {
                        // \![*] は choice marker ではなく、バルーンに設定された
                        // SSTP/通信マーカーを表示するコマンド（%* も同じ経路）。
                        let marker: String
                        switch first {
                        case "*": marker = "*"
                        case "#": marker = "#"
                        case "x": marker = "X"
                        case "<": marker = "<"
                        case ">": marker = ">"
                        default: marker = first
                        }
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.setBalloonMarker(marker)
                        })
                    } else if first == "open", args.count >= 2,
                              currentPlaybackIsExternal,
                              !Self.isExternallyAllowedOpenCommand(args) {
                        rejectExternalScriptCommand("open,\(args[1].lowercased())")
                    } else if first == "open", args.count >= 2 {
                        let openType = args[1].lowercased()
                        switch openType {
                        case "configurationdialog", "config":
                            // \![open,configurationdialog,setup] / \![open,config,setup]
                            if args.count >= 3, args[2].lowercased() == "setup" {
                                playbackQueue.append(.deferredCommand {
                                    self.showNameInputDialog()
                                })
                            } else {
                                playbackQueue.append(.deferredCommand {
                                    self.showSettings()
                                })
                            }
                        case "inputbox", "scriptbox", "textareabox":
                            let rawInputArguments = Array(args.dropFirst(2))
                            let parsed = parseCommandArguments(rawInputArguments)
                            let inputOptions = inputDialogOptions(from: rawInputArguments)
                            let id = parsed.positionals.first ?? parsed.options["id"] ?? openType
                            let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                                ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                            let initialText = parsed.options["text"]
                                ?? (parsed.positionals.count >= 3 ? parsed.positionals[2] : "")
                            playbackQueue.append(.deferredCommand {
                                if openType == "inputbox" {
                                    self.showInputBoxDialog(id: id, timeoutMs: timeoutMs, initialText: initialText, options: inputOptions)
                                } else {
                                    self.openScriptTextDialog(id: id, multiline: openType == "textareabox", timeoutMs: timeoutMs,
                                                              text: initialText, placeholder: parsed.options["placeholder"] ?? "", options: inputOptions)
                                }
                            })
                        case "passwordinput":
                            let rawInputArguments = Array(args.dropFirst(2))
                            let parsed = parseCommandArguments(rawInputArguments)
                            let inputOptions = inputDialogOptions(from: rawInputArguments)
                            let id = parsed.positionals.first ?? parsed.options["id"] ?? "passwordinput"
                            let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                                ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                            let initialText = parsed.options["text"]
                                ?? (parsed.positionals.count >= 3 ? parsed.positionals[2] : "")
                            playbackQueue.append(.deferredCommand {
                                self.showPasswordInputDialog(id: id, timeoutMs: timeoutMs, initialText: initialText, options: inputOptions)
                            })
                        case "dateinput":
                            let rawInputArguments = Array(args.dropFirst(2))
                            let parsed = parseCommandArguments(rawInputArguments)
                            let inputOptions = inputDialogOptions(from: rawInputArguments)
                            let id = parsed.positionals.first ?? parsed.options["id"] ?? "dateinput"
                            let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                                ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                            let csv = parsed.options["text"]?.split(separator: ",").map(String.init) ?? []
                            let year = csv.count >= 1 ? Int(csv[0]) : (parsed.positionals.count >= 3 ? Int(parsed.positionals[2]) : nil)
                            let month = csv.count >= 2 ? Int(csv[1]) : (parsed.positionals.count >= 4 ? Int(parsed.positionals[3]) : nil)
                            let day = csv.count >= 3 ? Int(csv[2]) : (parsed.positionals.count >= 5 ? Int(parsed.positionals[4]) : nil)
                            playbackQueue.append(.deferredCommand {
                                self.showDateInputDialog(id: id, timeoutMs: timeoutMs, year: year, month: month, day: day, options: inputOptions)
                            })
                        case "sliderinput":
                            let rawInputArguments = Array(args.dropFirst(2))
                            let parsed = parseCommandArguments(rawInputArguments)
                            let inputOptions = inputDialogOptions(from: rawInputArguments)
                            let id = parsed.positionals.first ?? parsed.options["id"] ?? "sliderinput"
                            let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                                ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                            let csv = parsed.options["text"]?.split(separator: ",").map(String.init) ?? []
                            let initial = csv.count >= 1 ? Double(csv[0]) : (parsed.positionals.count >= 3 ? Double(parsed.positionals[2]) : nil)
                            let min = csv.count >= 2 ? Double(csv[1]) : (parsed.positionals.count >= 4 ? Double(parsed.positionals[3]) : nil)
                            let max = csv.count >= 3 ? Double(csv[2]) : (parsed.positionals.count >= 5 ? Double(parsed.positionals[4]) : nil)
                            playbackQueue.append(.deferredCommand {
                                self.showSliderInputDialog(id: id, timeoutMs: timeoutMs, initial: initial, min: min, max: max, options: inputOptions)
                            })
                        case "timeinput":
                            let rawInputArguments = Array(args.dropFirst(2))
                            let parsed = parseCommandArguments(rawInputArguments)
                            let inputOptions = inputDialogOptions(from: rawInputArguments)
                            let id = parsed.positionals.first ?? parsed.options["id"] ?? "timeinput"
                            let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                                ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                            let csv = parsed.options["text"]?.split(separator: ",").map(String.init) ?? []
                            let hour = csv.count >= 1 ? Int(csv[0]) : (parsed.positionals.count >= 3 ? Int(parsed.positionals[2]) : nil)
                            let minute = csv.count >= 2 ? Int(csv[1]) : (parsed.positionals.count >= 4 ? Int(parsed.positionals[3]) : nil)
                            let second = csv.count >= 3 ? Int(csv[2]) : (parsed.positionals.count >= 5 ? Int(parsed.positionals[4]) : nil)
                            playbackQueue.append(.deferredCommand {
                                self.showTimeInputDialog(id: id, timeoutMs: timeoutMs, hour: hour, minute: minute, second: second, options: inputOptions)
                            })
                        case "ipinput":
                            let rawInputArguments = Array(args.dropFirst(2))
                            let parsed = parseCommandArguments(rawInputArguments)
                            let inputOptions = inputDialogOptions(from: rawInputArguments)
                            let id = parsed.positionals.first ?? parsed.options["id"] ?? "ipinput"
                            let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                                ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                            let initialText: String = {
                                if let text = parsed.options["text"] {
                                    return text
                                }
                                if parsed.positionals.count >= 6 {
                                    return parsed.positionals[2...5].joined(separator: ",")
                                }
                                return parsed.positionals.count >= 3 ? parsed.positionals[2] : ""
                            }()
                            playbackQueue.append(.deferredCommand {
                                self.showIPInputDialog(id: id, timeoutMs: timeoutMs, initialText: initialText, options: inputOptions)
                            })
                        case "dialog":
                            if args.count >= 3 {
                                let dialogType = args[2].lowercased()
                                let params = Array(args.dropFirst(3))
                                playbackQueue.append(.deferredCommand {
                                    self.showSystemDialog(type: dialogType, parameters: params)
                                })
                            }
                        case "teachbox":
                            // \![open,teachbox]
                            playbackQueue.append(.deferredCommand {
                                self.showTeachBoxDialog()
                            })
                        case "communicatebox":
                            let rawCommunicateArguments = Array(args.dropFirst(2))
                            let parsed = parseCommandArguments(rawCommunicateArguments)
                            let initialText = parsed.options["text"] ?? parsed.positionals.first ?? ""
                            let timeoutMs = parsed.options["timeout"].flatMap(Int.init)
                                ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                            playbackQueue.append(.deferredCommand {
                                self.showCommunicateBoxDialog(timeoutMs: timeoutMs, initialText: initialText)
                            })
                        case "addressbar":
                            playbackQueue.append(.deferredCommand {
                                self.openAddressBar()
                            })
                        case "errorlog":
                            playbackQueue.append(.deferredCommand {
                                self.openErrorLogViewer()
                            })
                        case "pictureviewer":
                            let path = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openPictureViewer(path: path)
                            })
                        case "archiveviewer":
                            let path = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openArchiveViewer(path: path)
                            })
                        case "backlogviewer":
                            playbackQueue.append(.deferredCommand {
                                self.openBacklogViewer()
                            })
                        case "browser":
                            if args.count >= 3, currentPlaybackIsExternal, !Self.isExternallyOpenableURL(args[2]) {
                                rejectExternalScriptCommand("open,browser")
                            } else if args.count >= 3 {
                                let target = args[2]
                                playbackQueue.append(.deferredCommand {
                                    self.openURL(target)
                                })
                            }
                        case "http":
                            if args.count >= 3 {
                                let params = Array(args.dropFirst(2))
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.executeCommandAtPlaybackPosition {
                                        self?.executeHTTP(subcommand: "http-get", params: params)
                                    }
                                })
                            }
                        case "send":
                            if args.count >= 3 {
                                let target = args[2]
                                let body = args.count >= 4 ? args[3] : ""
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.executeCommandAtPlaybackPosition {
                                        self?.executeHTTP(subcommand: "http-post", params: [target, body])
                                    }
                                })
                            }
                        case "mailer":
                            if args.count >= 3 {
                                let target = args[2]
                                playbackQueue.append(.deferredCommand {
                                    self.openEmail(target)
                                })
                            }
                        case "editor", "file":
                            let parsed = parseCommandArguments(Array(args.dropFirst(2)))
                            let path = parsed.positionals.first ?? parsed.options["path"] ?? ""
                            if !path.isEmpty {
                                let line = parsed.options["line"].flatMap(Int.init)
                                    ?? (parsed.positionals.count >= 2 ? Int(parsed.positionals[1]) : nil)
                                let app = parsed.options["app"]
                                let allowExternal = parsed.flags.contains("allow-external")
                                    || (parsed.options["allow-external"]?.lowercased() == "1")
                                    || (parsed.options["allow-external"]?.lowercased() == "true")
                                playbackQueue.append(.deferredCommand {
                                    self.openFilePath(path: path, line: line, appName: app, allowExternal: allowExternal)
                                })
                            }
                        case "explorer":
                            if args.count >= 4 {
                                let kind = args[2].lowercased()
                                let name = args[3]
                                playbackQueue.append(.deferredCommand {
                                    self.openInstalledTypeDirectory(type: kind, name: name)
                                })
                            } else if args.count >= 3 {
                                let path = args[2]
                                playbackQueue.append(.deferredCommand {
                                    self.revealInExplorer(path)
                                })
                            }
                        case "ghostexplorer":
                            let name = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                if let name, !name.isEmpty {
                                    self.openInstalledTypeDirectory(type: "ghost", name: name)
                                } else {
                                    DispatchQueue.main.async { GhostExplorerWindow.show() }
                                }
                            })
                        case "shellexplorer":
                            let name = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openInstalledTypeDirectory(type: "shell", name: name)
                            })
                        case "balloonexplorer":
                            let name = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openInstalledTypeDirectory(type: "balloon", name: name)
                            })
                        case "headlinesensorexplorer":
                            let name = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openInstalledTypeDirectory(type: "headline", name: name)
                            })
                        case "pluginexplorer":
                            let name = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openInstalledTypeDirectory(type: "plugin", name: name)
                            })
                        case "calendar":
                            playbackQueue.append(.deferredCommand {
                                CalendarWindowController.shared.show()
                            })
                        case "rateofusegraph", "rateofusegraphballoon", "rateofusegraphtotal":
                            playbackQueue.append(.deferredCommand {
                                self.openRateOfUseGraph(kind: openType)
                            })
                        case "messenger":
                            playbackQueue.append(.deferredCommand {
                                self.showCommunicateBox()
                            })
                        case "readme":
                            let readmeType = args.count >= 3 ? args[2] : nil
                            let readmeName = args.count >= 4 ? args[3] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openGhostReadme(type: readmeType, name: readmeName)
                            })
                        case "terms":
                            playbackQueue.append(.deferredCommand {
                                self.handleGhostTermsConsent()
                            })
                        case "help":
                            let helpID = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand {
                                self.openHelp(dialogID: helpID)
                            })
                        case "developer", "shiorirequest", "dressupexplorer":
                            playbackQueue.append(.deferredCommand {
                                self.openDeveloperTool(openType)
                            })
                        case "surfacetest":
                            playbackQueue.append(.deferredCommand {
                                self.openSurfaceTestWindow()
                            })
                        case "aigraph":
                            playbackQueue.append(.deferredCommand {
                                self.openAIGraph()
                            })
                        default:
                            // \![open,URL] は未知のサブコマンドとして捨てず、URLとして委譲する。
                            if currentPlaybackIsExternal && !Self.isExternallyOpenableURL(args[1]) {
                                rejectExternalScriptCommand("open,url")
                            } else {
                                playbackQueue.append(.deferredCommand {
                                    self.openURL(args[1])
                                })
                            }
                        }
                    } else if first == "close", args.count >= 2 {
                        let closeType = args[1].lowercased()
                        let params = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            switch closeType {
                            case "inputbox", "scriptbox":
                                // \![close,scriptbox,ID] も \![close,inputbox] と同じく
                                // キャンセルイベントを発生させずに閉じる。
                                let id = params.first ?? closeType
                                _ = self.closeInputDialog(id: id)
                                self.closeScriptTextDialogs(id: id, multiline: false)
                            case "textareabox":
                                let id = params.first ?? closeType
                                _ = self.closeTextAreaDialog(id: id)
                                self.closeScriptTextDialogs(id: id, multiline: true)
                            case "communicatebox":
                                self.closeCommunicateBoxDialog()
                            case "dialog":
                                let id = params.first ?? ""
                                self.emitSystemDialogCancel(type: "dialog", eventID: id)
                            case "teachbox":
                                // スクリプトから閉じた場合は OnTeachInputCancel を発生させない。
                                self.closeTeachBoxDialog()
                            case "websocket":
                                self.closeWebSocket(params: params)
                            default:
                                break
                            }
                        })
                    } else if first == "send", args.count >= 2 {
                        // \![send,websocket,URL,data] / \![send,websocket-binary,URL,base64]
                        let sendType = args[1].lowercased()
                        let params = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            if sendType == "websocket" {
                                self.sendWebSocket(params: params, binary: false)
                            } else if sendType == "websocket-binary" {
                                self.sendWebSocket(params: params, binary: true)
                            }
                        })
                    } else if first == "cancel", args.count >= 2 {
                        // \![cancel,websocket,URL] / \![cancel,http,URL]
                        let cancelType = args[1].lowercased()
                        let params = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            if cancelType == "websocket" {
                                self.cancelWebSocket(params: params)
                            } else if cancelType == "ical" {
                                self.cancelHTTPStreaming(params: params)
                            } else if cancelType == "filewatch" {
                                self.fileWatchRegistry?.cancel(path: params.first ?? "")
                            } else if cancelType == "http" {
                                self.cancelHTTPStreaming(params: params)
                            }
                        })
                    } else if first == "enter", args.count >= 2 {
                        let enterType = args[1].lowercased()
                        let params = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            switch enterType {
                            case "selectmode":
                                self.enterSelectMode(params: params)
                            case "selectrect":
                                self.enterSelectMode(params: ["rect"] + params)
                            case "collisionmode":
                                self.enterCollisionMode()
                            case "passivemode":
                                self.enterPassiveMode()
                            case "inductionmode":
                                self.enterInductionMode(params: params)
                            case "nouserbreakmode":
                                self.enterNoUserBreakMode()
                            case "onlinemode":
                                self.enterOnlineMode(scope: self.currentScope)
                            default:
                                break
                            }
                        })
                    } else if first == "leave", args.count >= 2 {
                        let leaveType = args[1].lowercased()
                        let params = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            switch leaveType {
                            case "selectmode":
                                self.leaveSelectMode(params: params)
                            case "collisionmode":
                                self.leaveCollisionMode()
                            case "passivemode":
                                self.leavePassiveMode()
                            case "inductionmode":
                                self.leaveInductionMode()
                            case "nouserbreakmode":
                                self.leaveNoUserBreakMode()
                            case "onlinemode":
                                self.leaveOnlineMode(scope: self.currentScope)
                            default:
                                break
                            }
                        })
                    } else if first == "sound", args.count >= 2 {
                        // \![sound,*]
                        let subcmd = args[1].lowercased()
                        if subcmd == "wait" {
                            // UKADOC: sound,wait is equivalent to _V.  It must be
                            // evaluated during playback, after preceding play/load
                            // commands have taken effect, not while the whole script
                            // is still being tokenized.
                            playbackQueue.append(.waitForAudio)
                        } else {
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.executeSoundCommand(args: args)
                            })
                        }
                    } else if first == "set", args.count >= 2 {
                        // Handle \![set,*] commands
                        let subcmd = args[1].lowercased()
                        switch subcmd {
                        case "scaling":
                            playbackQueue.append(.setScaling(args))
                        case "syncobject":
                            if args.count >= 3 {
                                let name = args[2]
                                playbackQueue.append(.deferredCommand {
                                    SyncCenter.shared.set(name: name)
                                })
                            }
                        case "alpha":
                            playbackQueue.append(.setAlpha(args))
                        case "alignmentondesktop", "alignmenttodesktop":
                            // \![set,alignmenttodesktop,direction]
                            if args.count >= 3 {
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setDesktopAlignment(from: Array(args.dropFirst(2)))
                                })
                            }
                        case "position":
                            // \![set,position,x,y,scopeID]
                            if args.count >= 5, let x = Int(args[2]), let y = Int(args[3]), let scopeID = Int(args[4]) {
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setWindowPosition(x: x, y: y, scopeID: scopeID)
                                })
                            }
                        case "zorder":
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.executeSetZOrderCommand(args: args)
                            })
                        case "sticky-window":
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.executeSetStickyWindowCommand(args: args)
                            })
                        case "timerinterval":
                            if args.count >= 3, let ms = Double(args[2]) {
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.typingInterval = max(0, ms / 1000.0)
                                })
                            }
                        case "balloonoffset":
                            // \![set,balloonoffset,x,y]
                            if args.count >= 4 {
                                let xValue = args[2]
                                let yValue = args[3]
                                let isRelative = xValue.hasPrefix("@") || yValue.hasPrefix("@")
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.handleBalloonOffset(x: xValue, y: yValue, isRelative: isRelative)
                                })
                            }
                        case "balloonalign":
                            // \![set,balloonalign,direction]
                            if args.count >= 3 {
                                let direction = args[2].lowercased()
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.handleBalloonAlignment(direction: direction)
                                })
                            }
                        case "autoscroll":
                            // \![set,autoscroll,0/1/true/false]
                            if args.count >= 3 {
                                let value = args[2].lowercased()
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    guard let self,
                                          let vm = self.balloonViewModels[self.currentScope] else { return }
                                    vm.autoscrollEnabled = !["0", "false", "disable", "disabled", "off"].contains(value)
                                    Log.debug("[GhostManager] Autoscroll set to: \(vm.autoscrollEnabled)")
                                })
                            }
                        case "balloontimeout":
                            // \![set,balloontimeout,time]。省略時は既定値へ戻す。
                            let value = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.applyBalloonTimeout(value)
                            })
                        case "choicetimeout":
                            // \![set,choicetimeout,time]
                            if args.count >= 3, let timeoutMs = Double(args[2]) {
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    guard let self else { return }
                                    // \* で「このスクリプトの選択肢をタイムアウトさせない」指定中は上書きしない
                                    if !self.choiceTimeoutDisabled {
                                        self.choiceTimeout = timeoutMs > 0 ? timeoutMs / 1000.0 : nil
                                    }
                                    Log.debug("[GhostManager] Choice timeout set to: \(self.choiceTimeout ?? -1)s")
                                })
                            }
                        case "balloonwait":
                            // \![set,balloonwait,倍率]。数値/%/msを文字送りへ反映する。
                            let value = args.count >= 3 ? args[2] : nil
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.applyBalloonWait(value)
                            })
                        case "balloonmarker":
                            if args.count >= 3 {
                                let marker = args[2]
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setBalloonMarker(marker)
                                })
                            }
                        case "balloonnum":
                            // \![set,balloonnum,file,current,max]。各引数は省略可。
                            let fileName = args.count >= 3 ? args[2] : ""
                            let current = args.count >= 4 ? args[3] : ""
                            let maximum = args.count >= 5 ? args[4] : ""
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.setBalloonNumber(fileName: fileName, current: current, maximum: maximum)
                            })
                        case "wallpaper":
                            // \![set,wallpaper,filename,options]
                            let filename = args.count >= 3 ? args[2] : ""
                            let options = args.count >= 4 ? Array(args.dropFirst(3)) : []
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.setWallpaper(filename: filename, options: options)
                            })
                        case "tasktrayicon", "trayicon":
                            // \![set,tasktrayicon,filename,text,--duration=ms,--runcount=n]
                            if args.count >= 3 {
                                let filename = args[2]
                                let text = args.count >= 4 ? args[3] : ""
                                let options = Array(args.dropFirst(4))
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setTaskTrayIcon(filename: filename, text: text, options: options)
                                })
                            }
                        case "trayballoon":
                            // \![set,trayballoon,options...]
                            let options = Array(args.dropFirst(2))
                            // プラグインが出したバルーンのクリック・タイムアウトはそのプラグインへ返す（SSP 互換）。
                            let pluginOrigin = currentPluginID
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.setTrayBalloon(options: options, pluginOrigin: pluginOrigin)
                            })
                        case "otherghosttalk":
                            // \![set,otherghosttalk,true/false/before/after]
                            if args.count >= 3 {
                                let mode = args[2]
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setOtherGhostTalk(mode: mode)
                                })
                            }
                        case "othersurfacechange":
                            // \![set,othersurfacechange,true/false]
                            if args.count >= 3 {
                                let value = args[2].lowercased()
                                let enabled = value == "true" || value == "1" || value == "on"
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setOtherSurfaceChange(enabled: enabled)
                                })
                            }
                        case "windowstate":
                            // \![set,windowstate,stayontop/!stayontop/minimize]
                            if args.count >= 3 {
                                let state = args[2]
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setWindowState(state: state)
                                })
                            }
                        case "shioridebugmode":
                            if args.count >= 3 {
                                let enabled = args[2].lowercased() == "1" || args[2].lowercased() == "true" || args[2].lowercased() == "on"
                                playbackQueue.append(.deferredCommand {
                                    UserDefaults.standard.set(enabled, forKey: "OurinShioriDebugMode")
                                    EventBridge.shared.notifyCustom("OnShioriDebugModeChanged", refs: ["enabled": enabled ? "1" : "0"])
                                })
                            }
                        case "serikotalk":
                            if args.count >= 3 {
                                let mode = args[2]
                                playbackQueue.append(.deferredCommand { [weak self] in
                                    self?.setSerikoTalk(mode: mode)
                                })
                            }
                        default:
                            break
                        }
                    } else if first == "reset" {
                        // \![reset,*] と \![reset]（z-order/sticky の両方を解除）
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            if args.count >= 2 {
                                let subcmd = args[1].lowercased()
                                switch subcmd {
                                case "syncobject":
                                    if args.count >= 3 {
                                        SyncCenter.shared.reset(name: args[2])
                                    }
                                case "position":
                                    // \![reset,position] - unlock position
                                    self.resetWindowPosition()
                                case "zorder":
                                    // \![reset,zorder] - reset to default z-order
                                    self.resetWindowZOrder()
                                case "sticky-window":
                                    // \![reset,sticky-window] - unlink windows
                                    self.resetStickyWindow()
                                default:
                                    break
                                }
                            } else {
                                self.resetWindowZOrder()
                                self.resetStickyWindow()
                            }
                        })
                    } else if first == "bind" || first == "bind-noevent", args.count >= 2 {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeBindCommand(args: args)
                        })
                    } else if first == "reload", args.count >= 2, args[1].lowercased() == "surfaces.txt" {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.reloadSurfacesDefinition()
                        })
                    } else if first == "lock", args.count >= 2 {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeLockCommand(args: args)
                        })
                    } else if first == "unlock", args.count >= 2 {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeUnlockCommand(args: args)
                        })
                    } else if first == "execute", args.count >= 2, args[1].lowercased() == "schedule-add" {
                        let params = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self, !self.didShutdown else { return }
                            let result = EventBridge.shared.addGhostSchedule(params, security: security)
                            self.dispatchLocalEvent(event: result.event, references: result.references, notifyOnly: false,
                                                    preserveFollowingPlayback: true, security: security)
                        })
                    } else if first == "execute", args.count >= 2 {
                        let isExternal = currentPlaybackIsExternal
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeSakuraScriptExecuteCommand(args: args, isExternal: isExternal)
                        })
                    } else if first == "create", args.count >= 2 {
                        let createType = args[1].lowercased()
                        if createType == "shortcut" {
                            let params = Array(args.dropFirst(2))
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.executeCreateShortcut(params: params)
                            })
                        }
                    } else if first == "clipboard", args.count >= 2 {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeClipboardCommand(args: args, security: security)
                        })
                    } else if first == "systemmessage" || (first == "system" && args.count >= 2 && args[1].lowercased() == "message") {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeSystemMessageCommand(first: first, args: args)
                        })
                    } else if first == "quicksession" {
                        // \![quicksession,true/false] - enable/disable quick session mode
                        let enabled = args.count >= 2 && args[1].lowercased() == "true"
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.quickSessionEnabled = enabled
                            Log.debug("[GhostManager] Quick session mode: \(enabled)")
                        })
                    } else if first == "executesntp" {
                        // \![executesntp] - execute SNTP time synchronization
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeSNTP()
                        })
                    } else if first == "biff" {
                        // \![biff(,account)] - check for new mail
                        let account = args.count >= 2 ? args[1] : nil
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeBiff(account: account)
                        })
                    } else if first == "updatebymyself" {
                        // \![updatebymyself(,options...)] - options must not be discarded.
                        let options = Array(args.dropFirst())
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeUpdate(target: "self", options: options)
                        })
                    } else if first == "update" {
                        // \![update,http,url] or \![update,target,options...]
                        if args.count >= 3, args[1].lowercased() == "http" {
                            let params = Array(args.dropFirst(2))
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.executeCommandAtPlaybackPosition {
                                    self?.executeHTTP(subcommand: "http-get", params: params)
                                }
                            })
                        } else {
                            let target = args.count >= 2 ? args[1] : "platform"
                            let options = Array(args.dropFirst(2))
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.executeUpdate(target: target, options: options)
                            })
                        }
                    } else if first == "updateother" {
                        // \![updateother,target/options...] - preserve check/test/reason options.
                        let options = Array(args.dropFirst())
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeUpdate(target: "other", options: options)
                        })
                    } else if first == "vanishbymyself" {
                        // \![vanishbymyself[,ghostName]][,--option=query]
                        let rawOptions = Array(args.dropFirst())
                        let parsed = parseCommandArguments(rawOptions)
                        let query = parsed.flags.contains("query") ||
                            parsed.options["option"]?.lowercased() == "query"
                        let nextGhostName = parsed.positionals.first
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeVanish(
                                uninstall: true,
                                nextGhostName: nextGhostName,
                                query: query
                            )
                        })
                    } else if first == "reloadsurface" {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeReloadSurface()
                        })
                    } else if first == "reload", args.count >= 2 {
                        let target = args[1]
                        let params = Array(args.dropFirst(2))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeReload(target: target, params: params)
                        })
                    } else if first == "unload", args.count >= 2 {
                        let target = args[1]
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeUnload(target: target)
                        })
                    } else if first == "load", args.count >= 2 {
                        let target = args[1]
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeLoad(target: target)
                        })
                    } else if first == "anim", args.count >= 2 {
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeAnimationCommand(args: args)
                        })
                    } else if first == "effect", args.count >= 2 {
                        // \![effect,plugin,speed,params] - apply effect plugin
                        let plugin = args[1]
                        let speed = args.count >= 3 ? Double(args[2]) ?? 1.0 : 1.0
                        let params = Array(args.dropFirst(3))
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.applyEffect(plugin: plugin, speed: speed, params: params, surfaceID: nil)
                        })
                    } else if first == "effect2", args.count >= 3 {
                        // \![effect2,surfaceID,plugin,speed,params] - apply effect to specific surface
                        if let surfaceID = Int(args[1]) {
                            let plugin = args[2]
                            let speed = args.count >= 4 ? Double(args[3]) ?? 1.0 : 1.0
                            let params = Array(args.dropFirst(4))
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.applyEffect(plugin: plugin, speed: speed, params: params, surfaceID: surfaceID)
                            })
                        }
                    } else if first == "filter" {
                        if args.count >= 2 {
                            // \![filter,plugin,time,params] - apply filter plugin
                            let plugin = args[1]
                            let time = args.count >= 3 ? Double(args[2]) ?? 0 : 0
                            let params = Array(args.dropFirst(3))
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.applyFilter(plugin: plugin, time: time, params: params)
                            })
                        } else {
                            // \![filter] - clear all filters
                            playbackQueue.append(.deferredCommand { [weak self] in
                                self?.clearFilters()
                            })
                        }
                    } else if first == "move" || first == "moveasync" {
                        let params = Array(args.dropFirst(args.dropFirst().first?.lowercased() == "window" ? 2 : 1))
                        let asynchronous = first == "moveasync"
                        playbackQueue.append(.deferredCommand { [weak self] in
                            self?.executeMoveCommand(args: params, async: asynchronous, security: security)
                        })
                    } else if first == "resize" {
                        let params = Array(args.dropFirst())
                        playbackQueue.append(.deferredCommand { [weak self] in
                            guard let self else { return }
                            if params.first?.lowercased() == "window" {
                                self.executeResizeCommand(args: Array(params.dropFirst()))
                            } else {
                                self.executeResizeCommand(args: params)
                            }
                        })
                    }
                }
            case "b":
                // フォールバック付き \b はパーサーが保持した候補を選択する。
                let candidates = args.compactMap { value -> Int? in
                    if let id = Int(value) { return id }
                    let prefix = "--fallback="
                    guard value.lowercased().hasPrefix(prefix) else { return nil }
                    return Int(value.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces))
                }
                if !candidates.isEmpty {
                    playbackQueue.append(.deferredCommand { [weak self] in
                        guard let self else { return }
                        self.switchBalloon(to: candidates, scope: self.currentScope)
                        Log.debug("[GhostManager] Switching to balloon ID with command candidates: \(candidates)")
                    })
                } else {
                    Log.info("[GhostManager] Invalid balloon fallback command: \(args)")
                }
            case "_s":
                playbackQueue.append(.deferredCommand { [weak self] in
                    guard let self else { return }
                    if args.isEmpty {
                        self.syncEnabled.toggle()
                        if self.syncEnabled && self.syncScopes.isEmpty { self.syncScopes = [0,1] }
                        if !self.syncEnabled { self.syncScopes = [] }
                    } else {
                        self.syncEnabled = true
                        self.syncScopes = Set(args.compactMap { Int($0) })
                    }
                })
            
            case "q":
                // \q[title,ID] or various choice formats
                handleChoiceCommand(args: args)
            
            case "_a":
                // \_a[ID,...] 開始 / \_a 閉じ。\_a[ID,r0,r1,...]...\_a の範囲をアンカーとして
                // 構築し、各範囲のテキスト・文字範囲・クリック時のアクションを保持する。
                // 範囲テキストの表示位置と整合させるため、再生キュー上のここで開始/確定する。
                if args.isEmpty {
                    playbackQueue.append(.deferredCommand { [weak self] in
                        self?.closeAnchorRange()
                    })
                } else {
                    let eventID = args[0]
                    let references = Array(args.dropFirst())
                    Log.debug("[GhostManager] Anchor open: \(eventID) with refs: \(references)")
                    let pluginOrigin = currentScriptIsPluginOrigin
                    let originPluginID = currentPluginID
                    playbackQueue.append(.deferredCommand { [weak self] in
                        self?.openAnchorRange(id: eventID, references: references,
                                              pluginOrigin: pluginOrigin, originPluginID: originPluginID)
                    })
                }
            
            case "_b":
                // \_b[filepath,...] - balloon image display
                // スコープ切り替えや本文送りと同じ順序で実行する。解析時に直接
                // handleBalloonImage を呼ぶと、\1\_b[...] が常に旧スコープへ登録される。
                playbackQueue.append(.balloonImage(args))

            case "_l":
                // \_l[x,y] - move cursor position
                if args.count >= 2 {
                    let x = args[0]
                    let y = args[1]
                    playbackQueue.append(.deferredCommand { [weak self] in
                        self?.handleCursorMove(x: x, y: y)
                    })
                }
            
            case "_v":
                // \_v[filename] - play voice file
                if let filename = args.first {
                    playbackQueue.append(.playSound(filename))
                }

            case "_u":
                // \_u[0xXXXX] - append Unicode scalar text
                if let scalar = decodeScalarLiteral(args.first) {
                    let text = String(scalar)
                    playbackQueue.append(.textChunk(text))
                    enqueueSpeech(for: text)
                }

            case "_m":
                // \_m[0xNN] - append an ASCII byte. Values outside ASCII are invalid.
                if let value = Self.parseScalarLiteral(args.first), value <= 0x7f,
                   let scalar = UnicodeScalar(value) {
                    let text = String(scalar)
                    playbackQueue.append(.textChunk(text))
                    enqueueSpeech(for: text)
                } else {
                    Log.info("[GhostManager] Ignoring non-ASCII \\_m value: \(args.first ?? "")")
                }

            case "&":
                // \&[ID] - 識別子による実体参照（UKADOC）。アンカーイベントではない。
                if let entityID = args.first, !entityID.isEmpty {
                    if let text = Self.resolveEntityReference(entityID) {
                        playbackQueue.append(.textChunk(text))
                        enqueueSpeech(for: text)
                    } else {
                        Log.info("[GhostManager] \\&[\(entityID)] - unknown entity reference (ignored)")
                    }
                }

            case "j":
                // \j[ID] - ジャンプ（UKADOC）。URL はブラウザで開く。イベントIDは raise 相当。
                let security = emittedScriptSecurity
                playbackQueue.append(.deferredCommand { [weak self] in
                    self?.handleJumpCommand(args: args, security: security)
                })

            case "m":
                // \m[umsg,wparam,lparam] - message dispatch
                if let umsg = args.first, !umsg.isEmpty {
                    var refs = [umsg]
                    refs.append(contentsOf: Array(args.dropFirst()))
                    let security = emittedScriptSecurity
                    playbackQueue.append(.deferredCommand { [weak self] in
                        _ = self?.requestDialogEvent(eventID: "OnMessage", references: refs,
                                                     security: security == .local ? nil : security)
                    })
                }
            
            case "c":
                // \c[char,line,...] - clear text
                // 本文より先に即時実行すると、まだ再生されていない本文を消せない。
                // deferredCommand で同じ再生キュー上の先行文字の後に実行する。
                playbackQueue.append(.deferredCommand { [weak self] in
                    self?.handleTextClear(args: args)
                })
            
            case "f":
                // \f[align,...], \f[name,...], \f[height,...], \f[color,...], \f[shadowcolor,...], \f[shadowstyle,...], \f[bold,...], \f[italic,...], \f[strike,...], \f[underline,...], \f[sub,...], \f[sup,...], \f[default], \f[disable], \f[anchor.font.color,...]
                if args.isEmpty {
                    break
                }
                let subcmd = args[0].lowercased()
                let canUseGhostFont = emittedScriptSecurity.level == "local"
                playbackQueue.append(.deferredCommand { [weak self] in
                    guard let self else { return }
                    let vm = self.getBalloonVM(for: self.currentScope)
                    let previousStyle = vm.textStyle
                    defer { vm.recordTextStyleChange(from: previousStyle) }
                    
                    switch subcmd {
                    case "align":
                        // \f[align,left/center/right]
                        if args.count >= 2 {
                            let align = args[1].lowercased()
                            switch align {
                            case "left":
                                vm.setTextAlignment(.left)
                            case "center":
                                vm.setTextAlignment(.center)
                            case "right":
                                vm.setTextAlignment(.right)
                            default:
                                Log.info("[GhostManager] Unknown text align: \(align)")
                            }
                            Log.debug("[GhostManager] Text align set to: \(align)")
                        }
                    case "valign":
                        // \f[valign,top/center/bottom]
                        if args.count >= 2 {
                            let valign = args[1].lowercased()
                            switch valign {
                            case "top":
                                vm.setVerticalTextAlignment(.top)
                            case "center", "middle":
                                vm.setVerticalTextAlignment(.center)
                            case "bottom":
                                vm.setVerticalTextAlignment(.bottom)
                            default:
                                Log.info("[GhostManager] Unknown text valign: \(valign)")
                            }
                            Log.debug("[GhostManager] Text valign set to: \(valign)")
                        }
                    case "name":
                        // \f[name,fontname,...]
                        if args.count >= 2 {
                            let fontNames = Array(args.dropFirst()).joined(separator: ",")
                            let normalized = fontNames.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if normalized == "default" {
                                self.setBalloonFont(vm, name: self.balloonConfig?.fontName ?? "", directory: self.activeBalloonDirectoryURL)
                            } else {
                                self.setBalloonFont(vm, name: normalized == "disable" ? "" : fontNames,
                                                    directory: canUseGhostFont ? self.ghostURL.appendingPathComponent("ghost/master") : nil)
                            }
                            Log.debug("[GhostManager] Font name set to: \(vm.fontName)")
                        }
                    case "height":
                        // \f[height,size]
                        if args.count >= 2 {
                            let sizeStr = args[1]
                            let size = self.parseFontHeight(sizeStr, baseFontSize: CGFloat(self.balloonConfig?.fontHeight ?? 12))
                            vm.fontSize = size
                            Log.debug("[GhostManager] Font height set to: \(size)")
                        }
                    case "color":
                        // \f[color,r,g,b] or \f[color,#RRGGBB] or \f[color,name]
                        if args.count >= 2 {
                            let color = self.parseColor(
                                from: Array(args.dropFirst()),
                                defaultValue: self.balloonConfig?.fontColor ?? .textColor
                            )
                            vm.fontColor = color
                            Log.debug("[GhostManager] Font color set to: \(color)")
                        }
                    case "shadowcolor":
                        // \f[shadowcolor,r,g,b] or \f[shadowcolor,#RRGGBB] or \f[shadowcolor,name]
                        if args.count >= 2 {
                            let color = self.parseColor(from: Array(args.dropFirst()), defaultValue: .clear)
                            vm.shadowColor = color
                            Log.debug("[GhostManager] Shadow color set to: \(color)")
                        }
                    case "shadowstyle":
                        // \f[shadowstyle,offset/outline]
                        if args.count >= 2 {
                            let style = args[1].lowercased()
                            switch style {
                            case "offset":
                                vm.shadowStyle = .offset
                            case "outline":
                                vm.shadowStyle = .outline
                            case "none":
                                vm.shadowStyle = .none
                            case "default":
                                vm.shadowStyle = .none
                                vm.outlineWidth = 0
                            default:
                                Log.info("[GhostManager] Unknown shadow style: \(style)")
                            }
                            Log.debug("[GhostManager] Shadow style set to: \(style)")
                        }
                    case "bold":
                        // \f[bold,0/1/true/false/default/disable]
                        if args.count >= 2 {
                            let value = args[1].lowercased()
                            let isBold = self.parseTriState(
                                value,
                                currentValue: vm.fontWeight == .bold ? "1" : "0"
                            )
                            vm.fontWeight = isBold ? .bold : .regular
                            Log.debug("[GhostManager] Font bold set to: \(isBold)")
                        }
                    case "italic":
                        // \f[italic,0/1/true/false/default/disable]
                        if args.count >= 2 {
                            let value = args[1].lowercased()
                            vm.fontItalic = self.parseTriState(
                                value,
                                currentValue: vm.fontItalic ? "1" : "0"
                            )
                            Log.debug("[GhostManager] Font italic set to: \(vm.fontItalic)")
                        }
                    case "strike":
                        // \f[strike,0/1/true/false/default/disable]
                        if args.count >= 2 {
                            let value = args[1].lowercased()
                            vm.fontStrike = self.parseTriState(
                                value,
                                currentValue: vm.fontStrike ? "1" : "0",
                                disabledValue: true
                            )
                            Log.debug("[GhostManager] Font strike set to: \(vm.fontStrike)")
                        }
                    case "underline":
                        // \f[underline,0/1/true/false/default/disable]
                        if args.count >= 2 {
                            let value = args[1].lowercased()
                            vm.fontUnderline = self.parseTriState(
                                value,
                                currentValue: vm.fontUnderline ? "1" : "0"
                            )
                            Log.debug("[GhostManager] Font underline set to: \(vm.fontUnderline)")
                        }
                    case "sub":
                        // \f[sub,0/1/true/false/default/disable]
                        if args.count >= 2 {
                            let value = args[1].lowercased()
                            vm.fontSubscript = self.parseTriState(
                                value,
                                currentValue: vm.fontSubscript ? "1" : "0"
                            )
                            if vm.fontSubscript { vm.fontSuperscript = false }
                            Log.debug("[GhostManager] Font subscript set to: \(vm.fontSubscript)")
                        }
                    case "sup":
                        // \f[sup,0/1/true/false/default/disable]
                        if args.count >= 2 {
                            let value = args[1].lowercased()
                            vm.fontSuperscript = self.parseTriState(
                                value,
                                currentValue: vm.fontSuperscript ? "1" : "0"
                            )
                            if vm.fontSuperscript { vm.fontSubscript = false }
                            Log.debug("[GhostManager] Font superscript set to: \(vm.fontSuperscript)")
                        }
                    case "default":
                        // \f[default] - reset to default
                        self.resetFontDefaults(vm: vm)
                    case "disable":
                        // \f[disable] - set all to disabled style
                        self.setFontDisabled(vm: vm)
                    case "anchor.font.color", "anchorfontcolor":
                        // \f[anchorfontcolor,...]（選択時文字色）/ \f[anchornotselectfontcolor,...]（非選択時文字色）
                        // 色指定は r,g,b / #RRGGBB / 色名。
                        if args.count >= 2 {
                            vm.anchorFontColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchorFontColor)
                            Log.debug("[GhostManager] Anchor font color set via \(subcmd)")
                        }
                    case "anchornotselectfontcolor":
                        if args.count >= 2 {
                            vm.anchorNotSelectFontColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchorNotSelectFontColor)
                            Log.debug("[GhostManager] Anchornotselect font color set via \(subcmd)")
                        }
                    case "anchorvisitedfontcolor":
                        if args.count >= 2 {
                            vm.anchorVisitedFontColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchorVisitedFontColor)
                            Log.debug("[GhostManager] Anchorvisited font color set via \(subcmd)")
                        }
                    case "anchorstyle":
                        // \f[anchorstyle,形状] - 選択中（ホバー中）アンカーの形状。
                        if args.count >= 2 {
                            if let style = AnchorDecorationStyle(shape: args[1]) {
                                vm.anchorStyle = style
                            } else if args[1].lowercased() == "default" {
                                vm.anchorStyle = .underline
                            }
                            Log.debug("[GhostManager] anchorstyle set via \(subcmd)")
                        }
                    case "anchorbrushcolor", "anchorcolor":
                        // \f[anchorbrushcolor,色] もしくは \f[anchorcolor,色] - 選択中アンカーの矩形内の色。
                        if args.count >= 2 {
                            vm.anchorBrushColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchorBrushColor)
                            Log.debug("[GhostManager] Anchor brush color set via \(subcmd)")
                        }
                    case "anchorpencolor":
                        // \f[anchorpencolor,色] - 選択中アンカーの矩形枠および下線の色。
                        if args.count >= 2 {
                            vm.anchorPenColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchorPenColor)
                            Log.debug("[GhostManager] Anchor pen color set via \(subcmd)")
                        }
                    case "anchornotselectstyle":
                        // \f[anchornotselectstyle,形状] - 非選択中アンカーの形状。
                        if args.count >= 2 {
                            if let style = AnchorDecorationStyle(shape: args[1]) {
                                vm.anchornotselectStyle = style
                            } else if args[1].lowercased() == "default" {
                                vm.anchornotselectStyle = .underline
                            }
                            Log.debug("[GhostManager] anchornotselectstyle set via \(subcmd)")
                        }
                    case "anchornotselectbrushcolor", "anchornotselectcolor":
                        // \f[anchornotselectbrushcolor,色] もしくは \f[anchornotselectcolor,色] - 非選択中アンカーの矩形内の色。
                        if args.count >= 2 {
                            vm.anchornotselectBrushColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchornotselectBrushColor)
                            Log.debug("[GhostManager] Anchornotselect brush color set via \(subcmd)")
                        }
                    case "anchornotselectpencolor":
                        // \f[anchornotselectpencolor,色] - 非選択中アンカーの矩形枠および下線の色。
                        if args.count >= 2 {
                            vm.anchornotselectPenColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchornotselectPenColor)
                            Log.debug("[GhostManager] Anchornotselect pen color set via \(subcmd)")
                        }
                    case "anchorvisitedstyle":
                        // \f[anchorvisitedstyle,形状] - 訪問済みアンカーの形状。
                        if args.count >= 2 {
                            if let style = AnchorDecorationStyle(shape: args[1]) {
                                vm.anchorvisitedStyle = style
                            } else if args[1].lowercased() == "default" {
                                vm.anchorvisitedStyle = .underline
                            }
                            Log.debug("[GhostManager] anchorvisitedstyle set via \(subcmd)")
                        }
                    case "anchorvisitedbrushcolor", "anchorvisitedcolor":
                        // \f[anchorvisitedbrushcolor,色] もしくは \f[anchorvisitedcolor,色] - 訪問済みアンカーの矩形内の色。
                        if args.count >= 2 {
                            vm.anchorvisitedBrushColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchorvisitedBrushColor)
                            Log.debug("[GhostManager] Anchorvisited brush color set via \(subcmd)")
                        }
                    case "anchorvisitedpencolor":
                        // \f[anchorvisitedpencolor,色] - 訪問済みアンカーの矩形枠および下線の色。
                        if args.count >= 2 {
                            vm.anchorvisitedPenColor = self.parseColor(from: Array(args.dropFirst()), defaultValue: vm.anchorvisitedPenColor)
                            Log.debug("[GhostManager] Anchorvisited pen color set via \(subcmd)")
                        }
                    case "anchormethod", "anchornotselectmethod", "anchorvisitedmethod":
                        // \f[anchor*method,描画方法]。`default` は descript.txt の値へ戻す。
                        guard args.count >= 2 else {
                            Log.info("[GhostManager] Missing raster operation for \\(subcmd)")
                            break
                        }
                        let requested = args[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let operation: AnchorRasterOperation?
                        switch subcmd {
                        case "anchormethod":
                            if requested == "default" {
                                operation = vm.defaultAnchorMethod
                            } else {
                                operation = AnchorRasterOperation(name: requested)
                            }
                        case "anchornotselectmethod":
                            if requested == "default" {
                                operation = vm.defaultAnchornotselectMethod
                            } else {
                                operation = AnchorRasterOperation(name: requested)
                            }
                        default:
                            if requested == "default" {
                                operation = vm.defaultAnchorvisitedMethod
                            } else {
                                operation = AnchorRasterOperation(name: requested)
                            }
                        }
                        guard let operation else {
                            Log.info("[GhostManager] Unknown anchor raster operation for \(subcmd): \(args[1])")
                            break
                        }
                        switch subcmd {
                        case "anchormethod": vm.anchorMethod = operation
                        case "anchornotselectmethod": vm.anchornotselectMethod = operation
                        default: vm.anchorvisitedMethod = operation
                        }
                        Log.debug("[GhostManager] Anchor raster operation '\(requested)' applied to \(subcmd)")
                    case "cursorstyle", "cursornotselectstyle":
                        guard args.count >= 2 else { break }
                        let requested = args[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let style: AnchorDecorationStyle?
                        if requested == "default" {
                            if subcmd == "cursorstyle", let configured = self.balloonConfig?.cursorStyle {
                                style = AnchorDecorationStyle(shape: configured) ?? .square
                            } else {
                                style = AnchorDecorationStyle.none
                            }
                        } else {
                            style = AnchorDecorationStyle(shape: requested)
                        }
                        guard let style else {
                            Log.info("[GhostManager] Unknown cursor style: \(args[1])")
                            break
                        }
                        if subcmd == "cursorstyle" {
                            vm.cursorStyle = style
                        } else {
                            vm.cursorNotSelectStyle = style
                        }
                    case "cursorbrushcolor", "cursorcolor", "cursornotselectbrushcolor", "cursornotselectcolor":
                        guard args.count >= 2 else { break }
                        let isNotSelected = subcmd.hasPrefix("cursornotselect")
                        let fallback = isNotSelected ? vm.cursorNotSelectBrushColor : vm.cursorBrushColor
                        let color = self.parseColor(from: Array(args.dropFirst()), defaultValue: fallback)
                        if isNotSelected {
                            vm.cursorNotSelectBrushColor = color
                        } else {
                            vm.cursorBrushColor = color
                        }
                    case "cursorpencolor", "cursornotselectpencolor":
                        guard args.count >= 2 else { break }
                        let isNotSelected = subcmd.hasPrefix("cursornotselect")
                        let fallback = isNotSelected ? vm.cursorNotSelectPenColor : vm.cursorPenColor
                        let color = self.parseColor(from: Array(args.dropFirst()), defaultValue: fallback)
                        if isNotSelected {
                            vm.cursorNotSelectPenColor = color
                        } else {
                            vm.cursorPenColor = color
                        }
                    case "cursorfontcolor", "cursornotselectfontcolor":
                        guard args.count >= 2 else { break }
                        let isNotSelected = subcmd.hasPrefix("cursornotselect")
                        let fallback = isNotSelected ? vm.cursorNotSelectFontColor : vm.cursorFontColor
                        let color = self.parseColor(from: Array(args.dropFirst()), defaultValue: fallback)
                        if isNotSelected {
                            vm.cursorNotSelectFontColor = color
                        } else {
                            vm.cursorFontColor = color
                        }
                    case "cursormethod", "cursornotselectmethod":
                        guard args.count >= 2 else {
                            Log.info("[GhostManager] Missing raster operation for \\(subcmd)")
                            break
                        }
                        let requested = args[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let isNotSelected = subcmd.hasPrefix("cursornotselect")
                        let operation: AnchorRasterOperation?
                        if requested == "default" {
                            operation = isNotSelected ? AnchorRasterOperation.none :
                                (AnchorRasterOperation(name: self.balloonConfig?.cursorBlendMethod ?? "none") ?? AnchorRasterOperation.none)
                        } else {
                            operation = AnchorRasterOperation(name: requested)
                        }
                        guard let operation else {
                            Log.info("[GhostManager] Unknown cursor raster operation: \(args[1])")
                            break
                        }
                        if isNotSelected {
                            vm.cursorNotSelectMethod = operation
                        } else {
                            vm.cursorMethod = operation
                        }
                        Log.debug("[GhostManager] Cursor raster operation '\(requested)' applied to \(subcmd)")
                    case "outline":
                        // \f[outline,width]
                        if args.count >= 2 {
                            let value = args[1].lowercased()
                            if value == "default" || value == "disable" || value == "0" || value == "false" {
                                vm.outlineWidth = 0
                                if value == "default" || vm.shadowStyle == .outline {
                                    vm.shadowStyle = .none
                                }
                            } else if let width = Double(value) {
                                vm.outlineWidth = max(0, CGFloat(width))
                                vm.shadowStyle = vm.outlineWidth > 0 ? .outline : vm.shadowStyle
                            } else {
                                vm.outlineWidth = 1
                                vm.shadowStyle = .outline
                            }
                            Log.debug("[GhostManager] Font outline width set to: \(vm.outlineWidth)")
                        }
                    default:
                        Log.info("[GhostManager] Unknown font command: \(subcmd)")
                    }
                })
            
            default:
                break
             }
        }
    }

    // MARK: - Helper Methods

    /// \__v の状態をスクリプト単位の初期値へ戻す。
    /// 前のスクリプトの無効化指定や読み替えを次の会話へ漏らさない。
    /// スクリプト中だけ有効なバルーン設定を初期値へ戻す。
    /// `balloonmarker` / `balloonnum` / `onlinemode` のようにゴースト寿命へ
    /// またがる状態はここでは変更しない。
    private func resetScriptScopedBalloonSettings() {
        typingInterval = defaultTypingInterval
        serikoTalkEnabledForScript = nil
        appendModeEnabled = false
        for vm in balloonViewModels.values {
            vm.balloonTimeout = BalloonViewModel.defaultBalloonTimeout
            vm.balloonWaitEnabled = true
            vm.balloonWaitMultiplier = 1.0
            vm.wordWrapEnabled = true
            if !vm.manualRepaintLock {
                vm.repaintLocked = false
            }
        }
        for vm in characterViewModels.values where !vm.manualRepaintLock {
            vm.repaintLocked = false
        }
    }

    /// `\![set,balloonwait,...]` の仕様値を文字送り間隔へ変換する。
    private func balloonWaitSettings(_ rawValue: String?) -> (interval: TimeInterval, multiplier: Double) {
        guard let rawValue else { return (defaultTypingInterval, 1.0) }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.isEmpty || value == "default" || value == "true" {
            return (defaultTypingInterval, 1.0)
        }
        if value == "false" { return (0, 0) }

        if value.hasSuffix("ms") {
            let number = Double(value.dropLast(2)) ?? 100
            let milliseconds = min(max(number, 0), 10_000)
            let interval = milliseconds / 1000.0
            return (interval, interval / defaultTypingInterval)
        }
        if value.hasSuffix("%") {
            let number = Double(value.dropLast()) ?? 100
            let percent = min(max(number, 0), 10_000)
            let multiplier = percent / 100.0
            return (defaultTypingInterval * multiplier, multiplier)
        }

        let multiplier = min(max(Double(value) ?? 1.0, 0), 100)
        return (defaultTypingInterval * multiplier, multiplier)
    }

    private func applyBalloonWait(_ rawValue: String?) {
        let settings = balloonWaitSettings(rawValue)
        typingInterval = settings.interval
        let vm = getBalloonVM(for: currentScope)
        vm.balloonWaitEnabled = settings.interval > 0
        vm.balloonWaitMultiplier = settings.multiplier
        Log.debug("[GhostManager] Balloon wait interval set to: \(settings.interval)s")
    }

    private func applyBalloonTimeout(_ rawValue: String?) {
        let timeout: TimeInterval
        if let rawValue,
           let milliseconds = Double(rawValue.trimmingCharacters(in: .whitespacesAndNewlines)), milliseconds.isFinite {
            timeout = milliseconds / 1000.0
        } else {
            timeout = BalloonViewModel.defaultBalloonTimeout
        }
        let vm = getBalloonVM(for: currentScope)
        vm.balloonTimeout = timeout
        if pendingBalloonTimeouts[currentScope] != nil { pendingBalloonTimeouts[currentScope] = timeout }
        Log.debug("[GhostManager] Balloon timeout set to: \(timeout)s")
    }

    private func resetVoiceSynthesisState() {
        stopSpeechSynthesis()
        voiceSynthesisEnabled = false
        voiceAlternateText = nil
        voiceAlternateConsumed = false
    }

    /// \__v タグを実行時状態へ反映する。
    private func applyVoiceSynthesisCommand(_ args: [String]) {
        guard let option = args.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !option.isEmpty else {
            // 引数なしは範囲終了タグ。既定の自動読み上げ無効へ戻す。
            voiceSynthesisEnabled = false
            voiceAlternateText = nil
            voiceAlternateConsumed = false
            return
        }

        switch option {
        case "disable":
            voiceSynthesisEnabled = false
            voiceAlternateText = nil
            voiceAlternateConsumed = false
        case "enable":
            voiceSynthesisEnabled = true
            voiceAlternateText = nil
            voiceAlternateConsumed = false
        case "alternate":
            voiceSynthesisEnabled = true
            let alternate = args.dropFirst().joined(separator: ",")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            voiceAlternateText = alternate.isEmpty ? nil : alternate
            voiceAlternateConsumed = false
        default:
            Log.info("[GhostManager] Unknown \\__v option: \(option)")
        }
    }

    /// 表示テキストに対応する音声単位をキューへ追加する。
    /// `alternate` は指定範囲内の最初のテキストトークンへ一度だけ適用する。
    private func enqueueSpeech(for text: String) {
        guard !text.isEmpty else { return }
        // 音声状態は解析時ではなく、この本文トークンが再生される時点で判定する。
        // そうしないと `\__v[disable]text\__v` の終了タグが先に解析され、範囲全体が
        // 無音になってしまう。
        playbackQueue.append(.speakTextToken(text))
    }

    private func speakTextToken(_ text: String) {
        guard voiceSynthesisEnabled, !text.isEmpty else { return }
        if let alternate = voiceAlternateText, !voiceAlternateConsumed {
            voiceAlternateConsumed = true
            speakText(alternate)
        } else {
            speakText(text)
        }
    }

    private func speakText(_ text: String) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let settings = GhostManager.isRunningUnderTests ? LocalSpeechSettings() : LocalSpeechSettings.load()
        let multiplier = UserDefaults.standard.double(forKey: SpeechRate.key)
        if settings.provider != .native {
            let speed = SpeechRate.range.contains(multiplier) ? multiplier : 1
            guard let request = settings.request(text: normalized, speed: speed) else { return }
            if localSpeech == nil { localSpeech = LocalSpeechSynthesis() }
            localSpeech?.enqueue(request)
            return
        }
        let utterance = AVSpeechUtterance(string: normalized)
        if let rate = SpeechRate.rate(for: multiplier) {
            utterance.rate = rate
        }
        // 日本語ゴーストを優先しつつ、システムに音声が無ければ既定音声へフォールバックする。
        utterance.voice = AVSpeechSynthesisVoice(language: "ja-JP")
        speechSynthesizer.speak(utterance)
    }

    private func stopSpeechSynthesis() {
        localSpeech?.stop()
        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
    }

    /// バルーンのユーザー中断で、古い非同期再生コールバックも無効化する。
    func cancelPlaybackForBalloonBreak() {
        discardPlayback()
        resetVoiceSynthesisState()
    }

    func discardPlayback() {
        emitPluginTalkAfterIfNeeded(interrupted: true)
        cancelTalkTimers()
        playbackGeneration &+= 1
        waitingForTranslatedReply = false
        pendingEmbeddedTail = nil
        playbackQueue.removeAll()
        isPlaying = false
        timeCriticalActive = false
        pendingClick = nil
        waitingForAnimation = nil
    }

    private func startPlaybackIfNeeded() {
        guard !didShutdown, !isPlaying else { return }
        isPlaying = true
        let generation = playbackGeneration
        DispatchQueue.main.async { self.processNextUnit(generation: generation) }
    }

    // MARK: - \_a 範囲アンカー構築

    /// `\_a[ID,...]` 開始: 現在位置を開始文字位置としてアンカー構築を開始する。
    func openAnchorRange(id: String, references: [String], pluginOrigin: Bool? = nil, originPluginID: String? = nil) {
        let vm = getBalloonVM(for: currentScope)
        pendingAnchorOpen = (
            id: id,
            references: references,
            pluginOrigin: pluginOrigin ?? currentScriptIsPluginOrigin,
            originPluginID: originPluginID,
            textStart: (vm.text as NSString).length
        )
        vm.anchorActive = true
    }

    /// `\_a` 閉じ: 開始タグからの範囲を1つのアンカーとして確定する。
    func closeAnchorRange() {
        finalizePendingAnchorIfNeeded()
    }

    /// 未閉じのアンカー範囲があれば現在位置で確定する（`\_a` 閉じタグ／スクリプト終端時）。
    func finalizePendingAnchorIfNeeded() {
        guard let open = pendingAnchorOpen else { return }
        pendingAnchorOpen = nil
        guard let vm = balloonViewModels[currentScope] else { return }
        vm.anchors.append(BalloonAnchorRange(
            id: open.id,
            references: open.references,
            text: vm.anchorText(in: open.textStart),
            range: vm.anchorRange(from: open.textStart),
            pluginOrigin: open.pluginOrigin,
            originPluginID: open.originPluginID
        ))
        vm.anchorActive = !vm.anchors.isEmpty
    }

    func processNextUnit() {
        processNextUnit(generation: playbackGeneration)
    }

    private func processNextUnit(generation: UInt64) {
        // A deferred command can synchronously replace the script mid-loop.
        while !didShutdown, !waitingForScriptReply, generation == playbackGeneration {
            guard let unit = playbackQueue.popFirst() else {
                isPlaying = false
                // A response can end implicitly, including after an embed.
                // Do not keep suppressing pointer input after playback ends.
                timeCriticalActive = false
                flushSerikoStamps()
                finishTalkTiming()
                resetScriptScopedBalloonSettings()
                // \e を含まないスクリプトの終端でもアンカー範囲を確定する。
                finalizePendingAnchorIfNeeded()
                emitPluginTalkAfterIfNeeded()
                if vanishSelectedCompletion != nil {
                    completeVanishSelectedPlayback()
                    return
                }
                finishBootIfNeeded()
                // OnClose 応答スクリプトの再生完了後に終了する（スクリプトが \- を含まない場合の保険）
                if terminateAfterPlayback {
                    finalizeTermination()
                } else if closeSequenceCompletion != nil {
                    finishCloseSequence()
                } else if !pendingChoices.isEmpty {
                    // \q はバルーン本文に描いてクリックで選ばせる（SSP 互換）。本文に描けない
                    // 選択肢（\__q 等）が残る時だけ従来のダイアログで提示する。
                    presentPendingChoices()
                } else {
                    scheduleSurfaceRestoreIfTalkEnded()
                }
                return
            }
            switch unit {
            case .textToken(let text):
                guard !text.isEmpty else { continue }
                if quickMode || typingInterval == 0 || keyboardGamepad.speedsUpText {
                    // 即時表示の指定は文字送りだけを省き、専用のウェイトや制御タグは順番に実行する。
                    appendText(text)
                    continue
                }
                let characters = Array(text)
                appendText(String(characters[0]))
                if characters.count > 1 {
                    playbackQueue.prependCharacters(characters.dropFirst())
                }
                scheduleNext(after: typingInterval)
                return
            case .startAnimation(let id, let wait):
                if startSerikoStampIfPossible(id: id) {
                    if wait { playbackQueue.prepend(.waitAnimation(id)) }
                    continue
                }
                playAnimation(id: id, wait: false)
                if wait {
                    playbackQueue.prepend(.waitAnimation(id))
                }
                continue
            case .setScaling(let args):
                executeSetScalingCommand(args: args, enqueueWaitAtFront: true)
                continue
            case .setAlpha(let args):
                executeSetAlphaCommand(args: args, enqueueWaitAtFront: true)
                continue
            case .scope(let id):
                // SSP は複数スコープ（\0=sakura / \1=kero / \p[n]）のバルーンを同時表示できる。
                // スコープ切替では他スコープも切替先スコープ自身のバルーンも消さず、各スコープの
                // 表示寿命を独立させる。クリアはスクリプト開始時の一括クリア（runScript）と
                // 明示コマンド（\c / \e[clear] / \x 等）のみが行う。
                // （旧実装は切替のたびに他スコープを全消去し、同一スコープ再訪時も本文を消していたため
                //  複数キャラ同時発話や同一スコープへの追記が SSP と食い違っていた。）
                if id != currentScope {
                    // UKADOC: スコープを離れる時点で endtalk を評価する。
                    // starttalk 未発火のスコープでは Executor がイベントを抑止する。
                    triggerSerikoEndTalkAnimation()
                }
                currentScope = id
                Log.debug("[GhostManager] Switched to scope \(id)")
                // 話し手のバルーンを他スコープのバルーンより手前へ。重なっていても今話している
                // 本文が隠れないようにする（未表示のバルーンは表示時に orderFront される）。
                if let balloon = balloonWindows[id], balloon.isVisible {
                    balloon.orderFront(nil)
                }

                // Show the character window for this scope (遅延生成: 未作成スコープはここで生成)
                if let window = ensureCharacterWindow(for: id) {
                    if characterViewModels[id]?.image != nil {
                        // 表示済みの窓は並べ替えない。スコープを替えるたびに前面へ出すと、
                        // `\![set,zorder]` の指定を崩し、数十窓のゴーストでは毎フレームの負担になる。
                        if !window.isVisible {
                            window.orderFront(nil)
                            Log.debug("[GhostManager] Ordered scope \(id) window to front")
                        }
                    } else {
                        // \pN はスコープを選択するだけで、サーフェス未設定の空窓を
                        // 画面へ出してはならない。次の \sN が正常に読み込まれた時点で表示する。
                        window.orderOut(nil)
                        Log.debug("[GhostManager] Kept scope \(id) window hidden because it has no surface")
                    }
                }

                positionBalloonWindow()
                continue
            case .surface(let id):
                Log.debug("[GhostManager] Updating surface to id: \(id)")
                updateSurface(id: id) { [weak self] in
                    self?.processNextUnit(generation: generation)
                }
                return
            case .surfaceNamed(let name):
                if let id = resolveNamedSurfaceAlias(name, scope: currentScope) {
                    updateSurface(id: id, resolveAlias: false) { [weak self] in
                        self?.processNextUnit(generation: generation)
                    }
                    return
                }
                NSLog("[GhostManager] Unknown surface alias \(name) for scope \(currentScope)")
                continue
            case .balloonImage(let args):
                handleBalloonImage(args: args)
                continue
            case .end:
                Log.debug("[GhostManager] Script end.")
                // SERIKO の yen-e interval はスクリプト終端（\\e）で発火する。
                // スクリプト状態を片付ける前にイベントをキューへ積む。
                serikoExecutor.triggerYenE()
                startSerikoLoopIfNeeded()
                quickMode = false
                syncEnabled = false
                appendModeEnabled = false
                resetScriptScopedBalloonSettings()
                // 未閉じのアンカー範囲（\_a 閉じタグなし）は現在位置で確定する。
                finalizePendingAnchorIfNeeded()
                // \e でタイムクリティカルセクション終了（UKADOC: \t はスクリプトブレークか \e まで）
                timeCriticalActive = false
                continue
            case .toggleQuickMode:
                quickMode.toggle()
                continue
            case .setQuickMode(let enabled):
                quickMode = enabled
                continue
            case .voiceCommand(let args):
                applyVoiceSynthesisCommand(args)
                continue
            case .moveAway:
                moveAwayFromPartner(scope: currentScope)
                continue
            case .moveClose:
                moveTowardPartner(scope: currentScope)
                continue
            case .bootGhost:
                bootOtherGhost()
                continue
            case .bootAllGhosts:
                switchGhost(named: "sequential", options: [])
                continue
            case .executeSNTPApply:
                executeSNTPApply()
                continue
            case .executeSNTP:
                executeSNTP()
                continue
            case .playSound(let filename):
                playSound(filename: filename)
                continue
            case .resetPrecise:
                preciseBase = Date()
                continue
            case .waitUntil(let sec):
                let target = preciseBase.addingTimeInterval(sec)
                let now = Date()
                let delay = max(0.0, target.timeIntervalSince(now))
                flushSerikoStamps()
                scheduleNext(after: delay)
                return
            case .waitForAudio:
                let hasSound = estimatedSoundWaitDuration() > 0
                let hasSpeech = localSpeech?.isBusy == true || speechSynthesizer.isSpeaking
                let hasVideo = estimatedVideoWaitDuration() > 0
                if hasSound || hasSpeech || hasVideo {
                    // popFirst() 済みの待機を戻す。同じファイルの次の再生も別々に完了を待つ。
                    playbackQueue.prepend(unit)
                    flushSerikoStamps()
                    scheduleNext(after: 0.05)
                    return
                }
                continue
            case .waitForHTTP(let taskID):
                if pendingHTTPWaits.contains(taskID) {
                    scheduleNext(after: 0.05)
                    return
                }
                continue
            case .waitForMove(let scope, let id):
                if windowMoves[scope]?.id == id {
                    playbackQueue.prepend(unit)
                    flushSerikoStamps()
                    scheduleNext(after: 1.0 / 60)
                    return
                }
                continue
            case .waitForVisualEffect(let key):
                // 時間付き set,scaling / set,alpha は固定秒数ではなく、
                // 実際のフレームタイマーが完了したことを待つ。
                if visualEffectAnimationTimers[key] != nil {
                    scheduleNext(after: 1.0 / 60.0)
                    return
                }
                continue
            case .waitForSyncObject(let name, let timeout, let generation):
                guard generation == playbackGeneration else { continue }
                // syncobject の待機はスクリプト解析・UI処理を止めない。
                // シグナルまたはタイムアウト後に、同じスクリプト世代だけを再開する。
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    _ = SyncCenter.shared.wait(name: name, timeout: timeout)
                    DispatchQueue.main.async {
                        guard let self,
                              self.isPlaying,
                              self.playbackGeneration == generation else { return }
                        self.processNextUnit()
                    }
                }
                return
            case .wait(let sec):
                flushSerikoStamps()
                scheduleNext(after: max(0.0, sec))
                return
            case .waitAnimation(let animID):
                if let remaining = serikoStampRemainingLifetime(id: animID, scope: currentScope) {
                    // スタンプは完了通知を出さないので、消える時刻まで待つ。
                    flushSerikoStamps()
                    scheduleNext(after: remaining)
                    return
                }
                // If the animation is currently active, set wait flag and pause processing.
                // When the animation finishes, onAnimationFinished will resume playback.
                if serikoExecutor.activeAnimations[animID] != nil {
                    waitingForAnimation = animID
                    return
                } else {
                    // Animation not active; continue immediately.
                    continue
                }
            case .clickWait(let noclear):
                pendingClick = noclear
                return
            case .text(let ch):
                // Character-by-character mode with typing effect
                appendText(String(ch))
                if keyboardGamepad.speedsUpText { continue }
                scheduleNext(after: typingInterval)
                return
            case .textChunk(let s):
                // Chunk mode (for quickMode) - display immediately
                appendText(s)
                continue
            case .speak(let s):
                speakText(s)
                continue
            case .speakTextToken(let text):
                speakTextToken(text)
                continue
            case .newline:
                // Display newline with delay
                appendNewline(advance: 1.0)
                if typingInterval == 0 || keyboardGamepad.speedsUpText { continue }
                scheduleNext(after: typingInterval)
                return
            case .newlineVariation(let type):
                appendNewline(advance: BalloonViewModel.newlineAdvance(for: type))
                if typingInterval == 0 || keyboardGamepad.speedsUpText { continue }
                scheduleNext(after: typingInterval)
                return
            case .deferredCommand(let command):
                // Execute deferred command immediately (it's already at the right time in the queue)
                command()
                continue
            case .embeddedEvent(let event, let references, let security):
                if let runtime = shioriRuntime, let timeout = runtime.deferredScriptTimeout {
                    deferEmbeddedReply(runtime: runtime, timeout: timeout, event: event, references: references,
                                       security: security, restart: false)
                    return
                }
                // `\![embed]` の結果は、タグの後ろに既に積まれている本文より先に
                // 再生する。応答側のトークンを一時キューへ収集して先頭へ戻す。
                let followingPlayback = playbackQueue
                playbackQueue.removeAll()
                executeEmbeddedEvent(event: event, references: references, security: security)
                playbackQueue.append(contentsOf: followingPlayback)
                continue
            case .embedRestart(let event, let references, let security):
                if let runtime = shioriRuntime, let timeout = runtime.deferredScriptTimeout {
                    deferEmbeddedReply(runtime: runtime, timeout: timeout, event: event, references: references,
                                       security: security, restart: true)
                    return
                }
                // SSP 2.9.43: それまでのスクリプトを捨て、イベントの結果を先頭から実行する。
                // スクリプトの開始処理（バルーン初期化・履歴・OnTranslate・`\__w` の基準の
                // 取り直し）は行わない。基準を引き継ぐので、フレームを連鎖させても
                // `\__w[絶対時刻]` の刻みがずれない。メインスレッドは各フレームの待ちで空く。
                // 結果が返されなかった場合は `\![embed]` と同じく、このタグの次から続ける。
                let followingPlayback = playbackQueue
                playbackQueue.removeAll()
                if !executeEmbeddedEvent(event: event, references: references, security: security) {
                    playbackQueue = followingPlayback
                }
                continue
            }
        }
    }

    private func scheduleNext(after delay: TimeInterval) {
        let generation = playbackGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.processNextUnit(generation: generation)
        }
    }

    /// 起動時イベントの応答スクリプト再生が完了したことを、呼出し元へ一度だけ通知する。
    private func finishBootIfNeeded(with result: GhostBootResult? = nil) {
        if let result {
            pendingBootResult = result
        }
        guard let completion = bootCompletion,
              let result = pendingBootResult else {
            return
        }
        bootCompletion = nil
        pendingBootResult = nil
        completion(self, result)
    }

    /// Try to obtain a boot script in order:
    /// 1) 呼出し/切替で指定された GET（OnGhostCalled / OnGhostChanged）
    /// 2) 初回起動のみ GET OnFirstBoot（Reference0 = vanish回数）
    /// 3) GET OnBoot（Reference0 = シェル名。2回目以降の起動もすべて OnBoot）
    /// 4) BridgeToSHIORI for OnBoot
    /// 5) SHIORI が応答しない場合は空応答（合成文は生成しない）
    private func obtainBootScript(
        using runtime: GhostShioriRuntime,
        bootCount: Int,
        initialRequest: GhostBootRequest?,
        bootRecovery: GhostBootRecovery? = nil
    ) -> GhostBootResult? {
        let hdrs: [String: String] = ["Charset": "UTF-8", "SecurityLevel": "local", "Sender": "Ourin"]
        let shellName = currentShellDisplayName

        if let initialRequest, !initialRequest.isReload {
            var refs = initialRequest.references
            while refs.count < 8 { refs.append("") }
            // OnGhostCalled / OnGhostChanged の Reference7 は、切替先・呼出先のシェル名。
            refs[7] = shellName
            if let r = runtime.request(
                method: "GET",
                id: initialRequest.eventID.rawValue,
                headers: hdrs,
                refs: refs,
                timeout: 4.0
            ), r.ok {
                let v = r.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                NSLog("[GhostManager] \(initialRequest.eventID.rawValue) response: ok=true, len=\(v.count)")
                if !v.isEmpty {
                    return GhostBootResult(
                        eventID: initialRequest.eventID.rawValue,
                        script: v,
                        shellName: shellName,
                        succeeded: true
                    )
                }
            } else {
                NSLog("[GhostManager] \(initialRequest.eventID.rawValue) request failed or no response")
            }
        }

        // A lifecycle request (OnGhostCalled/OnGhostChanged/OnVanished) already
        // describes why this ghost is being started.  If it returns 204, UKADOC
        // falls back to OnBoot; OnFirstBoot is only for an ordinary first start.
        if bootCount == 0, initialRequest == nil {
            // UKADOC: OnFirstBoot Reference0 = vanish された回数（通常 0）
            let vanishCount = sessionDefaults.integer(forKey: "OurinVanishCount")
            if let r = runtime.request(method: "GET", id: "OnFirstBoot", headers: hdrs, refs: [String(vanishCount)], timeout: 4.0), r.ok {
                let v = r.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                NSLog("[GhostManager] OnFirstBoot response: ok=true, len=\(v.count)")
                if !v.isEmpty {
                    return GhostBootResult(
                        eventID: "OnFirstBoot",
                        script: v,
                        shellName: shellName,
                        succeeded: true
                    )
                }
            } else {
                NSLog("[GhostManager] OnFirstBoot request failed or no response")
            }
        }

        // 2) OnBoot（UKADOC: Reference0 = 起動したシェル名）
        // MATERIA/SSP互換の異常終了通知では Reference6=halt、Reference7=前回ゴースト名。
        let onBootReferences = Self.onBootReferences(
            shellName: shellName,
            recovery: initialRequest == nil ? bootRecovery : nil
        )
        if let r = runtime.request(method: "GET", id: "OnBoot", headers: hdrs, refs: onBootReferences, timeout: 4.0), r.ok {
            let v = r.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            NSLog("[GhostManager] OnBoot response: ok=true, len=\(v.count)")
            if !v.isEmpty {
                return GhostBootResult(
                    eventID: "OnBoot",
                    script: v,
                    shellName: shellName,
                    succeeded: true
                )
            }
        } else {
            NSLog("[GhostManager] OnBoot request failed or no response")
        }

        // 3) Bridge fallback
        let bridge = BridgeToSHIORI.handle(event: "OnBoot", references: [shellName])
        let bv = bridge.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bv.isEmpty {
            NSLog("[GhostManager] BridgeToSHIORI fallback used (len=\(bv.count))")
            return GhostBootResult(
                eventID: "OnBoot",
                script: bridge,
                shellName: shellName,
                succeeded: true
            )
        }

        // 4) No synthetic greeting: an unavailable SHIORI must remain observable as
        // an empty boot response instead of masking a broken ghost with mock content.
        NSLog("[GhostManager] No SHIORI boot script was returned")
        return nil
    }

    /// 通常起動は既存の Reference0 のみを送り、異常終了からの復旧時だけ
    /// UKADOC/MATERIA互換の Reference6/7 を追加する。
    static func onBootReferences(shellName: String, recovery: GhostBootRecovery?) -> [String] {
        guard let recovery else { return [shellName] }
        var references = [shellName] + Array(repeating: "", count: 7)
        references[6] = "halt"
        references[7] = recovery.previousGhostName
        return references
    }

    /// UKADOC OnCommunicate の R0 は入力元、R1 は発言本文。
    /// R2 以降の台本コミュニケート拡張は実際の送信側が指定した時だけ渡す。
    static func communicateBoxReferences(sentence: String) -> [String] {
        ["user", sentence]
    }

    /// 単体テスト実行中かどうか。テスト時は自動システムイベント（タイマー/入力監視等）を抑止する。
    static var isRunningUnderTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
    }

    func startEventBridgeIfNeeded(enableAutoEvents: Bool = false) {
        // Start the event bridge only after the initial UI is ready
        guard AppDelegate.resolve()?.eventBridge == nil else {
            // If bridge is already started and we need auto events, restart with auto events enabled
            if enableAutoEvents {
                let bridge = EventBridge.shared
                bridge.stop()
                bridge.start(enableAutoEvents: true)
                Log.debug("[GhostManager] EventBridge restarted with auto events enabled")
            }
            return
        }
        let bridge = EventBridge.shared
        bridge.start(enableAutoEvents: enableAutoEvents)
        if let appDelegate = AppDelegate.resolve() {
            appDelegate.eventBridge = bridge
        }
        Log.debug("[GhostManager] EventBridge started with enableAutoEvents=\(enableAutoEvents)")
    }

    // MARK: - SHIORI Initialization NOTIFYs

    /// UKADOC OnNotifyBalloonInfo R2. Exclude arrow, communication, sidecar
    /// and PNA files. Empty scopes must not shift the following scope's ID.
    static func balloonSurfaceList(files: [String]) -> String {
        ["balloons", "balloonk"].enumerated().compactMap { scope, prefix -> String? in
            let ids = Set(files.compactMap { file -> Int? in
                let name = file.lowercased()
                guard name.hasPrefix(prefix), name.hasSuffix(".png") else { return nil }
                let number = name.dropFirst(prefix.count).dropLast(4)
                guard number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
                return Int(number)
            })
            guard !ids.isEmpty else { return nil }
            return String(scope) + ":" + ids.sorted().map(String.init).joined(separator: ",")
        }.joined(separator: " ")
    }

    /// hwnd: Reference0 = キャラクター窓、Reference1 = バルーン窓（バイト値1区切り）。
    func sendWindowHandleNotify() {
        let bridge = EventBridge.shared
        let hwndValues = characterWindows.sorted(by: { $0.key < $1.key })
            .map { String($0.value.windowNumber) }
        let hwndRef0 = hwndValues.joined(separator: "\u{01}")
        let balloonHwnds = balloonWindows.sorted(by: { $0.key < $1.key })
            .map { String($0.value.windowNumber) }
        let hwndRef1 = balloonHwnds.joined(separator: "\u{01}")
        bridge.notifyCustom("hwnd", params: [
            "Reference0": hwndRef0,
            "Reference1": hwndRef1
        ], to: self, ignoreResponseScript: true)
    }

    var currentShellDisplayName: String {
        loadShellPath().flatMap { LegacyDescriptor.readDictionary(from: $0.appendingPathComponent("descript.txt"))?["name"] }
            ?? activeShellName
    }

    private var currentBalloonPath: String {
        let path = activeBalloonDirectoryURL?.path ?? balloonImageLoader?.balloonPath ?? ""
        return path.isEmpty || path.hasSuffix("/") ? path : path + "/"
    }

    /// A SAORI can have adjusted the offsets inside the notification itself.
    /// Do not reload dress-up or trigger another shell change for this.
    private func applyShellBalloonEdits() {
        guard let shell = loadShellPath(), let copies = (shioriRuntime as? SatoriAdapter)?.shellDescriptors,
              let edits = copies.balloonSettings(for: shell.appendingPathComponent("descript.txt")) else { return }
        shellBalloonSettings.merge(edits) { _, adjusted in adjusted }
    }

    func sendShellInfoNotify(security: ShioriSecurityContext = .local) {
        let shellURL = loadShellPath()
        let shellPath = shellURL.map { $0.path + "/" } ?? ""
        let shellName = currentShellDisplayName
        var surfaces = Set(parsedSurfaceDefs.keys)
        if let table = surfaceTable { surfaces.formUnion(table.definedSurfaceIDs) }
        if let shellURL, let files = try? FileManager.default.contentsOfDirectory(atPath: shellURL.path) {
            surfaces.formUnion(SurfaceTestCatalog.imageSurfaceIDs(fileNames: files))
        }
        EventBridge.shared.notify(.OnNotifyShellInfo, params: [
            "Reference0": shellName,
            "Reference1": shellPath,
            "Reference2": surfaces.sorted().map(String.init).joined(separator: ",")
        ], to: self, ignoreResponseScript: true, security: security)
        // Reloading a shell, even under the same name, replaces its parts.
        // Publish the definitions together, without a user-change event.
        sendDressupInfo(scope: currentScope, requestResponse: false, security: security)
        applyShellBalloonEdits()
    }

    func sendBalloonInfoNotify(security: ShioriSecurityContext = .local) {
        let balloonName = balloonConfig?.name ?? ""
        let balloonPath = currentBalloonPath
        let balloonFiles = balloonPath.isEmpty ? [] :
            ((try? FileManager.default.contentsOfDirectory(atPath: balloonPath)) ?? [])
        EventBridge.shared.notify(.OnNotifyBalloonInfo, params: [
            "Reference0": balloonName,
            "Reference1": balloonPath,
            "Reference2": Self.balloonSurfaceList(files: balloonFiles)
        ], to: self, ignoreResponseScript: true, security: security)
        applyShellBalloonEdits()
    }

    func sendInitializationNotifies(config: GhostConfiguration) {
        let bridge = EventBridge.shared

        sendWindowHandleNotify()

        // uniqueid: Owned SSTPの照合に使用するため、推測可能なフォルダ名ではなく
        // 起動セッション固有のIDを通知する。
        bridge.notifyCustom("uniqueid", params: [
            "Reference0": sstpUniqueID
        ], to: self, ignoreResponseScript: true)

        // basewareversion
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        bridge.notifyCustom("basewareversion", params: [
            "Reference0": version,
            "Reference1": "Ourin"
        ], to: self, ignoreResponseScript: true)

        // capability
        bridge.notifyCustom("capability", params: [
            "Reference0": "response",
            "Reference1": "nobreak",
            "Reference2": "communicate",
            "Reference3": "lock",
            "Reference4": "notify"
        ], to: self, ignoreResponseScript: true)

        // OnNotifySelfInfo: ref0=ghostName, ref1=sakuraName, ref2=keroName,
        //   ref3=shellName, ref4=shellPath, ref5=balloonName, ref6=balloonPath
        let shellName = currentShellDisplayName
        let shellPath = loadShellPath().map { $0.path + "/" } ?? ""
        let balloonName = balloonConfig?.name ?? ""
        let balloonPath = currentBalloonPath
        saveCharacterNames(sakuraName: config.sakuraName, keroName: config.keroName)
        bridge.notify(.OnNotifySelfInfo, params: [
            "Reference0": config.name,
            "Reference1": config.sakuraName,
            "Reference2": config.keroName ?? "",
            "Reference3": shellName,
            "Reference4": shellPath,
            "Reference5": balloonName,
            "Reference6": balloonPath
        ], to: self, ignoreResponseScript: true)

        sendShellInfoNotify()

        sendBalloonInfoNotify()
        if let dispatcher = AppDelegate.resolve()?.pluginDispatcher {
            let windows = characterWindows.sorted(by: { $0.key < $1.key }).map { $0.value }
            dispatcher.onGhostBoot(
                windows: windows,
                ghostName: config.name,
                shellName: shellName,
                ghostID: fmoID,
                path: ghostURL.path
            )
            dispatcher.onGhostInfoUpdate(
                windows: windows,
                ghostName: config.name,
                shellName: shellName,
                ghostID: fmoID,
                path: ghostURL.path
            )
        }

        sendUserInfoNotify()
        // OnNotifyHolidayInfo: 今日が祝日のときだけ、OnNotifyUserInfo の直後に送る。
        sendHolidayInfoNotify()

        // OnNotifyOSInfo: macOS/CPU/memory/uptime を実環境から通知する。
        bridge.notify(.OnNotifyOSInfo, params: SystemNotificationData.currentOSInfo().parameters, to: self, ignoreResponseScript: true)

        // OnNotifyFontInfo: Reference* にインストール済みフォントを1件ずつ並べる。
        bridge.notify(.OnNotifyFontInfo,
                      params: SystemNotificationData.fontParameters(SystemNotificationData.currentFontNames()), to: self, ignoreResponseScript: true)

        // OnNotifyInternationalInfo: タイムゾーン・DST・国・言語を通知する。
        bridge.notify(.OnNotifyInternationalInfo,
                      params: SystemNotificationData.currentInternationalInfo().parameters, to: self, ignoreResponseScript: true)

        // OnLanguageChange は起動直後も NOTIFY で通知し、言語リソースの場所を渡す。
        bridge.notify(.OnLanguageChange,
                      params: SystemNotificationData.currentLanguageInfo().parameters, to: self, ignoreResponseScript: true)

        // ownerghostname: list of all running ghosts
        let ghostName = config.sakuraName
        bridge.notifyCustom("ownerghostname", params: [
            "Reference0": ghostName
        ], to: self, ignoreResponseScript: true)

        Log.info("[GhostManager] Sent initialization NOTIFY events (hwnd, uniqueid, capability, OnNotifySelfInfo, etc.)")
    }

    /// OnNotifyUserInfo を現在のユーザー設定で送信する。
    /// 起動時だけでなく、設定ダイアログで呼び方が変更された時にも使用する。
    func sendUserInfoNotify() {
        let info = SystemNotificationData.currentUserInfo(addressName: resourceManager.username)
        EventBridge.shared.notify(.OnNotifyUserInfo, params: info.parameters, to: self, ignoreResponseScript: true)
    }
}

// MARK: - Owner Draw Menu Actions
extension GhostManager {
    /// メニューアクションを処理
    func handleMenuAction(_ action: String) {
        if action.hasPrefix(PluginMenuEntry.actionPrefix) {
            executePluginMenuAction(action)
            return
        }
        switch action {
        case "menu_dictation":
            DictationPalette.shared.toggle(for: self)
        case "menu_plugin_browser":
            DispatchQueue.main.async { PluginBrowserWindow.show() }
        case "menu_ghost_info":
            showGhostInfo()
        case let action where action.hasPrefix("switch_ghost:"):
            let ghostID = String(action.dropFirst("switch_ghost:".count))
            switchGhost(to: ghostID)
        case let action where action.hasPrefix("switch_shell:"):
            let shellID = String(action.dropFirst("switch_shell:".count))
            switchShell(to: shellID)
        case let action where action.hasPrefix("switch_balloon:"):
            let balloonID = String(action.dropFirst("switch_balloon:".count))
            switchBalloon(to: balloonID)
        case let action where action.hasPrefix("dressup_bindgroup:"):
            let raw = String(action.dropFirst("dressup_bindgroup:".count))
            let parts = raw.split(separator: ":").map(String.init)
            if parts.count == 2, let scope = Int(parts[0]), let bindID = Int(parts[1]) {
                toggleDressupBindGroup(scope: scope, bindGroupID: bindID)
            } else if let bindID = Int(raw) {
                toggleDressupBindGroup(scope: currentScope, bindGroupID: bindID)
            }
        case "menu_communicate":
            showCommunicateBox()
        case "menu_reload":
            reloadGhost()
        case "menu_vanish":
            vanishCurrentGhost()
        case "menu_update":
            checkNetworkUpdate()
        case "menu_settings":
            showSettings()
        case "menu_quit":
            NSApplication.shared.terminate(nil)
        default:
            Log.info("[GhostManager] Unknown menu action: \(action)")
        }
    }

    private func executePluginMenuAction(_ action: String) {
        guard let appDelegate = AppDelegate.resolve(),
              let registry = appDelegate.pluginRegistry,
              let entry = registry.pluginMenuEntry(forActionIdentifier: action) else {
            Log.info("[GhostManager] Unknown plugin menu action: \(action)")
            return
        }

        guard entry.canDispatchRequests else {
            Log.info("[GhostManager] Plugin menu item is metadata-only: \(entry.pluginName) / \(entry.itemID)")
            return
        }

        guard let config = ghostConfig,
              let dispatcher = appDelegate.pluginDispatcher else {
            Log.info("[GhostManager] Plugin dispatcher unavailable for menu action: \(entry.pluginID)")
            return
        }

        dispatcher.onMenuExec(
            menuItemID: entry.itemID,
            targetPluginID: entry.pluginID,
            windows: characterWindows.sorted(by: { $0.key < $1.key }).map { $0.value },
            ghostName: config.name,
            shellName: activeShellName,
            ghostID: fmoID,
            path: ghostURL.path,
            callerGhost: self
        )
    }
    
    /// ゴースト情報を表示
    private func showGhostInfo() {
        let alert = NSAlert()
        alert.messageText = ghostConfig?.name ?? NSLocalizedString("Ghost Info", comment: "ghost info dialog title")
        var lines: [String] = []
        lines.append("Path: \(ghostURL.path)")
        lines.append("Shell: \(activeShellName)")
        if let sakura = ghostConfig?.sakuraName, !sakura.isEmpty {
            lines.append("Sakura: \(sakura)")
        }
        if let kero = ghostConfig?.keroName, !kero.isEmpty {
            lines.append("Kero: \(kero)")
        }
        if let home = ghostConfig?.homeurl, !home.isEmpty {
            lines.append("Home URL: \(home)")
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: NSLocalizedString("OK", comment: "ok button"))
        alert.alertStyle = .informational
        alert.runModal()
    }
    
    /// 設定を表示
    private func showSettings() {
        DispatchQueue.main.async {
            if #available(macOS 13, *) {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } else {
                NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
            }
            let settingsID = NSUserInterfaceItemIdentifier("SettingsWindow")
            for window in NSApplication.shared.windows {
                if window.identifier == settingsID || window.title == NSLocalizedString("Settings", comment: "Settings window title") {
                    window.makeKeyAndOrderFront(nil)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    return
                }
            }
            let controller = NSHostingController(rootView: ContentView())
            let window = NSWindow(contentViewController: controller)
            window.identifier = settingsID
            window.title = NSLocalizedString("Settings", comment: "Settings window title")
            window.setContentSize(NSSize(width: 900, height: 600))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
    
    /// 話しかけるダイアログを表示
    private func showCommunicateBox() {
        DispatchQueue.main.async {
            self.showCommunicateBoxDialog(timeoutMs: nil, initialText: "")
        }
    }

    /// ゴーストを再読み込み
    private func reloadGhost() {
        let name = ghostConfig?.name ?? ""
        Log.info("[GhostManager] Reloading ghost: \(name)")
        guard !isShuttingDown else { return }
        pendingDestroyReason = "reload" // shutdown() 時の OnDestroy Reference0 に反映
        guard beginCloseSequence(
            reason: "reload",
            completion: { [weak self] in
                guard let self,
                      let appDelegate = AppDelegate.resolve() else { return }
                if appDelegate.ghostManager === self {
                    appDelegate.runGhost(at: self.ghostURL, bootRequest: .reload)
                } else if appDelegate.allGhostManagers.contains(where: { $0 === self }) {
                    appDelegate.terminateAdditionalGhost(self)
                    appDelegate.launchAdditionalGhost(at: self.ghostURL, bootRequest: .reload)
                }
            }
        ) else {
            pendingDestroyReason = nil
            return
        }
    }

    /// ゴーストを消滅させる
    private func vanishCurrentGhost() {
        executeVanish(uninstall: true, query: true)
    }

    /// ネットワーク更新を確認
    private func checkNetworkUpdate() {
        // UKADOC: メニューからの更新指示は、応答スクリプトで標準更新を
        // カスタマイズできる。204（空応答）の場合だけ標準処理へ進む。
        let params = EventReferenceTable.params(
            forEvent: EventID.OnUpdateProcessExec.rawValue,
            refs: ["executionReason": "manual"]
        )
        if EventBridge.shared.requestScript(
            .OnUpdateProcessExec,
            params: params,
            to: self
        ) != nil {
            Log.debug("[GhostManager] OnUpdateProcessExec returned a script; standard update is deferred to the ghost")
            return
        }

        // メニュー操作でも更新検査本体を通し、候補検出・適用・失敗理由まで同じイベント列を発火する。
        checkGhostUpdate(options: ["--reason=manual"])
    }

    /// ゴーストを切り替え
    private func switchGhost(to ghostID: String) {
        let target = ghostID.trimmingCharacters(in: .whitespacesAndNewlines).removingPercentEncoding ?? ghostID
        guard !target.isEmpty else {
            Log.info("[GhostManager] switch_ghost ignored: empty target")
            return
        }
        switchGhost(named: target, options: ["--option=raise-event"])
    }
    
    /// シェルを切り替え
    private func switchShell(to shellID: String) {
        let rawTarget = shellID.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = rawTarget.removingPercentEncoding ?? rawTarget
        guard !target.isEmpty else {
            Log.info("[GhostManager] switch_shell ignored: empty target")
            return
        }

        if switchShell(named: target, raiseEvent: true) {
            return
        }

        // Fallback for menu actions that pass index-like values (e.g. "0" / "shell1")
        let shellRoot = ghostURL.appendingPathComponent("shell")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: shellRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            Log.info("[GhostManager] switch_shell failed: shell directory is unavailable")
            return
        }
        let shellNames = entries
            .filter { $0.hasDirectoryPath }
            .map(\.lastPathComponent)
            .sorted()

        let normalized = target.lowercased()
        var resolvedIndex: Int?
        if let n = Int(normalized) {
            resolvedIndex = n
        } else if normalized.hasPrefix("shell"), let n = Int(normalized.dropFirst("shell".count)) {
            resolvedIndex = n
        }

        guard let index = resolvedIndex, shellNames.indices.contains(index) else {
            Log.info("[GhostManager] switch_shell failed: unknown target \(target)")
            return
        }

        let resolvedName = shellNames[index]
        if !switchShell(named: resolvedName, raiseEvent: true) {
            Log.info("[GhostManager] switch_shell failed: resolved shell not available \(resolvedName)")
        }
    }
    
    /// バルーンを切り替え
    private func switchBalloon(to balloonID: String) {
        let identifier = balloonID.removingPercentEncoding ?? balloonID
        if let id = Int(identifier) {
            switchBalloon(to: id, scope: currentScope)
        } else {
            if !switchBalloon(named: identifier, scope: currentScope, raiseEvent: true) {
                Log.info("[GhostManager] Invalid balloon ID: \(balloonID)")
            }
        }
    }
}
