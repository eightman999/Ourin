import AppKit
import QuartzCore

/// スタンプ（`SerikoStampTemplate` 参照）の実行状態。`GhostManager` 1 体につき 1 つ。
final class SerikoStampState {
    /// スコープ → 合成レイヤー。
    var layers: [Int: SerikoStampLayer] = [:]
    /// サーフェス ID → アニメーション ID → 定義（スタンプでなければ nil を覚える）。
    /// スコープ間で共有する。58 窓が同じサーフェス定義を使っても持つのは 1 組だけ。
    var templates: [Int: [Int: SerikoStampTemplate?]] = [:]
    /// スコープ → 画像のサーフェス ID → 展開済み画素。
    var bitmaps: [Int: [Int: SerikoStampBitmap]] = [:]
    /// `templates` を作った時点のサーフェス定義の世代。
    var definitionGeneration: UInt64 = 0
    var timer: Timer?
}

extension GhostManager {
    /// `\i[ID]` がスタンプ定義なら合成レイヤーで開始する。
    /// - Returns: ここで処理したら true。false の場合は汎用の SERIKO 実行系へ進む。
    func startSerikoStampIfPossible(id: Int) -> Bool {
        let state = serikoStamps
        let scope = currentScope
        if let layer = state.layers[scope] {
            if let slot = layer.slot(for: id) {
                layer.start(slot: slot, now: CACurrentMediaTime())
                if state.timer == nil { startSerikoStampTimer() }
                return true
            }
            if layer.isRejected(id) { return false }
        }
        return registerAndStartSerikoStamp(id: id, scope: scope)
    }

    private func registerAndStartSerikoStamp(id: Int, scope: Int) -> Bool {
        let state = serikoStamps
        guard let vm = characterViewModels[scope], let base = vm.image else { return false }
        let generation = surfaceDefinitionGeneration
        if state.definitionGeneration != generation {
            // surfaces*.txt が読み直された。古い定義から作ったものをすべて捨てる。
            removeAllSerikoStampLayers()
            state.templates.removeAll()
            state.bitmaps.removeAll()
            state.definitionGeneration = generation
        }
        let surfaceID = vm.currentSurfaceID
        let template: SerikoStampTemplate?
        if let cached = state.templates[surfaceID]?[id] {
            template = cached
        } else {
            template = parsedSurfaceDefs[surfaceID]?.animations[id].flatMap(SerikoStampTemplate.make(from:))
            state.templates[surfaceID, default: [:]][id] = .some(template)
        }
        guard let template else { return false }
        let executor = serikoExecutor(for: scope)
        // `\![anim,offset]` で位置をずらした ID と、汎用経路で既に動いている ID は汎用経路のまま扱う。
        guard executor.offset(for: id) == nil, executor.activeAnimations[id] == nil else { return false }

        let layer: SerikoStampLayer
        if let existing = state.layers[scope],
           existing.width == Int(base.size.width.rounded()), existing.height == Int(base.size.height.rounded()) {
            layer = existing
        } else {
            removeSerikoStampLayer(scope: scope)
            guard let created = SerikoStampLayer(size: base.size) else { return false }
            state.layers[scope] = created
            vm.stampLayer = created
            layer = created
        }

        let bitmap: SerikoStampBitmap
        if let cached = state.bitmaps[scope]?[template.surfaceID] {
            bitmap = cached
        } else {
            let resolved = resolveNumericSurfaceAlias(template.surfaceID, scope: scope)
            guard let image = loadImage(surfaceId: resolved, scope: scope),
                  let created = SerikoStampBitmap(image: image) else {
                layer.reject(id)
                return false
            }
            state.bitmaps[scope, default: [:]][template.surfaceID] = created
            bitmap = created
        }
        guard let slot = layer.register(template, bitmap: bitmap) else {
            layer.reject(id)
            return false
        }
        layer.start(slot: slot, now: CACurrentMediaTime())
        if state.timer == nil { startSerikoStampTimer() }
        return true
    }

    private func startSerikoStampTimer() {
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tickSerikoStamps()
        }
        // ドラッグやメニュー追跡の間もスタンプの期限切れを処理する。
        RunLoop.main.add(timer, forMode: .common)
        serikoStamps.timer = timer
    }

    private func tickSerikoStamps() {
        let state = serikoStamps
        let now = CACurrentMediaTime()
        var anyActive = false
        for layer in state.layers.values {
            layer.expire(now: now)
            layer.flush()
            if layer.activeCount > 0 { anyActive = true }
        }
        if !anyActive {
            state.timer?.invalidate()
            state.timer = nil
        }
    }

    /// スクリプトが待ちに入る前に、ここまでのスタンプを画面へ出す。
    func flushSerikoStamps() {
        let state = serikoStamps
        guard state.timer != nil else { return }
        for layer in state.layers.values { layer.flush() }
    }

    /// `\__w[animation,ID]` / `\i[ID,wait]` 用。スタンプが稼働中なら消えるまでの残り秒数。
    func serikoStampRemainingLifetime(id: Int, scope: Int) -> TimeInterval? {
        serikoStamps.layers[scope]?.remainingLifetime(animationID: id, now: CACurrentMediaTime())
    }

    /// `\![anim,clear,ID]`
    func stopSerikoStamp(id: Int, scope: Int) {
        guard let layer = serikoStamps.layers[scope], layer.stop(animationID: id) else { return }
        layer.flush()
    }

    /// `\![anim,stop]`
    func stopAllSerikoStamps(scope: Int) {
        guard let layer = serikoStamps.layers[scope] else { return }
        layer.stopAll()
        layer.flush()
    }

    /// サーフェス切り替え。スタンプ定義はサーフェスに属するので、レイヤーごと捨てる。
    func removeSerikoStampLayer(scope: Int) {
        guard let layer = serikoStamps.layers.removeValue(forKey: scope) else { return }
        layer.stopAll()
        layer.flush()
        if characterViewModels[scope]?.stampLayer === layer {
            characterViewModels[scope]?.stampLayer = nil
        }
    }

    func removeAllSerikoStampLayers() {
        for scope in Array(serikoStamps.layers.keys) {
            removeSerikoStampLayer(scope: scope)
        }
        serikoStamps.timer?.invalidate()
        serikoStamps.timer = nil
    }
}
