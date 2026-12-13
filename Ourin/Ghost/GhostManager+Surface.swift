import SwiftUI
import AppKit
import CoreImage
import ImageIO
import Combine
import UserNotifications

/// シェルの `seriko.use_self_alpha` によるサーフェス透過モード。
enum SurfaceTransparencyMode: Equatable {
    case legacy
    case useSelfAlpha
    case full

    static func parse(_ rawValue: String?) -> Self {
        switch rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true": return .useSelfAlpha
        case "full": return .full
        default: return .legacy
        }
    }
}

// MARK: - Surface Loading and Compositing

extension GhostManager {
    private func nextSurfaceRequestGeneration(for scope: Int) -> UInt64 {
        let next = (surfaceRequestGenerationByScope[scope] ?? 0) &+ 1
        surfaceRequestGenerationByScope[scope] = next
        return next
    }

    private func isCurrentSurfaceRequest(_ generation: UInt64, for scope: Int) -> Bool {
        surfaceRequestGenerationByScope[scope] == generation
    }

    /// サーフェス切替後のイベントを、表示成功・非表示の両方で同じ形式にする。
    private func dispatchSurfaceChange(
        scope: Int,
        newSurfaceID: Int,
        oldSurfaceID: Int,
        newSurfaceSize: NSSize
    ) {
        // UKADOC: Reference0 = sakura(scope0) の現在サーフェスID,
        // Reference1 = kero(scope1) の現在サーフェスID,
        // Reference2 = 変化したキャラのスコープ,サーフェスID。
        let sakuraSurface = characterViewModels[0]?.currentSurfaceID ?? (scope == 0 ? newSurfaceID : 0)
        let keroSurface = characterViewModels[1]?.currentSurfaceID ?? (scope == 1 ? newSurfaceID : 0)
        let params: [String: String] = [
            "sakuraSurface": String(sakuraSurface),
            "keroSurface": String(keroSurface),
            "changedScope": "\(scope),\(newSurfaceID)"
        ]
        EventBridge.shared.notify(.OnSurfaceChange, refs: params, to: self, ignoreResponseScript: true)
        EventBridge.shared.notifyOtherSurfaceChange(
            from: self,
            scope: scope,
            newSurfaceID: newSurfaceID,
            oldSurfaceID: oldSurfaceID,
            newSurfaceSize: newSurfaceSize
        )
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
        Log.debug("[GhostManager] OnSurfaceChange dispatched: sakura=\(sakuraSurface) kero=\(keroSurface) (changed scope\(scope) \(oldSurfaceID)->\(newSurfaceID))")
    }

    /// `\![set,property,currentghost.scope(N).surface.num,ID]` 等の SET を実サーフェス/アニメへ反映する。
    /// UKADOC では surface.num / animation.num / seriko.defaultsurface は WRITE 可。プロパティの
    /// 読み戻し配線（live scopeData）とは独立に、ここでは SET の副作用（表示変更）のみを適用する。
    @discardableResult
    func applyScopePropertySideEffect(key: String, value: String) -> Bool {
        var k = key
        if k.hasPrefix("currentghost.") { k = String(k.dropFirst("currentghost.".count)) }
        guard k.hasPrefix("scope(") else { return false }
        let afterParen = k.dropFirst("scope(".count)
        guard let close = afterParen.firstIndex(of: ")") else { return false }
        guard let scopeID = Int(afterParen[..<close]) else { return false }
        var rest = String(afterParen[afterParen.index(after: close)...])
        guard rest.first == "." else { return false }
        rest.removeFirst()

        // 対象スコープを一時的に currentScope にして既存 API を再利用する（\4/\5 と同じ手法）。
        // updateSurface / playAnimation は currentScope を同期的に読むため、直後の復元で問題ない。
        func withScope(_ body: () -> Void) {
            let previousScope = currentScope
            currentScope = scopeID
            body()
            currentScope = previousScope
        }

        switch rest {
        case "surface.num", "seriko.defaultsurface":
            guard let sid = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
            withScope { updateSurface(id: sid) }
            return true
        case "animation.num":
            let rawIDs = value.split(separator: ",", omittingEmptySubsequences: false)
            let animationIDs = rawIDs.compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            guard !rawIDs.isEmpty, animationIDs.count == rawIDs.count else { return false }
            withScope {
                for animationID in animationIDs {
                    playAnimation(id: animationID, wait: false)
                }
            }
            return true
        default:
            return false
        }
    }

    func updateSurface(id rawID: Int, resolveAlias: Bool = true, completion: (() -> Void)? = nil) {
        guard !didShutdown else { return }
        let id = resolveAlias ? resolveNumericSurfaceAlias(rawID, scope: currentScope) : rawID
        let scope = currentScope
        let oldSurfaceID = characterViewModels[scope]?.currentSurfaceID ?? 0
        let requestGeneration = nextSurfaceRequestGeneration(for: scope)

        if id < 0 {
            // \s[-1] は「このスコープを非表示」にする指定。画像が見つからない
            // 通常のロード失敗とは異なり、直前の画像を残してはいけない。
            DispatchQueue.main.async { [weak self] in
                defer { completion?() }
                guard let self,
                      self.isCurrentSurfaceRequest(requestGeneration, for: scope) else { return }

                self.beginSurfaceReplacement(scope: scope)
                if let vm = self.characterViewModels[scope] {
                    vm.image = nil
                    vm.currentSurfaceID = -1
                }
                self.characterWindows[scope]?.orderOut(nil)
                self.positionBalloonWindow()
                self.dispatchSurfaceChange(
                    scope: scope,
                    newSurfaceID: -1,
                    oldSurfaceID: oldSurfaceID,
                    newSurfaceSize: .zero
                )
                self.startSerikoLoopIfNeeded()
                Log.debug("[GhostManager] Hid scope \(scope) for explicit surface -1")
            }
            return
        }
        
        DispatchQueue.global(qos: .userInitiated).async {
            let image = self.loadImage(surfaceId: id, scope: scope)
            DispatchQueue.main.async {
                defer { completion?() }
                guard self.isCurrentSurfaceRequest(requestGeneration, for: scope) else {
                    Log.debug("[GhostManager] Ignoring stale surface request \(id) for scope \(scope)")
                    return
                }

                // If requested surface doesn't exist, keep current surface
                guard let image = image else {
                    Log.info("[GhostManager] Surface \(id) not found for scope \(scope), keeping current surface")
                    return
                }

                self.beginSurfaceReplacement(scope: scope)
                // 遅延生成: 未作成スコープのウィンドウ/VM をここで生成する（大量キャラ対応）
                self.ensureCharacterWindow(for: scope)

                if let vm = self.characterViewModels[scope] {
                    vm.image = image
                    vm.currentSurfaceID = id
                }
                self.loadAnimationsForCurrentSurface(surfaceID: id, scope: scope)
                if let win = self.characterWindows[scope] {
                    // Resize window to fit to new surface
                    win.setContentSize(image.size)
                    win.orderFront(nil)
                    self.osuwariTracker?.update(scope: scope)
                    self.relayoutDefaultCharacterWindows()
                    self.positionBalloonWindow()
                }
                self.dispatchSurfaceChange(
                    scope: scope,
                    newSurfaceID: id,
                    oldSurfaceID: oldSurfaceID,
                    newSurfaceSize: image.size
                )
            }
        }
    }

    // Commit only the winning request. A missing PNG must leave the previous
    // frame, its animation state and its visible dress-up hit regions together.
    private func beginSurfaceReplacement(scope: Int) {
        prepareSerikoForSurfaceTransition(scope: scope)
        guard let vm = characterViewModels[scope] else { return }
        vm.resetBaseFrames()
        vm.overlays.removeAll()
        vm.displayedStaticBindAnimations.removeAll()
        vm.serikoMoveOffset = .zero
    }

    // MARK: - OnSurfaceRestore

    // UKADOC（OnSurfaceRestore）: トーク後一定時間経過後に一度発生。SSP では喋りタイムアウトの
    // 秒数 + 15 秒後（つまりバルーンが閉じてから 15 秒後）。喋りタイムアウトが 0 のときだけ、
    // OnSurfaceRestore が発生するまでバルーンが表示され続ける。
    // サーフェスの変更ではなくトークの表示を起点にし、トーク中・選択肢待ち・バルーン表示中は送らない。

    /// バルーンにトークを表示した。閉じるまでは OnSurfaceRestore を送らない。
    func noteTalkShownForSurfaceRestore() {
        surfaceRestorePending = true
        cancelSurfaceRestoreTimer()
    }

    func cancelSurfaceRestoreTimer() {
        surfaceRestoreTimer?.invalidate()
        surfaceRestoreTimer = nil
    }

    /// トークが終わってバルーンが閉じていれば、`surfaceRestoreDelay` 秒後に OnSurfaceRestore を一度送る。
    /// トークの終わり・喋りタイムアウト・選択肢の決定や時間切れなど、閉じうる時点ごとに呼ぶ。
    func scheduleSurfaceRestoreIfTalkEnded() {
        guard surfaceRestorePending,
              surfaceRestoreTimer == nil,
              isTalkClosedForSurfaceRestore() else { return }
        surfaceRestoreTimer = Timer.scheduledTimer(withTimeInterval: surfaceRestoreDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.surfaceRestoreTimer = nil
            self.dispatchSurfaceRestore()
        }
    }

    /// 再生・クリック待ち・選択肢待ちがなく、喋りタイムアウトで閉じるバルーンも残っていない。
    /// 喋りタイムアウト 0 のバルーンは表示中でも閉じたものとして数える（OnSurfaceRestore まで表示する）。
    private func isTalkClosedForSurfaceRestore() -> Bool {
        !isPlaying
            && pendingClick == nil
            && pendingChoices.isEmpty
            && inlineChoiceIndices.isEmpty
            && !hasTalkBalloonAwaitingTimeout()
    }

    private func dispatchSurfaceRestore() {
        // 待つ間に再生や選択肢待ちが始まっていたら送らず、次に閉じた時点から数え直す。
        guard surfaceRestorePending, isTalkClosedForSurfaceRestore() else { return }
        // UKADOC: パッシブモード（誘導モードを含む）では OnSurfaceRestore が来ない。
        guard !passiveModeActive, !inductionModeActive else { return }
        surfaceRestorePending = false
        // 喋りタイムアウト 0 で残したバルーンは、OnSurfaceRestore の時点で閉じる。
        for vm in balloonViewModels.values where !vm.text.isEmpty || !vm.balloonImages.isEmpty {
            vm.resetBalloonContent()
        }
        // UKADOC: Reference0 = 本体側(scope0)の現在サーフェス, Reference1 = 相方側(scope1)の現在サーフェス
        let sakuraSurface = characterViewModels[0]?.currentSurfaceID ?? 0
        let keroSurface = characterViewModels[1]?.currentSurfaceID ?? 0
        let params: [String: String] = [
            "sakuraSurface": String(sakuraSurface),
            "keroSurface": String(keroSurface)
        ]
        // 自分のトークの後の復帰なので、このゴーストだけへ GET で送り、応答を再生する。
        EventBridge.shared.request(.OnSurfaceRestore, refs: params, to: self)
        Log.debug("[GhostManager] OnSurfaceRestore dispatched")
    }

    func loadImage(
        surfaceId: Int,
        scope: Int,
        applyTransparency: Bool = true,
        transparencyMode: SurfaceTransparencyMode? = nil
    ) -> NSImage? {
        guard let shellURL = loadShellPath() else {
            Log.info("[GhostManager] Cannot load surface: shell path unavailable")
            return nil
        }
        let effectiveTransparencyMode = transparencyMode ?? surfaceTransparencyMode
        // An element-only surface has no surfaceN.png fallback. Its definition
        // must be available before the first image, not after that image loads.
        // Keep this first-load snapshot local: image loading also runs off-main.
        var definitions = surfaceDefinitionSnapshot(for: shellURL).definitions
        if definitions.isEmpty, let bundle = SurfaceDefinitionLoader.load(from: shellURL) {
            definitions = SerikoParser.parseSurfaces(bundle.content)
        }
        // surfacetable.txt filters the developer's surface list. A SERIKO
        // frame may reference a loose image with no surfaceN block or entry.
        let elements = definitions[surfaceId]?.elements ?? []
        let elementImages = elements.map { element in
            (element: element, url: Self.surfaceElementURL(element.filename, in: shellURL))
        }
        let candidates = Self.surfaceImageNames(id: surfaceId, scope: scope)
        let imageFiles = candidates.map { shellURL.appendingPathComponent($0) } + elementImages.map { $0.url }
        let imageKey = surfaceImageCacheKey(files: imageFiles,
            context: ["surface", String(surfaceId), String(scope), String(applyTransparency),
                      String(describing: effectiveTransparencyMode), String(reflecting: elements)])
        if let image = surfaceImageCache.object(forKey: imageKey) { return image }
        // SERIKO/2.0: element 合成で定義されるサーフェスは複数画像を重ねて生成する
        if !elements.isEmpty,
           let composed = compositeSurfaceElements(
               elementImages,
               applyTransparency: applyTransparency,
               transparencyMode: effectiveTransparencyMode
           ) {
            cacheSurfaceImage(composed, key: imageKey)
            Log.debug("[GhostManager] Surface \(surfaceId) composed from \(elements.count) elements")
            return composed
        }
        for name in candidates {
            let url = shellURL.appendingPathComponent(name)
            // @2x/@3x バリアントがあれば高解像度 rep を取り込む（Retina 対応）
            if FileManager.default.fileExists(atPath: url.path), let img = RetinaImageLoader.image(contentsOf: url) {
                guard applyTransparency else {
                    cacheSurfaceImage(img, key: imageKey)
                    Log.debug("[GhostManager] Image loaded without transparency processing: \(name)")
                    return img
                }
                let processed = applySurfaceTransparency(
                    to: img,
                    sourceURL: url,
                    mode: effectiveTransparencyMode
                )
                cacheSurfaceImage(processed, key: imageKey)
                Log.debug("[GhostManager] Image loaded: \(name) transparency=\(effectiveTransparencyMode)")
                return processed
            }
        }
        if elements.isEmpty, let definition = definitions[surfaceId],
           let canvas = Self.animationCanvas(for: definition, scope: scope, shell: shellURL,
                                             definitions: definitions) {
            return canvas
        }
        Log.info("[GhostManager] No surface image found for id=\(surfaceId) scope=\(scope). Tried: \(candidates)")
        return nil
    }

    /// 基底画像のない面では、SERIKO が実際のレイヤーを表示するまで透明な土台を使う。
    /// 参照先の画像ヘッダだけを調べる。アニメーションを再帰的に展開したり、
    /// 無効な bind や後続フレームをあらかじめ描画したりしない。
    private static func animationCanvas(
        for surface: SerikoSurfaceDefinition, scope: Int, shell: URL,
        definitions: [Int: SerikoSurfaceDefinition]
    ) -> NSImage? {
        func dimensions(_ url: URL) -> CGSize? {
            guard FileManager.default.fileExists(atPath: url.path),
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0 else { return nil }
            return CGSize(width: width, height: height)
        }

        func frameSize(_ id: Int) -> CGSize? {
            var size = CGSize.zero
            for element in definitions[id]?.elements ?? [] {
                guard let part = dimensions(surfaceElementURL(element.filename, in: shell)) else { continue }
                size.width = max(size.width, CGFloat(element.x) + part.width)
                size.height = max(size.height, CGFloat(element.y) + part.height)
            }
            if size.width > 0, size.height > 0 { return size }
            for name in surfaceImageNames(id: id, scope: scope) {
                if let size = dimensions(shell.appendingPathComponent(name)) { return size }
            }
            return nil
        }

        var frames: [Int: CGSize] = [:]
        var size = CGSize.zero
        for animation in surface.animations.values {
            for pattern in animation.patterns where pattern.surfaceID >= 0 {
                switch pattern.method {
                case .overlay, .overlayFast, .bind, .replace, .asis, .blend, .interpolate, .add, .auto, .base:
                    break
                default: continue // start, stop 等の引数は画像番号ではない
                }
                let id = pattern.surfaceID
                let frame = frames[id] ?? frameSize(id) ?? .zero
                frames[id] = frame
                guard frame != .zero else { continue }
                let x = pattern.method == .base ? 0 : pattern.x
                let y = pattern.method == .base ? 0 : pattern.y
                size.width = max(size.width, CGFloat(x) + frame.width)
                size.height = max(size.height, CGFloat(y) + frame.height)
            }
        }
        guard size.width > 0, size.height > 0, size.width <= 16_384, size.height <= 16_384,
              size.width * size.height <= 32_000_000 else { return nil }
        return NSImage(size: size, flipped: false) { _ in true }
    }

    private static func surfaceElementURL(_ filename: String, in shellURL: URL) -> URL {
        let path = filename.replacingOccurrences(of: "\\", with: "/")
        let url = shellURL.appendingPathComponent(path)
        guard !path.isEmpty, url.pathExtension.isEmpty else { return url }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            return url
        }
        return url.appendingPathExtension("png")
    }

    static func surfaceImageNames(id: Int, scope: Int) -> [String] {
        let number = String(id)
        // Preserve existing priorities, then check five-digit SERIKO part names.
        let suffixes = [number] + [4, 3, 2, 5].filter { $0 > number.count }.map {
            String(repeating: "0", count: $0 - number.count) + number
        }
        // \s[N] は、どのスコープでもまず番号どおりの surfaceN を表示する（SSP と同じ）。
        // スコープ 1 の surface1N は、番号どおりの画像が無いときだけ試す旧来の補完。
        let exact = suffixes.map { "surface\($0).png" }
        let keroFallback = scope == 1 ? suffixes.map { "surface1\($0).png" } : []
        return exact + keroFallback
    }

    // PNA マスクを適用して透過画像を生成
    func applyPNAMask(baseURL: URL, maskURL: URL) -> NSImage? {
        guard let baseCI = CIImage(contentsOf: baseURL),
              let maskCI = CIImage(contentsOf: maskURL) else { return nil }
        let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: baseCI.extent)
        guard let output = CIFilter(name: "CIBlendWithMask",
                                    parameters: [kCIInputImageKey: baseCI,
                                                 kCIInputBackgroundImageKey: clear,
                                                 kCIInputMaskImageKey: maskCI])?.outputImage else { return nil }
        let ctx = CIContext(options: nil)
        guard let cg = ctx.createCGImage(output, from: baseCI.extent) else { return nil }
        let size = NSSize(width: cg.width, height: cg.height)
        // lockFocus creates an AppKit bitmap representation whose flipped
        // coordinate metadata is not stable when the image is later rendered
        // by SwiftUI. Keep the Image I/O/CIImage orientation by constructing
        // the NSImage directly from the resulting CGImage.
        return NSImage(cgImage: cg, size: size)
    }

    /// PNA/alpha を持たない古いシェル素材向けに、純緑 (0,255,0) 背景を透明化する。
    func applyGreenChromakey(to image: NSImage) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        var changed = false
        for offset in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let red = pixels[offset]
            let green = pixels[offset + 1]
            let blue = pixels[offset + 2]
            if red <= 8 && green >= 248 && blue <= 8 {
                pixels[offset] = 0
                pixels[offset + 1] = 0
                pixels[offset + 2] = 0
                pixels[offset + 3] = 0
                changed = true
            }
        }
        guard changed else { return nil }

        guard let outputContext = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let outputCG = outputContext.makeImage() else {
            return nil
        }

        return NSImage(cgImage: outputCG, size: image.size)
    }

    /// 任意ファイルのサーフェス画像を読み込む（Retina + 同名 PNA マスク対応）。element 合成で使用。
    /// `applyTransparency` を false にすると、asis 用に透過色・PNA・画像アルファを
    /// 変更せず、元画像を返す。asis の合成時にソースアルファは別途無視される。
    func loadSurfaceFile(
        url: URL,
        applyTransparency: Bool = true,
        transparencyMode: SurfaceTransparencyMode? = nil
    ) -> NSImage? {
        let mode = transparencyMode ?? surfaceTransparencyMode
        let key = surfaceImageCacheKey(files: [url], context: ["file", String(applyTransparency), String(describing: mode)])
        if let image = surfaceImageCache.object(forKey: key) { return image }
        guard FileManager.default.fileExists(atPath: url.path),
              let img = RetinaImageLoader.image(contentsOf: url) else { return nil }
        let result = applyTransparency ? applySurfaceTransparency(
            to: img,
            sourceURL: url,
            mode: mode
        ) : img
        cacheSurfaceImage(result, key: key)
        return result
    }

    /// Include dependencies and their revision so shell changes, transparency modes,
    /// PNA/Retina replacements, and edited element definitions never reuse stale pixels.
    private func surfaceImageCacheKey(files: [URL], context: [String]) -> NSString {
        var parts = context
        for file in files {
            let stem = file.deletingPathExtension()
            let dependencies = [file, stem.appendingPathExtension("pna")]
                + ["@2x", "@3x"].map { suffix in
                    stem.deletingLastPathComponent().appendingPathComponent(stem.lastPathComponent + suffix)
                        .appendingPathExtension(file.pathExtension)
                }
            for url in dependencies {
                parts.append(url.standardizedFileURL.path)
                if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) {
                    parts.append(String((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))
                    parts.append(String((attributes[.size] as? NSNumber)?.uint64Value ?? 0))
                } else { parts.append("missing") }
            }
        }
        return parts.joined(separator: "\0") as NSString
    }

    private func cacheSurfaceImage(_ image: NSImage, key: NSString) {
        let bytes = max(1, min(64 * 1024 * 1024, image.size.width * image.size.height * 4))
        surfaceImageCache.setObject(image, forKey: key, cost: Int(bytes))
    }

    /// SERIKO/2.0 element 定義を index 順に重ねて1枚の基底サーフェス画像を合成する。
    private func compositeSurfaceElements(
        _ elements: [(element: SerikoElement, url: URL)],
        applyTransparency: Bool = true,
        transparencyMode: SurfaceTransparencyMode? = nil
    ) -> NSImage? {
        guard !elements.isEmpty else { return nil }
        let effectiveTransparencyMode = transparencyMode ?? surfaceTransparencyMode
        struct Loaded { let img: NSImage; let x: Int; let y: Int; let blendMode: SurfaceBlendMode }
        var loaded: [Loaded] = []
        for (el, url) in elements.sorted(by: { $0.element.index < $1.element.index }) {
            let blendMode: SurfaceBlendMode
            switch el.method {
            case .overlay: blendMode = .normal
            case .overlayFast: blendMode = .overlayFast
            case .interpolate: blendMode = .interpolate
            case .asis: blendMode = .asis
            case .replace: blendMode = .replace
            case .reduce: blendMode = .reduce
            case .blend(let operation, let fast):
                blendMode = .blend(operation, destinationAlphaAware: fast)
            default: blendMode = .normal
            }
            guard let img = loadSurfaceFile(
                url: url,
                applyTransparency: applyTransparency && blendMode != .asis,
                transparencyMode: effectiveTransparencyMode
            ) else {
                Log.info("[GhostManager] element image not found: \(el.filename)")
                continue
            }
            loaded.append(Loaded(img: img, x: el.x, y: el.y, blendMode: blendMode))
        }
        guard !loaded.isEmpty else { return nil }
        let overlays = loaded.enumerated().map { index, item in
            SurfaceOverlay(
                id: "element_\(index)_\(item.x)_\(item.y)",
                image: item.img,
                offset: CGPoint(x: item.x, y: item.y),
                alpha: 1,
                zOrder: index,
                insertionOrder: index,
                blendMode: item.blendMode,
                surfaceID: nil,
                animationID: nil
            )
        }
        return SurfaceBlendRenderer.composite(base: nil, overlays: overlays)
    }

    /// シェルの透過設定を画像ロードへ適用する。
    private func applySurfaceTransparency(
        to image: NSImage,
        sourceURL: URL,
        mode: SurfaceTransparencyMode
    ) -> NSImage {
        let pnaURL = sourceURL.deletingPathExtension().appendingPathExtension("pna")
        if FileManager.default.fileExists(atPath: pnaURL.path),
           let masked = applyPNAMask(baseURL: sourceURL, maskURL: pnaURL) {
            return masked
        }

        switch mode {
        case .full:
            // `full` はPNAが無い画像をキー色透過せず、そのまま不透明画像として扱う。
            return image
        case .useSelfAlpha:
            if imageHasAlphaChannel(image) {
                return image
            }
            // アルファもPNAも無い場合はUKADOCの従来動作（左上キー色）へ戻る。
            return applySurfaceTopLeftPixelChromakey(to: image) ?? image
        case .legacy:
            // アルファなしの旧シェルでは左上色が透明色（非表示用の単色画像も含む）。
            // アルファ付きで純緑を使う既存の素材には従来の処理を維持する。
            let keyed = RetinaImageLoader.applyingLegacyTransparency(to: image)
            return keyed === image ? (applyGreenChromakey(to: image) ?? image) : keyed
        }
    }

    private func imageHasAlphaChannel(_ image: NSImage) -> Bool {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    /// アルファチャンネルを持たない画像の左上ピクセルをキー色として透過する。
    private func applySurfaceTopLeftPixelChromakey(to image: NSImage) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let keyRed = pixels[0]
        let keyGreen = pixels[1]
        let keyBlue = pixels[2]
        var changed = false
        for offset in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            guard pixels[offset] == keyRed,
                  pixels[offset + 1] == keyGreen,
                  pixels[offset + 2] == keyBlue else { continue }
            pixels[offset] = 0
            pixels[offset + 1] = 0
            pixels[offset + 2] = 0
            pixels[offset + 3] = 0
            changed = true
        }
        guard changed,
              let outputContext = CGContext(
                  data: &pixels,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo
              ),
              let outputCG = outputContext.makeImage() else {
            return nil
        }
        return NSImage(cgImage: outputCG, size: image.size)
    }

    // MARK: - Surface Compositing

    /// Keep the owning animation alive. Calling updateSurface here would stop
    /// the sequence at its first base frame and run the frame's own intervals.
    func setAnimationBase(_ frame: CharacterViewModel.BaseFrame?, animationID: Int, scope: Int) {
        guard let vm = characterViewModels[scope] else { return }
        let size = vm.image?.size
        vm.setBaseFrame(frame, for: animationID)
        if let window = characterWindows[scope], let updated = vm.image?.size, size != updated {
            window.setContentSize(updated)
            positionBalloonWindow()
        }
    }
    
    /// Handle surface overlay/compositing - \![anim,add,overlay,ID]
    /// - Parameters:
    ///   - surfaceID: The surface ID to overlay
    ///   - type: The animation pattern type (overlay/base/replace/bind)
    ///   - animationID: Optional owner animation ID for deterministic overlay tracking
    func handleSurfaceOverlay(
        surfaceID: Int,
        type: AnimationPatternType = .overlay,
        animationID: Int? = nil,
        initialOffset: CGPoint? = nil,
        blendMode: SurfaceBlendMode = .normal,
        zOrder overrideZOrder: Int? = nil
    ) {
        Log.debug("[GhostManager] Adding surface overlay: \(surfaceID), type: \(type)")

        guard surfaceID >= 0 else {
            // SERIKO の -1 は待機/消去フレームであり、画像ファイルではない。
            return
        }
        
        // Process based on pattern type
        switch type {
        case .base:
            guard animationID != nil else {
                updateSurface(id: surfaceID)
                return
            }
            
        case .replace:
            // SERIKO replace replaces only the source rectangle. Keep the
            // current base surface and composite the new image below.
            break
            
        case .bind:
            // Bind dressup part as a persistent overlay that can coexist with base surface.
            break
            
        case .overlay:
            // Default overlay behavior - continue to load surface
            break
        }
        
        let scope = currentScope
        let surfaceGeneration = surfaceRequestGenerationByScope[scope]
        // 通常の \s[ID] と同じ surface resolver を使う。これにより、SERIKO の
        // anim/add でも alias、surface element 合成、PNA/クロマキー、ゼロ埋め
        // ファイル名を同じ規則で適用できる。
        let resolvedSurfaceID = resolveNumericSurfaceAlias(surfaceID, scope: scope)
        let effectiveBlendMode: SurfaceBlendMode = type == .replace ? .replace : blendMode
        guard let image = loadImage(
            surfaceId: resolvedSurfaceID,
            scope: scope,
            applyTransparency: effectiveBlendMode != .asis
        ) else {
            Log.info("[GhostManager] Surface image not found for overlay id=\(surfaceID), resolved=\(resolvedSurfaceID), scope=\(scope)")
            return
        }
        
        // Add overlay to current scope's character view model
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let vm = self.characterViewModels[scope],
                  self.surfaceRequestGenerationByScope[scope] == surfaceGeneration else { return }

            // 同じアニメーションの次フレームは前フレームを置き換える。
            // 旧実装は surface ID が変わるたびに append していたため、目元が残留した。
            if let animationID {
                vm.overlays.removeAll { $0.animationID == animationID }
                if type == .base {
                    let frame = CharacterViewModel.BaseFrame(
                        animationID: animationID, surfaceID: resolvedSurfaceID, image: image,
                        collisions: self.animationEngine.baseFrameCollisions(for: resolvedSurfaceID))
                    self.setAnimationBase(frame, animationID: animationID, scope: scope)
                    return
                }
                if vm.baseFrame != nil {
                    self.setAnimationBase(nil, animationID: animationID, scope: scope)
                }
            }
            let layerOrder = animationID.flatMap { id in
                self.parsedSurfaceDefs[vm.currentSurfaceID]?.layerOrder(for: id)
            }
            let insertionOrder = layerOrder ?? ((vm.overlays.map(\.insertionOrder).max() ?? -1) + 1)
            let zOrder: Int = overrideZOrder ?? {
                if layerOrder != nil { return 0 }
                switch type {
                case .base:
                    return 0
                case .overlay, .replace:
                    return 100
                case .bind:
                    return 200
                }
            }()
            let idPrefix = type == .bind ? "dressup_bind_\(resolvedSurfaceID)_" : "surface_\(resolvedSurfaceID)_"
            let animationMarker = animationID.map { "anim_\($0)_" } ?? ""
            
            let overlay = SurfaceOverlay(
                id: "\(idPrefix)\(animationMarker)\(UUID().uuidString)",
            image: image,
            offset: initialOffset ?? CGPoint.zero,
            alpha: 1.0,
            zOrder: zOrder,
            insertionOrder: insertionOrder,
            blendMode: effectiveBlendMode,
            surfaceID: resolvedSurfaceID,
            animationID: animationID
        )
            
            vm.overlays.append(overlay)
            Log.debug("[GhostManager] Added surface overlay \(surfaceID) to scope \(scope)")
        }
    }
    
    /// Get the current shell directory path
    func loadShellPath() -> URL? {
        let shellName = activeShellName.isEmpty ? "master" : activeShellName
        return ghostURL.appendingPathComponent("shell").appendingPathComponent(shellName)
    }

    /// Switch active shell directory and refresh current surfaces.
    @discardableResult
    func switchShell(named shellName: String, raiseEvent: Bool = false,
                     security: ShioriSecurityContext = .local) -> Bool {
        let trimmed = shellName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Log.info("[GhostManager] change,shell ignored: empty shell name")
            return false
        }

        let directory = ghostURL.appendingPathComponent("shell", isDirectory: true)
        // Scripts can use either the directory ID or the display name.
        let candidates = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ))?.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
            $0.resolvingSymlinksInPath().deletingLastPathComponent().path == directory.resolvingSymlinksInPath().path
        }.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) ?? []
        func displayName(_ url: URL) -> String {
            LegacyDescriptor.readDictionary(from: url.appendingPathComponent("descript.txt"))?["name"] ?? url.lastPathComponent
        }
        let selected: URL?
        switch trimmed.lowercased() {
        case "lastinstalled":
            let latest = NarRegistry.shared.lastInstalled("shell")?.path
            selected = candidates.first { UkagakaPackageIdentity.samePath(latest, $0.path) }
        case "random":
            selected = candidates.filter { $0.lastPathComponent != activeShellName }.randomElement()
        default:
            selected = candidates.first(where: { $0.lastPathComponent.caseInsensitiveCompare(trimmed) == .orderedSame })
                ?? candidates.first(where: { displayName($0).caseInsensitiveCompare(trimmed) == .orderedSame })
                ?? candidates.first(where: { UkagakaPackageIdentity.matches(trimmed, directory: $0) })
        }
        guard let shellPath = selected else {
            Log.info("[GhostManager] Shell not found: \(trimmed)")
            return false
        }
        let nextName = displayName(shellPath)
        let previousShell = currentShellDisplayName
        // UKADOC: OnShellChanging / OnShellChanged は [NOTIFY] 表記のない GET イベント。
        // 応答スクリプトを再生する（切替後の OnShellChanged の応答を優先する）。
        var changingScript: String?
        if raiseEvent {
            changingScript = EventBridge.shared.requestScript(
                .OnShellChanging,
                params: EventReferenceTable.params(forEvent: EventID.OnShellChanging.rawValue, refs: [
                    "newShellName": nextName,
                    "prevShellName": previousShell,
                    "newShellPath": shellPath.path + "/"
                ]),
                to: self,
                playResponse: false, security: security
            )
        }
        discardWindowMoves()
        activeShellName = shellPath.lastPathComponent
        reloadSurfaceAliases()
        loadDressupConfiguration()
        applyDesktopAlignmentConfiguration()
        reloadMakotoTranslators()

        let sakuraSurface = ghostConfig?.sakuraDefaultSurface ?? 0
        let keroSurface = ghostConfig?.keroDefaultSurface ?? 10
        let previousScope = currentScope

        currentScope = 0
        updateSurface(id: sakuraSurface)
        currentScope = 1
        updateSurface(id: keroSurface)
        currentScope = previousScope
        sendShellInfoNotify(security: security)
        let changedParams = EventReferenceTable.params(forEvent: EventID.OnShellChanged.rawValue, refs: [
            "shellName": nextName,
            "ghostName": ghostConfig?.name ?? ghostURL.lastPathComponent,
            "shellPath": shellPath.path + "/"
        ])
        // 切替タグを含むスクリプトの再生中に呼ばれるため、応答の再生は現在の処理を抜けてから始める。
        let changedScript = EventBridge.shared.requestScript(.OnShellChanged,
                                                             params: changedParams,
                                                             to: self,
                                                             deferPlayback: true, security: security)
        if changedScript == nil, let changingScript {
            let context = ScriptTranslationContext(eventID: EventID.OnShellChanging.rawValue,
                references: [nextName, previousShell, shellPath.path + "/"],
                securityLevel: security.level, securityOrigin: security.origin)
            DispatchQueue.main.async { [weak self] in
                self?.runScript(changingScript, translationContext: context)
            }
        }
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
        return true
    }
    
    /// Clear all overlays for the current scope
    func clearSurfaceOverlays() {
        persistentSerikoAnimationIDsByScope[currentScope] = nil
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let vm = self.characterViewModels[self.currentScope] else { return }
            vm.overlays.removeAll()
            Log.debug("[GhostManager] Cleared all surface overlays for scope \(self.currentScope)")
        }
    }
    
    /// Clear a specific overlay by ID
    func clearSpecificOverlay(id: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let vm = self.characterViewModels[self.currentScope] else { return }
            vm.overlays.removeAll { $0.id == id }
            Log.debug("[GhostManager] Cleared overlay \(id) for scope \(self.currentScope)")
        }
    }

    /// Offset a specific overlay
    func offsetOverlay(id: String, x: Double, y: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let vm = self.characterViewModels[self.currentScope] else { return }
            let exactMatches = vm.overlays.indices.filter { vm.overlays[$0].id == id }
            let targetIndices = exactMatches.isEmpty
                ? vm.overlays.indices.filter { vm.overlays[$0].id.hasPrefix(id) }
                : exactMatches
            guard !targetIndices.isEmpty else { return }
            for index in targetIndices {
                vm.overlays[index].offset = CGPoint(x: x, y: y)
            }
            Log.debug("[GhostManager] Offset overlay \(id) by (\(x), \(y)) targets=\(targetIndices.count)")
        }
    }

    // MARK: - SERIKO Collision Helpers
    /// 現在のサーフェスのコリジョン領域に、与えられたウィンドウ座標の点が含まれる場合はその領域名を返す。
    /// サーフェス座標系=ウィンドウ座標系として扱う（将来的に拡張時はスケール/オフセットを考慮）。
    func collisionRegionName(at pointInWindow: CGPoint, scope: Int) -> String? {
        guard let surfaceID = characterViewModels[scope]?.currentSurfaceID else { return nil }
        return collisionRegions(for: scope, surfaceID: surfaceID).first { $0.contains(pointInWindow) }?.name
    }

    func collisionRegions(for scope: Int, surfaceID: Int) -> [CollisionRegion] {
        var activeAnimationIDs = activeAnimationIDsByScope[scope] ?? []
        if scope == currentScope {
            // Keep the hit-test in sync with the actual executors even during
            // the short interval before their completion callbacks remove the
            // bookkeeping entry.
            activeAnimationIDs.formUnion(serikoExecutor.activeAnimations.keys)
            activeAnimationIDs.formUnion(animationEngine.activeAnimationIDs)
        }
        // Plain bind animations are displayed as static overlays outside the executors.
        var frameRegions: [CollisionRegion]?
        if let vm = characterViewModels[scope], vm.currentSurfaceID == surfaceID {
            activeAnimationIDs.formUnion(vm.displayedStaticBindAnimations)
            frameRegions = vm.baseFrame?.collisions
        }
        return animationEngine.getCollisions(for: surfaceID, activeAnimationIDs: activeAnimationIDs,
                                             baseFrame: frameRegions)
    }
}
