import AppKit
import QuartzCore
import SwiftUI

/// 「出してすぐ消える」SERIKO 上書きアニメーション（以下スタンプ）1件ぶんの定義。
///
/// 対象は次の形だけ:
/// ```
/// animationN.interval,never
/// animationN.pattern0,overlay,<画像>,0,x,y
/// animationN.pattern1,overlay,-1,<ウェイト>,x,y
/// ```
/// UKADOC のウェイトは「そのコマを描画するまでの待ち時間」なので、開始と同時に画像を出し、
/// pattern1 のウェイトが過ぎたら消す。伺かDOOM (SSP_DOOM) はこの形の定義を 1 窓あたり
/// 3,840 個持ち、1 フレームに 13,440 回 `\i` で開始する。汎用の SERIKO 実行系は
/// アニメーションごとに状態・オーバーレイ・完了通知を持つため、この量を捌けない。
struct SerikoStampTemplate: Equatable {
    let animationID: Int
    let surfaceID: Int
    let x: Int
    let y: Int
    /// 画像を出してから消すまでの秒数。
    let lifetime: TimeInterval

    static func make(from definition: SerikoParser.AnimationDefinition) -> SerikoStampTemplate? {
        guard definition.interval == .never,
              definition.options.isEmpty,
              definition.surfaceOption == nil,
              definition.seriesOption == nil,
              !definition.pingPong,
              definition.alignX == nil,
              definition.alignY == nil,
              definition.patterns.count == 2 else { return nil }
        let show = definition.patterns[0]
        let hide = definition.patterns[1]
        // ウェイトが「最小-最大」の乱数指定（SSP 拡張）なら汎用経路で扱う。
        func hasFixedWait(_ pattern: SerikoPattern) -> Bool {
            pattern.durationRange.map { $0.lowerBound == $0.upperBound } ?? true
        }
        guard show.method == .overlay,
              show.surfaceID >= 0,
              show.duration == 0,
              hasFixedWait(show),
              // 消すコマは overlay 系の -1 に限る。move・start・stop 等は surfaceID 欄が
              // 空欄や括弧で -1 になるが、消去ではないので汎用経路で扱う。
              hide.method == .overlay || hide.method == .overlayFast,
              hide.surfaceID == -1,
              hide.duration >= 0,
              hasFixedWait(hide) else { return nil }
        return SerikoStampTemplate(
            animationID: definition.id,
            surfaceID: show.surfaceID,
            x: show.x,
            y: show.y,
            lifetime: TimeInterval(hide.duration) / 1000.0
        )
    }
}

/// スタンプ用に展開した画像。画素は乗算済みアルファの RGBA8（メモリ上 R,G,B,A の順）。
final class SerikoStampBitmap {
    let width: Int
    let height: Int
    let pixels: [UInt32]
    /// 全画素が不透明。下にあるスタンプを完全に隠すので、重ね直しを省ける。
    let isOpaque: Bool

    init(width: Int, height: Int, pixels: [UInt32]) {
        self.width = width
        self.height = height
        self.pixels = pixels
        self.isOpaque = !pixels.contains { ($0 >> 24) != 0xFF }
    }

    convenience init?(image: NSImage) {
        let width = Int(image.size.width.rounded())
        let height = Int(image.size.height.rounded())
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        var pixels = [UInt32](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: SerikoStampLayer.colorSpace,
                bitmapInfo: SerikoStampLayer.bitmapInfo
            ) else { return false }
            context.interpolationQuality = .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, pixels: pixels)
    }
}

/// 1 スコープぶんのスタンプを 1 枚のビットマップへ合成して表示するレイヤー。
///
/// メインスレッド専用。重なりの上下は UKADOC の既定どおりアニメーション ID の大きい方を上にする。
final class SerikoStampLayer: ObservableObject {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    private struct Entry {
        let animationID: Int
        let bitmap: SerikoStampBitmap
        let cell: Int
        let lifetime: TimeInterval
        /// 0 は停止中。開始のたびに新しい値を振り、古い期限切れ予約を見分ける。
        var activeSequence: UInt64 = 0
        var expiresAt: CFTimeInterval = 0
    }

    /// 同じ矩形へ描くスタンプの集まり。
    private struct Cell {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        var activeSlots: [Int] = []
        /// 稼働中でアニメーション ID が最大のスロット。無ければ -1。
        var topSlot: Int = -1
    }

    private struct Expiration {
        let slot: Int
        let sequence: UInt64
        let expiresAt: CFTimeInterval
    }

    /// 同じ寿命のスタンプは開始順に期限が来るので、寿命ごとの待ち行列で足りる。
    private struct ExpirationQueue {
        var items: [Expiration] = []
        var head = 0
    }

    let width: Int
    let height: Int
    private let pixels: UnsafeMutablePointer<UInt32>

    private var entries: [Entry] = []
    private var slotByAnimationID: [Int: Int] = [:]
    /// スタンプではないと判定済みの ID。毎回定義を調べ直さないための記録。
    private var rejectedAnimationIDs: Set<Int> = []
    private var cells: [Cell] = []
    private var cellByRect: [UInt64: Int] = [:]
    /// 矩形どうしが「同一か、まったく重ならないか」のどちらかである間は true。
    /// false になったら、変更のたびに全体を ID 順で描き直す。
    private var cellsAreDisjoint = true
    private var needsFullRebuild = false
    private var expirations: [Int: ExpirationQueue] = [:]
    private var sequence: UInt64 = 0
    private(set) var activeCount = 0
    private var dirty = false

    weak var hostView: SerikoStampHostView? {
        didSet { if hostView !== oldValue { publish() } }
    }

    init?(size: CGSize) {
        let width = Int(size.width.rounded())
        let height = Int(size.height.rounded())
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { return nil }
        self.width = width
        self.height = height
        pixels = UnsafeMutablePointer<UInt32>.allocate(capacity: width * height)
        pixels.initialize(repeating: 0, count: width * height)
    }

    deinit {
        pixels.deallocate()
    }

    // MARK: - 登録

    func slot(for animationID: Int) -> Int? {
        slotByAnimationID[animationID]
    }

    func isRejected(_ animationID: Int) -> Bool {
        rejectedAnimationIDs.contains(animationID)
    }

    func reject(_ animationID: Int) {
        rejectedAnimationIDs.insert(animationID)
    }

    /// スタンプを登録してスロット番号を返す。画面外に出て描く画素が無い場合は nil。
    func register(_ template: SerikoStampTemplate, bitmap: SerikoStampBitmap) -> Int? {
        if let slot = slotByAnimationID[template.animationID] { return slot }
        guard template.x >= 0, template.y >= 0,
              template.x + bitmap.width <= width,
              template.y + bitmap.height <= height else {
            // はみ出す画像は切り抜きが要る。数が少ない想定なので汎用経路に任せる。
            return nil
        }
        let rectKey = (UInt64(UInt16(truncatingIfNeeded: template.x)) << 48)
            | (UInt64(UInt16(truncatingIfNeeded: template.y)) << 32)
            | (UInt64(UInt16(truncatingIfNeeded: bitmap.width)) << 16)
            | UInt64(UInt16(truncatingIfNeeded: bitmap.height))
        let cellIndex: Int
        if let existing = cellByRect[rectKey] {
            cellIndex = existing
        } else {
            let cell = Cell(x: template.x, y: template.y, width: bitmap.width, height: bitmap.height)
            if cellsAreDisjoint {
                for other in cells where
                    cell.x < other.x + other.width && other.x < cell.x + cell.width &&
                    cell.y < other.y + other.height && other.y < cell.y + cell.height {
                    cellsAreDisjoint = false
                    break
                }
            }
            cellIndex = cells.count
            cells.append(cell)
            cellByRect[rectKey] = cellIndex
        }
        let slot = entries.count
        entries.append(Entry(animationID: template.animationID, bitmap: bitmap, cell: cellIndex,
                             lifetime: template.lifetime))
        slotByAnimationID[template.animationID] = slot
        return slot
    }

    // MARK: - 開始・停止

    /// スタンプを出す。稼働中なら寿命を延ばすだけで、重なり順（ID 順）は変わらない。
    func start(slot: Int, now: CFTimeInterval) {
        sequence &+= 1
        let wasActive = entries[slot].activeSequence != 0
        entries[slot].activeSequence = sequence
        let expiresAt = now + entries[slot].lifetime
        entries[slot].expiresAt = expiresAt
        let key = Int((entries[slot].lifetime * 1000).rounded())
        expirations[key, default: ExpirationQueue()].items
            .append(Expiration(slot: slot, sequence: sequence, expiresAt: expiresAt))
        guard !wasActive else { return }

        activeCount += 1
        let cellIndex = entries[slot].cell
        cells[cellIndex].activeSlots.append(slot)
        guard cellsAreDisjoint else {
            let top = cells[cellIndex].topSlot
            if top < 0 || entries[top].animationID < entries[slot].animationID {
                cells[cellIndex].topSlot = slot
            }
            needsFullRebuild = true
            dirty = true
            return
        }
        let top = cells[cellIndex].topSlot
        if top < 0 || entries[top].animationID < entries[slot].animationID {
            cells[cellIndex].topSlot = slot
            if entries[slot].bitmap.isOpaque {
                blit(entries[slot].bitmap, to: cells[cellIndex], replacing: true)
            } else {
                redraw(cellIndex)
            }
            dirty = true
        } else if !entries[top].bitmap.isOpaque {
            // 上のスタンプが透けるので、下に入った新しいスタンプも見える。
            redraw(cellIndex)
            dirty = true
        }
    }

    func isActive(animationID: Int) -> Bool {
        guard let slot = slotByAnimationID[animationID] else { return false }
        return entries[slot].activeSequence != 0
    }

    /// 稼働中なら消えるまでの残り秒数。
    func remainingLifetime(animationID: Int, now: CFTimeInterval) -> TimeInterval? {
        guard let slot = slotByAnimationID[animationID], entries[slot].activeSequence != 0 else { return nil }
        return max(0, entries[slot].expiresAt - now)
    }

    /// `\![anim,clear,ID]` などによる明示停止。
    @discardableResult
    func stop(animationID: Int) -> Bool {
        guard let slot = slotByAnimationID[animationID], entries[slot].activeSequence != 0 else { return false }
        deactivate(slot)
        return true
    }

    func stopAll() {
        guard activeCount > 0 else { return }
        for index in entries.indices { entries[index].activeSequence = 0 }
        for index in cells.indices {
            cells[index].activeSlots.removeAll(keepingCapacity: true)
            cells[index].topSlot = -1
        }
        expirations.removeAll(keepingCapacity: true)
        activeCount = 0
        pixels.update(repeating: 0, count: width * height)
        needsFullRebuild = false
        dirty = true
    }

    /// 期限の来たスタンプを消す。
    func expire(now: CFTimeInterval) {
        guard activeCount > 0 else { return }
        for key in Array(expirations.keys) {
            guard var queue = expirations[key] else { continue }
            while queue.head < queue.items.count, queue.items[queue.head].expiresAt <= now {
                let item = queue.items[queue.head]
                queue.head += 1
                if entries[item.slot].activeSequence == item.sequence {
                    deactivate(item.slot)
                }
            }
            if queue.head == queue.items.count {
                queue.items.removeAll(keepingCapacity: true)
                queue.head = 0
            } else if queue.head > 8192, queue.head * 2 > queue.items.count {
                queue.items.removeFirst(queue.head)
                queue.head = 0
            }
            expirations[key] = queue
        }
    }

    private func deactivate(_ slot: Int) {
        entries[slot].activeSequence = 0
        activeCount -= 1
        let cellIndex = entries[slot].cell
        if let position = cells[cellIndex].activeSlots.firstIndex(of: slot) {
            cells[cellIndex].activeSlots.remove(at: position)
        }
        let wasTop = cells[cellIndex].topSlot == slot
        if wasTop {
            var top = -1
            for candidate in cells[cellIndex].activeSlots
            where top < 0 || entries[candidate].animationID > entries[top].animationID {
                top = candidate
            }
            cells[cellIndex].topSlot = top
        }
        guard cellsAreDisjoint else {
            needsFullRebuild = true
            dirty = true
            return
        }
        let top = cells[cellIndex].topSlot
        if wasTop || (top >= 0 && !entries[top].bitmap.isOpaque) {
            redraw(cellIndex)
            dirty = true
        }
    }

    // MARK: - 描画

    private func redraw(_ cellIndex: Int) {
        let cell = cells[cellIndex]
        for row in 0..<cell.height {
            (pixels + (cell.y + row) * width + cell.x).update(repeating: 0, count: cell.width)
        }
        let slots = cell.activeSlots.sorted { entries[$0].animationID < entries[$1].animationID }
        for slot in slots {
            blit(entries[slot].bitmap, to: cell, replacing: false)
        }
    }

    private func rebuildAll() {
        pixels.update(repeating: 0, count: width * height)
        let active = entries.indices
            .filter { entries[$0].activeSequence != 0 }
            .sorted { entries[$0].animationID < entries[$1].animationID }
        for slot in active {
            blit(entries[slot].bitmap, to: cells[entries[slot].cell], replacing: false)
        }
        needsFullRebuild = false
    }

    private func blit(_ bitmap: SerikoStampBitmap, to cell: Cell, replacing: Bool) {
        bitmap.pixels.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            for row in 0..<cell.height {
                let destination = pixels + (cell.y + row) * width + cell.x
                let sourceRow = base + row * bitmap.width
                if replacing || bitmap.isOpaque {
                    destination.update(from: sourceRow, count: cell.width)
                    continue
                }
                for column in 0..<cell.width {
                    let src = sourceRow[column]
                    let alpha = src >> 24
                    if alpha == 0xFF {
                        destination[column] = src
                    } else if alpha != 0 {
                        destination[column] = Self.sourceOver(src, destination[column])
                    }
                }
            }
        }
    }

    /// 乗算済みアルファどうしの source-over。
    @inline(__always)
    private static func sourceOver(_ src: UInt32, _ dst: UInt32) -> UInt32 {
        let inverse = 255 - (src >> 24)
        var result: UInt32 = 0
        for shift in stride(from: UInt32(0), through: 24, by: 8) {
            let s = (src >> shift) & 0xFF
            let d = (dst >> shift) & 0xFF
            let blended = min(255, s + (d * inverse + 127) / 255)
            result |= blended << shift
        }
        return result
    }

    /// 変更があれば画面へ反映する。
    func flush() {
        guard dirty else { return }
        if needsFullRebuild { rebuildAll() }
        dirty = false
        publish()
    }

    private func publish() {
        guard let hostView else { return }
        hostView.show(activeCount > 0 ? makeImage() : nil)
    }

    func makeImage() -> CGImage? {
        let data = Data(bytes: pixels, count: width * height * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: Self.colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// サーフェス座標（左上原点）の画素が見えているか。
    func isVisible(at point: CGPoint) -> Bool {
        guard activeCount > 0 else { return false }
        if needsFullRebuild { rebuildAll() }
        let x = Int(point.x.rounded(.down))
        let y = Int(point.y.rounded(.down))
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        return (pixels[y * width + x] >> 24) != 0
    }

    /// テスト用: サーフェス座標の画素（R,G,B,A の順に下位バイトから）。
    func pixel(x: Int, y: Int) -> UInt32 {
        if needsFullRebuild { rebuildAll() }
        guard x >= 0, y >= 0, x < width, y < height else { return 0 }
        return pixels[y * width + x]
    }
}

/// スタンプレイヤーの表示先。SwiftUI の再評価を通さず、`CALayer.contents` を直接差し替える。
final class SerikoStampHostView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.magnificationFilter = .nearest
        layer?.minificationFilter = .linear
        layer?.contentsGravity = .resize
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override var isFlipped: Bool { true }

    /// クリック判定はキャラクター窓のホスティングビューが画素単位で行う。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
    }
}

struct SerikoStampLayerView: NSViewRepresentable {
    let stampLayer: SerikoStampLayer

    func makeNSView(context: Context) -> SerikoStampHostView {
        let view = SerikoStampHostView(frame: CGRect(x: 0, y: 0, width: stampLayer.width, height: stampLayer.height))
        stampLayer.hostView = view
        return view
    }

    func updateNSView(_ nsView: SerikoStampHostView, context: Context) {
        if stampLayer.hostView !== nsView {
            stampLayer.hostView = nsView
        }
    }
}
