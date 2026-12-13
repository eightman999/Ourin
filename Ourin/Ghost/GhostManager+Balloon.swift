import SwiftUI
import AppKit
import CoreImage
import Combine
import UserNotifications


// MARK: - アンカークリックのイベントルーティング

/// アンカークリック時のイベントルーティング。
enum AnchorClickRouting: Equatable {
    /// `\_a[OnID,r0,r1,...]`: 引数は Reference0+ に配置して OnID イベントを直接発火する。
    case directEvent(id: String, references: [String])
    /// `\_a[ID,r2,r3,...]`: クリックされたテキスト（Reference0）・ID（Reference1）・引数（Reference2+）で OnAnchorSelectEx を発火する。
    case anchorSelect(id: String, clickedText: String, selectedReferences: [String])
}

/// UKADOC に基づき、アンカーの ID 先頭 "On" の有無でイベントルーティングを決定する純関数。
func routeAnchorClick(_ anchor: BalloonAnchorRange) -> AnchorClickRouting {
    if anchor.id.hasPrefix("On") {
        return .directEvent(id: anchor.id, references: anchor.references)
    }
    return .anchorSelect(id: anchor.id, clickedText: anchor.text, selectedReferences: anchor.references)
}

/// UKADOC の OnAnchorSelectEx / OnAnchorEnter / OnAnchorHover 共通の参照列を作る。
/// Reference0=表示ラベル、Reference1=ID、Reference2以降=アンカー引数。
func anchorEventParameters(for anchor: BalloonAnchorRange) -> [String: String] {
    var params: [String: String] = [
        "Reference0": anchor.text,
        "Reference1": anchor.id
    ]
    for (index, reference) in anchor.references.enumerated() {
        params["Reference\(index + 2)"] = reference
    }
    return params
}


// MARK: - Balloon Management and Positioning

extension GhostManager {
    // MARK: - Balloon helpers
    /// A bundled font belongs to this balloon or ghost, never to the system font registry.
    func setBalloonFont(_ vm: BalloonViewModel, name: String, directory: URL?) {
        vm.fontName = name
        vm.embeddedFont = nil
        guard let directory, !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              !name.contains("\0"), !name.hasPrefix("."),
              ["ttf", "otf"].contains((name as NSString).pathExtension.lowercased()) else { return }
        let url = directory.appendingPathComponent(name)
        if let font = vm.embeddedFontCache.object(forKey: url as NSURL) {
            vm.embeddedFont = font
            return
        }
        guard let fields = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              fields.isRegularFile == true, fields.isSymbolicLink == false,
              let size = fields.fileSize, (1...16_777_216).contains(size),
              let bytes = try? Data(contentsOf: url), bytes.count == size,
              let provider = CGDataProvider(data: bytes as CFData), let face = CGFont(provider) else { return }
        let font = CTFontCreateWithGraphicsFont(face, 12, nil, nil) as NSFont
        vm.embeddedFontCache.totalCostLimit = 24 * 1024 * 1024
        vm.embeddedFontCache.setObject(font, forKey: url as NSURL, cost: size)
        vm.embeddedFont = font
    }

    func getBalloonVM(for scope: Int) -> BalloonViewModel {
        if let vm = balloonViewModels[scope] { return vm }
        let vm = BalloonViewModel()
        vm.scope = scope
        setBalloonFont(vm, name: balloonConfig?.fontName ?? "", directory: activeBalloonDirectoryURL)
        vm.fontSize = CGFloat(balloonConfig?.fontHeight ?? 12)
        vm.fontColor = balloonConfig?.fontColor ?? .textColor
        // アンカー装飾の既定値をバルーン設定（descript.txt の anchor.pen.color / anchor.font.color）から取る。
        vm.applyBalloonConfigAnchorDefaults(config: balloonConfig)
        // 本文の既定（descript.txt の font.color / font.height）も表示の最初から使う。
        applyBalloonFontDefaults(vm: vm)
        // Initialize balloon ID from character view model
        if let charVM = characterViewModels[scope] {
            vm.balloonID = charVM.currentBalloonID
            if ghostConfig?.balloonSyncScale == true {
                vm.scaleX = charVM.scaleX
                vm.scaleY = charVM.scaleY
            }
        }
        balloonViewModels[scope] = vm

        let view = BalloonView(
            viewModel: vm,
            onClick: { [weak self] in self?.onBalloonClicked(fromScope: scope) },
            onAnchorClick: { [weak self] anchor in self?.onBalloonAnchorClicked(anchor, fromScope: scope) },
            onAnchorHover: { [weak self] anchor, hovering in
                self?.onBalloonAnchorHover(anchor, fromScope: scope, hovering: hovering)
            },
            config: balloonConfig,
            imageLoader: balloonImageLoader
        )
        let hc = NSHostingController(rootView: view)
        let win = GhostInputWindow(ghostContent: hc)
        win.isReleasedWhenClosed = false
        win.isOpaque = false
        win.backgroundColor = NSColor.clear
        win.hasShadow = false
        // Balloon windows: highest level, above everything (ghost + other apps)
        // Use popUpMenu (101) to ensure balloons are always on top
        win.level = NSWindow.Level.popUpMenu

        // Enable dragging the balloon window by its content
        win.isMovableByWindowBackground = true
        win.isMovable = true

        // Start with a reasonable initial size; it will resize based on content
        win.setFrame(.init(x: 450, y: 300, width: 250, height: 100), display: true)
        win.identifier = NSUserInterfaceItemIdentifier("GhostBalloonWindow_\(scope)")
        win.orderOut(nil)
        balloonWindows[scope] = win

        // Observe balloon window movement to save position
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(balloonWindowDidChangeFrame(_:)),
            name: NSWindow.didMoveNotification,
            object: win
        )
        // NSHostingController は SwiftUI の内容に合わせて窓を（原点固定で）伸縮させる。
        // 配置後に大きさが変わると左置きバルーンがキャラへ食い込むため、伸縮のたびに置き直す。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(balloonWindowDidResize(_:)),
            name: NSWindow.didResizeNotification,
            object: win
        )

        // show/hide per visible balloon state and resize window to fit content.
        // 本文が空でも balloonmarker / balloonnum / onlinemode は表示対象になるため、
        // text publisher だけを監視すると強制オンラインマーカーがウィンドウへ出ない。
        // 連続入力中にも、フレームごとに最新の @Published 状態を反映する。
        balloonTextCancellables[scope] = vm.objectWillChange
            .throttle(for: .milliseconds(16), scheduler: RunLoop.main, latest: true)
            .sink { [weak self, weak win, weak hc] _ in
                guard let self = self, let win = win, let hc = hc else { return }
                let hasBalloonNumber = vm.balloonNumberVisible
                    && (!vm.balloonNumberFileName.isEmpty
                        || !vm.balloonNumberCurrent.isEmpty
                        || !vm.balloonNumberMaximum.isEmpty)
                let hasOnlineMarker = vm.onlineModeActive
                    && self.balloonImageLoader?.loadOnlineMarker(
                        index: vm.onlineMarkerIndex,
                        filenamePrefix: self.balloonConfig?.onlineMarkerFilename ?? "online"
                    ) != nil
                let hasVisibleContent = !vm.text.isEmpty
                    || !vm.balloonImages.isEmpty
                    || !vm.balloonMarkerText.isEmpty
                    || hasBalloonNumber
                    || hasOnlineMarker
                if !hasVisibleContent {
                    if win.isVisible {
                        win.orderOut(nil)
                    }
                } else {
                    let wasVisible = win.isVisible

                    // Resize window to fit content
                    let fittingSize = hc.view.fittingSize
                    // 通常倍率では従来の上限を維持する。同期倍率が 100% を超える場合は
                    // 変換後のコンテンツをクリップしないよう、拡大後のサイズをそのまま採用する。
                    let scaledBeyondDefault = abs(vm.scaleX) > 1.0 || abs(vm.scaleY) > 1.0
                    let width = scaledBeyondDefault ? fittingSize.width : min(fittingSize.width, 400)
                    let height = scaledBeyondDefault ? fittingSize.height : min(fittingSize.height, 600)
                    let newSize = CGSize(width: max(250, width), height: max(50, height))

                    // Only update if size changed significantly (avoid micro-adjustments)
                    let currentSize = win.frame.size
                    if abs(currentSize.width - newSize.width) > 5 || abs(currentSize.height - newSize.height) > 5 {
                        var frame = win.frame
                        frame.size = newSize
                        win.setFrame(frame, display: false, animate: false)
                        self.positionBalloonWindow()
                    }

                    // Only call orderFront if not already visible
                    if !wasVisible {
                        win.orderFront(nil)
                    }
                }
            }
        positionBalloonWindow()
        return vm
    }

    func appendText(_ s: String) {
        // Always use current scope only - no parallel display for character dialogue
        // if syncEnabled {
        //     let targets = syncScopes.isEmpty ? [0,1] : Array(syncScopes)
        //     for sc in targets { getBalloonVM(for: sc).text += s }
        // } else {
            let vm = getBalloonVM(for: currentScope)
            // 途中に含まれる改行も lineAdvances と同期させる（`\n` タグ経由でない改行は送り倍率 1.0）。
            let parts = s.split(separator: "\n", omittingEmptySubsequences: false)
            for (index, part) in parts.enumerated() {
                if index > 0 { vm.appendNewline(advance: 1.0) }
                if !part.isEmpty { vm.text += String(part) }
            }
            scheduleBalloonTimeout(for: currentScope)
            noteTalkShownForSurfaceRestore()
            let characterCount = s.reduce(into: 0) { count, character in
                if character != "\n" { count += 1 }
            }
            triggerSerikoTalkAnimationIfEnabled(characterCount: characterCount)
        // }
    }

    /// `\n[half]` / `\n[パーセント]` / 通常 `\n` の改行を、垂直送り倍率つきで表示する。
    func appendNewline(advance: CGFloat) {
        let vm = getBalloonVM(for: currentScope)
        vm.appendNewline(advance: advance)
        scheduleBalloonTimeout(for: currentScope)
        noteTalkShownForSurfaceRestore()
        // 改行は表示位置を進めるイベントであり、talk,N の文字数には含めない。
        // 引数 0 でも talk（パラメータなし）のイベント通知は従来どおり維持する。
        triggerSerikoTalkAnimationIfEnabled(characterCount: 0)
    }

    /// 指定ウィンドウがこのゴーストのキャラクター／バルーンウィンドウかを返す。
    /// InputMonitor のダブルクリックを複数ゴーストへ誤配送しないために使う。
    func ownsInputWindow(_ window: NSWindow) -> Bool {
        characterWindows.values.contains { $0 === window } ||
            balloonWindows.values.contains { $0 === window }
    }

    /// バルーンは SwiftUI のクリックコールバックがダブルクリック判定を担う。
    /// InputMonitor 側では通常のマウスイベントだけを抑止し、同じクリックを
    /// `OnVanishButtonHold` と `OnBalloonBreak` の両方へ流さないようにする。
    func isBalloonInputWindow(_ window: NSWindow) -> Bool {
        balloonWindows.values.contains { $0 === window }
    }

    /// 消滅演出中のバルーン入力を InputMonitor で消費するか返す。
    func consumesVanishBalloonInputClick(button: String?) -> Bool {
        guard vanishSelectedCompletion != nil else { return false }
        return button == nil || button == "0"
    }

    /// ウィンドウ識別子からスコープを解決する。マウスイベントの
    /// Reference3 はキャラクターウィンドウでは取得できるが、バルーン側では
    /// 既定値になるため、発生元ウィンドウを正とする。
    func inputScope(for window: NSWindow, fallback: Int) -> Int {
        guard let identifier = window.identifier?.rawValue,
              let suffix = identifier.split(separator: "_").last,
              let scope = Int(suffix) else {
            return fallback
        }
        return scope
    }

    /// 消滅演出中のクリックを消費する。1回目は通常のマウスイベントを
    /// 発火させずに待ち、2回目で OnVanishButtonHold を発火する。
    @discardableResult
    func handleVanishInputClick(scope: Int, button: String?, clickStreak: Int) -> Bool {
        guard vanishSelectedCompletion != nil else { return false }
        // Reference5=0 は左ボタン。右クリックメニュー等は消滅演出の
        // キャンセル操作として奪わない。
        guard button == nil || button == "0" else { return false }
        if clickStreak >= 2 {
            _ = handleVanishButtonHold(scope: scope)
        }
        return true
    }

    /// OnVanishSelected の再生中にバルーンがクリックされた場合のフォールバック。
    /// 入力監視が無効なテスト／埋め込み表示でも同じダブルクリック意味論を保つ。
    func handleVanishBalloonClick(scope: Int) {
        guard vanishSelectedCompletion != nil else { return }
        let now = Date()
        if let previous = vanishLastClickAt,
           let previousScope = vanishLastClickScope,
           previousScope == scope,
           now.timeIntervalSince(previous) <= 0.35 {
            _ = handleVanishButtonHold(scope: scope)
        } else {
            vanishLastClickAt = now
            vanishLastClickScope = scope
        }
    }

    /// 消滅演出を中断し、OnVanishButtonHold を GET で発火する。
    @discardableResult
    func handleVanishButtonHold(scope: Int) -> Bool {
        guard let sourceScript = vanishSelectedSourceScript,
              vanishSelectedCompletion != nil else { return false }

        let displayScript = vanishSelectedDisplayScript ?? sourceScript
        let displayedText = getBalloonVM(for: scope).text
        let breakPosition = Self.vanishBreakPosition(
            in: displayScript,
            displayedText: displayedText,
            scope: scope
        )
        let refs = EventReferenceTable.params(
            forEvent: EventID.OnVanishButtonHold.rawValue,
            refs: [
                "displayedScript": sourceScript,
                "scope": String(scope),
                "breakPosition": String(breakPosition)
            ]
        )

        // 先に完了コールバックを破棄してから GET を送る。応答スクリプトが
        // 即時再生されても、消滅処理を再開しないようにする。
        vanishSelectedSourceScript = nil
        vanishSelectedDisplayScript = nil
        vanishSelectedCompletion = nil
        vanishLastClickAt = nil
        vanishLastClickScope = nil
        pendingClick = nil
        pendingChoices.removeAll()
        choiceHasCancelOption = false
        choiceTimeout = nil
        choiceTimeoutDisabled = false
        timeCriticalActive = false
        cancelPlaybackForBalloonBreak()
        getBalloonVM(for: scope).resetBalloonContent()

        return EventBridge.shared.request(
            .OnVanishButtonHold,
            params: refs,
            to: self
        )
    }

    /// OnVanishButtonHold Reference2 のため、表示済み本文を SakuraScript の
    /// 元文字列上の位置へ戻す。制御タグを読み飛ばすだけでなく、\n／\_u／\_m
    /// など表示文字を生成するタグも追跡するため、単純な表示文字数ではない。
    static func vanishBreakPosition(in sourceScript: String, displayedText: String, scope: Int) -> Int {
        guard !displayedText.isEmpty else { return 0 }

        let chars = Array(sourceScript)
        var index = 0
        var sourceOffset = 0
        var activeScope = 0
        var visibleByScope: [Int: String] = [:]
        var bestMatch = 0

        func appendVisible(_ value: String) -> Bool {
            guard !value.isEmpty else { return false }
            visibleByScope[activeScope, default: ""].append(value)
            guard activeScope == scope,
                  displayedText.hasPrefix(visibleByScope[activeScope] ?? "") else {
                return false
            }
            bestMatch = sourceOffset
            return visibleByScope[activeScope] == displayedText
        }

        func bracketEnd(from start: Int) -> Int {
            var cursor = start
            while cursor < chars.count {
                if chars[cursor] == "\\", cursor + 1 < chars.count {
                    cursor += 2
                    continue
                }
                if chars[cursor] == "]" { return cursor }
                cursor += 1
            }
            return chars.count
        }

        func scalarText(_ value: String) -> String? {
            var raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
            var radix = 10
            if raw.lowercased().hasPrefix("0x") {
                raw.removeFirst(2)
                radix = 16
            } else if raw.lowercased().hasPrefix("#x") {
                raw.removeFirst(2)
                radix = 16
            } else if raw.hasPrefix("#") {
                raw.removeFirst()
            }
            guard let number = UInt32(raw, radix: radix),
                  let scalar = UnicodeScalar(number) else { return nil }
            return String(scalar)
        }

        while index < chars.count {
            guard chars[index] == "\\" else {
                let value = String(chars[index])
                index += 1
                sourceOffset += 1
                if appendVisible(value) { return sourceOffset }
                continue
            }

            guard index + 1 < chars.count else {
                index += 1
                sourceOffset += 1
                continue
            }

            let commandStart = index
            let next = chars[index + 1]
            if next == "\\" || next == "%" {
                index += 2
                sourceOffset += 2
                if appendVisible(String(next)) { return sourceOffset }
                continue
            }

            var nameEnd = index + 2
            if next == "_" {
                while nameEnd < chars.count, chars[nameEnd] == "_" {
                    nameEnd += 1
                }
                if nameEnd < chars.count { nameEnd += 1 }
            }
            let commandName = String(chars[(index + 1)..<nameEnd]).lowercased()
            var argument: String?
            var commandEnd = nameEnd
            if commandEnd < chars.count, chars[commandEnd] == "[" {
                let closing = bracketEnd(from: commandEnd + 1)
                argument = String(chars[(commandEnd + 1)..<min(closing, chars.count)])
                commandEnd = min(closing + (closing < chars.count ? 1 : 0), chars.count)
            }

            index = commandEnd
            sourceOffset += commandEnd - commandStart

            if let scopeID = Int(commandName), (0...9).contains(scopeID) {
                activeScope = scopeID
            } else if commandName == "p", let scopeID = Int(argument ?? "") {
                activeScope = scopeID
            } else if commandName == "n" {
                if appendVisible("\n") { return sourceOffset }
            } else if commandName == "_u" || commandName == "_m" {
                if let value = scalarText(argument ?? ""), appendVisible(value) {
                    return sourceOffset
                }
            } else if commandName == "&",
                      let value = resolveEntityReference(argument ?? ""),
                      appendVisible(value) {
                return sourceOffset
            }
        }

        // 解析不能表示する拡張タグが含まれる場合でも、最後に確認できた
        // 正確な位置を優先し、本文全体まで一致しなかった場合だけ終端を返す。
        return bestMatch > 0 ? bestMatch : chars.count
    }

    func onBalloonClicked(fromScope: Int) {
        if vanishSelectedCompletion != nil {
            handleVanishBalloonClick(scope: fromScope)
            return
        }
        guard !noUserBreakModeActive else {
            Log.debug("[GhostManager] Balloon click ignored: nouserbreakmode active")
            return
        }

        if let noclear = pendingClick {
            pendingClick = nil
            if !noclear {
                // 通常の \x 待機は再生の正常終了。OnBalloonClose のみをGET配送する。
                let vm = getBalloonVM(for: fromScope)
                let displayedScript = vm.text
                cancelBalloonTimeout(for: fromScope)
                vm.resetBalloonContent()
                _ = EventBridge.shared.request(
                    .OnBalloonClose,
                    refs: ["displayedScript": displayedScript],
                    to: self
                )
            }
            processNextUnit()
            return
        }

        // 再生中のクリックはユーザー中断。このケースでも「\x待機」と同じく
        // 現在の表示を閉じて、OnBalloonBreak の応答スクリプトを再生できるようにする。
        guard isPlaying else { return }
        let vm = getBalloonVM(for: fromScope)
        let displayedScript = vm.text
        cancelBalloonTimeout(for: fromScope)
        cancelPlaybackForBalloonBreak()
        pendingChoices.removeAll()
        choiceHasCancelOption = false
        choiceTimeout = nil
        choiceTimeoutDisabled = false
        timeCriticalActive = false
        pendingClick = nil
        vm.resetBalloonContent()
        _ = EventBridge.shared.request(
            .OnBalloonBreak,
            refs: [
                "displayedScript": displayedScript,
                "scope": String(fromScope),
                "breakPosition": String(displayedScript.count)
            ],
            to: self
        )
        scheduleSurfaceRestoreIfTalkEnded()
    }

    /// `\_a` 範囲アンカーがクリックされたときの処理。
    func onBalloonAnchorClicked(_ anchor: BalloonAnchorRange, fromScope: Int) {
        if noUserBreakModeActive {
            Log.debug("[GhostManager] Anchor click ignored: nouserbreakmode active")
            return
        }
        if let choiceIndex = anchor.choiceIndex {
            selectInlineChoice(index: choiceIndex)
            return
        }
        let pluginOrigin = anchor.pluginOrigin

        let vm = getBalloonVM(for: fromScope)
        vm.anchorActive = false
        // クリックされたアンカーを訪問済みとして記録し、以後 `anchorvisited*` 装飾で描画する。
        vm.markAnchorVisited(id: anchor.id, range: anchor.range)

        switch routeAnchorClick(anchor) {
        case .directEvent(let id, let references):
            var params: [String: String] = [:]
            for (index, ref) in references.enumerated() {
                params["Reference\(index)"] = ref
            }
            _ = EventBridge.shared.requestCustom(id, params: params, to: self)
            if pluginOrigin {
                forwardEventToPlugins(id: id, references: references, originPluginID: anchor.originPluginID)
            }
        case .anchorSelect(let id, let clickedText, let selectedReferences):
            // UKADOC: OnAnchorSelectEx は Reference0=クリックされたテキスト, Reference1=ID, Reference2+=引数。
            let selected = BalloonAnchorRange(
                id: id,
                references: selectedReferences,
                text: clickedText,
                range: anchor.range,
                pluginOrigin: anchor.pluginOrigin,
                originPluginID: anchor.originPluginID,
                visited: anchor.visited
            )
            let handledByEx = EventBridge.shared.requestCustom(
                "OnAnchorSelectEx",
                params: anchorEventParameters(for: selected),
                to: self
            )
            // UKADOC: OnAnchorSelect は Ex が空応答のときだけ発火する。
            if !handledByEx {
                _ = EventBridge.shared.requestCustom(
                    "OnAnchorSelect",
                    params: EventReferenceTable.params(forEvent: "OnAnchorSelect", refs: ["anchorID": id]),
                    to: self
                )
            }
            if pluginOrigin {
                forwardEventToPlugins(id: "OnAnchorSelectEx", references: [clickedText, id] + selectedReferences,
                                      originPluginID: anchor.originPluginID)
                if !handledByEx {
                    forwardEventToPlugins(id: "OnAnchorSelect", references: [id], originPluginID: anchor.originPluginID)
                }
            }
        }
    }

    /// リンク・選択肢の消去時にも古い Hover が届かないようにする。
    func cancelBalloonHover(scope: Int) {
        localEventTimers.removeValue(forKey: "anchor-hover-\(scope)")?.invalidate()
        hoveredAnchorsByScope.removeValue(forKey: scope)
    }

    /// \q と \__q も本文上のアンカーとして描画するが、\_a とはイベントも
    /// 参照列も異なる。ID と追加引数は、その選択肢の登録時の値を使う。
    func onBalloonAnchorHover(_ anchor: BalloonAnchorRange, fromScope scope: Int, hovering: Bool) {
        guard !didShutdown else { return }
        let previous = hoveredAnchorsByScope[scope]
        let same = previous?.range == anchor.range && previous?.id == anchor.id
            && previous?.choiceIndex == anchor.choiceIndex && previous?.references == anchor.references
            && previous?.text == anchor.text
        guard hovering != same else { return }
        if let previous {
            cancelBalloonHover(scope: scope)
            // UKADOC: 離れた項目に対する Enter は Reference なしで送る。
            let event = previous.choiceIndex == nil ? "OnAnchorEnter" : "OnChoiceEnter"
            _ = EventBridge.shared.requestCustom(event, params: [:], to: self)
        }
        guard hovering, !didShutdown else { return }

        let params: [String: String]
        let prefix: String
        if let index = anchor.choiceIndex {
            guard pendingChoices.indices.contains(index), inlineChoiceIndices.contains(index),
                  balloonViewModels[scope]?.anchors.contains(anchor) == true else { return }
            let refs = choiceEventReferences(for: pendingChoices[index])
            params = Dictionary(uniqueKeysWithValues: refs.enumerated().map { ("Reference\($0.offset)", $0.element) })
            prefix = "OnChoice"
        } else {
            params = anchorEventParameters(for: anchor)
            prefix = "OnAnchor"
        }
        hoveredAnchorsByScope[scope] = anchor
        _ = EventBridge.shared.requestCustom(prefix + "Enter", params: params, to: self)
        // Enter itself may have replaced the script and its choices.
        guard hoveredAnchorsByScope[scope] == anchor, !didShutdown else { return }
        let timerKey = "anchor-hover-\(scope)"
        localEventTimers[timerKey] = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] timer in
            guard let self, self.localEventTimers[timerKey] === timer else { return }
            self.localEventTimers.removeValue(forKey: timerKey)
            guard !self.didShutdown, self.hoveredAnchorsByScope[scope] == anchor else { return }
            _ = EventBridge.shared.requestCustom(prefix + "Hover", params: params, to: self)
        }
    }

    private func scheduleBalloonTimeout(for scope: Int) {
        cancelBalloonTimeout(for: scope)
        localEventTimers.removeValue(forKey: "surface-restore")?.invalidate()
        pendingBalloonTimeouts[scope] = balloonViewModels[scope]?.balloonTimeout
        if !hasPendingScriptPlayback { finishTalkTiming() }
    }

    func cancelTalkTimers() {
        pendingBalloonTimeouts.removeAll(keepingCapacity: true)
        for key in localEventTimers.keys where key == "surface-restore" || key.hasPrefix("balloon-timeout-") {
            localEventTimers.removeValue(forKey: key)?.invalidate()
        }
    }

    /// UKADOC OnSurfaceRestore: once per talk, 15 seconds after the talk
    /// timeout. Changing a pose (including a restore response) is not a talk.
    func finishTalkTiming() {
        guard !pendingBalloonTimeouts.isEmpty else { return }
        let settings = pendingBalloonTimeouts
        pendingBalloonTimeouts.removeAll(keepingCapacity: true)
        // Choices have their own timeout and must remain clickable.
        guard !didShutdown, !terminateAfterPlayback, closeSequenceCompletion == nil,
              pendingChoices.isEmpty, pendingClick == nil, vanishSelectedCompletion == nil else { return }
        var lastTimeout: TimeInterval = 0
        for (scope, duration) in settings where duration.isFinite && duration > 0 {
            guard balloonViewModels[scope]?.text.isEmpty == false else { continue }
            startBalloonTimeout(for: scope, duration: duration)
            lastTimeout = max(lastTimeout, duration)
        }
        let key = "surface-restore"
        localEventTimers.removeValue(forKey: key)?.invalidate()
        localEventTimers[key] = Timer.scheduledTimer(withTimeInterval: lastTimeout + 15, repeats: false) { [weak self] timer in
            guard let self, self.localEventTimers[key] === timer else { return }
            self.localEventTimers.removeValue(forKey: key)
            guard !self.didShutdown, !self.hasPendingScriptPlayback, self.pendingChoices.isEmpty else { return }
            EventBridge.shared.request(.OnSurfaceRestore, refs: [
                "sakuraSurface": String(self.characterViewModels[0]?.currentSurfaceID ?? 0),
                "keroSurface": String(self.characterViewModels[1]?.currentSurfaceID ?? 0)
            ], to: self)
        }
    }

    private func startBalloonTimeout(for scope: Int, duration: TimeInterval) {
        let key = "balloon-timeout-\(scope)"
        let timer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] timer in
            guard let self, self.localEventTimers[key] === timer else { return }
            self.localEventTimers.removeValue(forKey: key)
            guard !self.didShutdown, let balloonVM = self.balloonViewModels[scope], !balloonVM.text.isEmpty else { return }
            let displayedScript = balloonVM.text
            balloonVM.resetBalloonContent()
            // UKADOC: OnBalloonTimeout R0=タイムアウト時に表示されていたスクリプト、R1=残り時間。
            // タイマーの発火時点では残り時間は 0 とする。
            // OnBalloonTimeout はタイムアウトの応答だけを返すGETイベント。
            // タイムアウトはユーザーの「閉じる」操作ではないため、OnBalloonClose は発火しない。
            _ = EventBridge.shared.request(
                .OnBalloonTimeout,
                refs: [
                    "displayedScript": displayedScript,
                    "remainingTime": "0"
                ],
                to: self
            )
            self.localEventTimers.removeValue(forKey: key)
            // 喋りタイムアウトでバルーンが閉じた時点から OnSurfaceRestore までの時間を数える。
            self.scheduleSurfaceRestoreIfTalkEnded()
        }
        localEventTimers[key] = timer
    }

    private func cancelBalloonTimeout(for scope: Int) {
        pendingBalloonTimeouts[scope] = nil
        let key = "balloon-timeout-\(scope)"
        localEventTimers[key]?.invalidate()
        localEventTimers.removeValue(forKey: key)
    }

    /// 喋りタイムアウトで閉じる予定のまま、トークを表示しているバルーンがあるか。
    func hasTalkBalloonAwaitingTimeout() -> Bool {
        balloonViewModels.contains { scope, vm in
            (!vm.text.isEmpty || !vm.balloonImages.isEmpty)
                && localEventTimers["balloon-timeout-\(scope)"] != nil
        }
    }
    // MARK: - Balloon Positioning

    @objc func characterWindowDidChangeFrame(_ notification: Notification) {
        positionBalloonWindow()

        // Save window positions when moved
        if let window = notification.object as? NSWindow,
           let identifier = window.identifier?.rawValue,
           identifier.hasPrefix("GhostCharacterWindow_") {
            let scopeStr = identifier.replacingOccurrences(of: "GhostCharacterWindow_", with: "")
            if let scope = Int(scopeStr) {
                let frame = window.frame
                if osuwariTracker?.ownsPosition(of: scope) == true {
                    updateDisplayHandover(for: window, scope: scope)
                    return
                }
                // 既定配置の外から左右に動かされたら（ドラッグ・\![move] 等）以後は並べ直さない。
                if !isApplyingDefaultLayout,
                   let placedX = defaultLayoutLeftEdges[scope],
                   abs(frame.minX - placedX) >= 1 {
                    defaultLayoutLeftEdges.removeValue(forKey: scope)
                }
                rememberCharacterPosition(x: Int(frame.origin.x), y: Int(frame.origin.y), scope: scope)
                Log.debug("[GhostManager] Saved scope \(scope) position: (\(Int(frame.origin.x)), \(Int(frame.origin.y)))")
                updateDisplayHandover(for: window, scope: scope)
            }
        }
    }

    @objc func balloonWindowDidChangeFrame(_ notification: Notification) {
        // Save balloon window positions when moved by user
        guard !isResettingBalloonPositions, !isAutoPositioningBalloons else { return }
        if let window = notification.object as? NSWindow,
           let identifier = window.identifier?.rawValue,
           identifier.hasPrefix("GhostBalloonWindow_") {
            let scopeStr = identifier.replacingOccurrences(of: "GhostBalloonWindow_", with: "")
            if let scope = Int(scopeStr) {
                let frame = window.frame
                resourceManager.setBalloonLeft(scope: scope, value: Int(frame.origin.x))
                resourceManager.setBalloonTop(scope: scope, value: Int(frame.origin.y))
                Log.debug("[GhostManager] Saved balloon \(scope) position: (\(Int(frame.origin.x)), \(Int(frame.origin.y)))")
            }
        }
    }

    /// シェル descript のスコープ別バルーン設定（scope0=sakura, 1=kero, n=charN）。
    func shellBalloonSetting(scope: Int, key: String) -> String? {
        let prefix = scope == 0 ? "sakura" : scope == 1 ? "kero" : "char\(scope)"
        let wanted = "\(prefix).balloon.\(key)".lowercased()
        return shellBalloonSettings.first { $0.key.lowercased() == wanted }?.value
            .trimmingCharacters(in: .whitespaces)
    }

    /// UKADOC（descript_shell）のバルーン既定位置。
    /// - 左右: alignment が left/right ならその側、none（自動）ならシェルが画面左半分にあれば右、そうでなければ左。
    ///   自動のときだけ、はみ出す側からもう一方へ回す。
    /// - 左右に置く時はバルーン上端をシェル上端に揃え、横に接する位置が 0。
    ///   offsetx は正でシェル側へ寄る（左置きは右へ、右置きは左へ）、offsety は正で下へ。
    ///   左右別の offsetxl/yl・offsetxr/yr があれば優先し、無ければ offsetx/offsety。
    static func shellBalloonOrigin(character c: CGRect, balloonSize s: CGSize, screen: CGRect?, alignment: String?, offset: (String) -> CGFloat?) -> CGPoint {
        let mode = (alignment ?? "none").lowercased()
        func origin(onRight: Bool) -> CGPoint {
            let ox = offset(onRight ? "offsetxr" : "offsetxl") ?? offset("offsetx") ?? 0
            let oy = offset(onRight ? "offsetyr" : "offsetyl") ?? offset("offsety") ?? 0
            let x = onRight ? c.maxX - ox : c.minX - s.width + ox
            // 下向き正の offsety を Cocoa（上向き正）へ
            let y = c.maxY - oy - s.height
            return CGPoint(x: x, y: y)
        }
        switch mode {
        case "left": return origin(onRight: false)
        case "right": return origin(onRight: true)
        default:
            let preferRight = screen.map { c.midX < $0.midX } ?? false
            let first = origin(onRight: preferRight)
            guard let screen else { return first }
            let overflows = preferRight ? first.x + s.width > screen.maxX : first.x < screen.minX
            return overflows ? origin(onRight: !preferRight) : first
        }
    }

    @objc func balloonWindowDidResize(_ notification: Notification) {
        // 伸縮の通知中に窓を動かすと NSHostingView のレイアウトと競合して中身がずれるため、
        // 伸縮が終わった次の run loop で置き直す。
        DispatchQueue.main.async { [weak self] in
            self?.positionBalloonWindow()
        }
    }

    func positionBalloonWindow() {
        let margin: CGFloat = 8

        // Position each balloon next to its corresponding character window
        for (scope, balloonWin) in balloonWindows {
            guard let charWin = characterWindows[scope] else { continue }
            let cFrame = charWin.frame

            var f = balloonWin.frame

            // Priority 1: User saved position (highest priority)
            if let savedX = resourceManager.getBalloonLeft(scope: scope),
               let savedY = resourceManager.getBalloonTop(scope: scope) {
                f.origin.x = CGFloat(savedX)
                f.origin.y = CGFloat(savedY)
                Log.debug("[GhostManager] Using saved balloon position for scope \(scope): (\(savedX), \(savedY))")
            }
            // Priority 2: YAYA script position (from SakuraScript \![set,balloondistance,...])
            // This is handled by SakuraScriptEngine commands
            // Priority 3: Default position relative to character (lowest priority)
            else {
                // UKADOC: シェルの balloon.alignment（\![set,balloonalign] が優先）で左右を決め、
                // 上端をシェル上端に揃えて offsetx/offsety（左右別 l/r）を適用する。
                let alignment: String?
                switch balloonViewModels[scope]?.balloonAlignment {
                case .left?: alignment = "left"
                case .right?: alignment = "right"
                default: alignment = shellBalloonSetting(scope: scope, key: "alignment")
                }
                f.origin = Self.shellBalloonOrigin(
                    character: cFrame,
                    balloonSize: f.size,
                    screen: charWin.screen?.visibleFrame,
                    alignment: alignment,
                    offset: { key in self.shellBalloonSetting(scope: scope, key: key).flatMap(Double.init).map { CGFloat($0) } }
                )
            }

            // Keep balloon within screen bounds
            if let screen = charWin.screen?.visibleFrame {
                if f.maxX > screen.maxX { f.origin.x = screen.maxX - f.width - margin }
                if f.minX < screen.minX { f.origin.x = screen.minX + margin }
                if f.maxY > screen.maxY { f.origin.y = screen.maxY - f.height - margin }
                if f.minY < screen.minY { f.origin.y = screen.minY + margin }
            }
            // 自動配置の移動は保存しない（保存するとシェル既定位置が以後使われなくなる）。
            // didMove は次の run loop で届くことがあるため、解除も非同期にする。
            isAutoPositioningBalloons = true
            balloonWin.setFrameOrigin(f.origin)
            DispatchQueue.main.async { [weak self] in
                self?.isAutoPositioningBalloons = false
            }
        }
    }

    /// `\![execute,resetballoonpos]` — 各バルーンの保存位置を消し、初期位置へ戻す。
    func resetBalloonPositions() {
        let reset = { [weak self] in
            guard let self else { return }
            self.isResettingBalloonPositions = true
            self.resourceManager.resetBalloonPositions()
            self.positionBalloonWindow()
            // NSWindow.didMoveNotification が次の run loop で届く場合も、
            // その移動をユーザー操作として永続化しない。
            DispatchQueue.main.async { [weak self] in
                self?.isResettingBalloonPositions = false
            }
            Log.info("[GhostManager] All balloon positions reset")
        }

        if Thread.isMainThread {
            reset()
        } else {
            DispatchQueue.main.async(execute: reset)
        }
    }

    // MARK: - Balloon Image Display
    
    /// Handle balloon image display - \_b[filepath,x,y,...] or \_b[filepath,inline,...]
    func handleBalloonImage(args: [String], insideGhost: Bool = false) {
        guard !args.isEmpty else {
            Log.info("[GhostManager] Invalid balloon image command: no filepath")
            return
        }
        
        var filepath = args[0]
        if insideGhost {
            let root = ghostURL.resolvingSymlinksInPath().standardizedFileURL
            let relative = filepath.replacingOccurrences(of: "\\", with: "/")
            let path = root.appendingPathComponent("ghost/master").appendingPathComponent(relative)
                .resolvingSymlinksInPath().standardizedFileURL
            guard path.path.hasPrefix(root.path + "/") else { return }
            filepath = path.path
        }
        
        // Parse options
        var isInline = false
        var x: CGFloat = 0
        var y: CGFloat = 0
        var isOpaque = false
        var useSelfAlpha = false
        var clipping: CGRect? = nil
        var isForeground = false
        var isFixed = false

        // Check for inline mode
        if args.count >= 2 && args[1].lowercased() == "inline" {
            isInline = true
            // Parse options after "inline"
            let options = Array(args.dropFirst(2))
            for option in options {
                parseBalloonImageOption(option, &isOpaque, &useSelfAlpha, &clipping, &isForeground, &isFixed)
            }
        } else if args.count >= 3 {
            // Positioned mode: filepath,x,y[,options...]
            if let xPos = Int(args[1]), let yPos = Int(args[2]) {
                x = CGFloat(xPos)
                y = CGFloat(yPos)
                // Parse options after x,y
                let options = Array(args.dropFirst(3))
                for option in options {
                    parseBalloonImageOption(option, &isOpaque, &useSelfAlpha, &clipping, &isForeground, &isFixed)
                }
            } else {
                Log.info("[GhostManager] Invalid balloon image coordinates: \(args[1]), \(args[2])")
                return
            }
        }

        // Load image
        let image = loadBalloonImage(filepath: filepath, isOpaque: isOpaque, useSelfAlpha: useSelfAlpha)

        // 挿入位置を再生キュー上の現在スコープと文字位置に記録する。
        let vm = getBalloonVM(for: currentScope)
        let inlineTextOffset = isInline && image != nil ? vm.appendInlineImagePlaceholder() : nil
        let balloonImage = BalloonViewModel.BalloonImage(
            filepath: filepath,
            x: x,
            y: y,
            isInline: isInline,
            isOpaque: isOpaque,
            useSelfAlpha: useSelfAlpha,
            clipping: clipping,
            isForeground: isForeground,
            isFixed: isFixed,
            inlineTextOffset: inlineTextOffset,
            image: image
        )
        vm.balloonImages.append(balloonImage)
    }
    
    /// Parse balloon image option
    private func parseBalloonImageOption(_ option: String, _ isOpaque: inout Bool, _ useSelfAlpha: inout Bool, _ clipping: inout CGRect?, _ isForeground: inout Bool, _ isFixed: inout Bool) {
        let opt = option.lowercased()
        if opt == "opaque" || opt == "--option=opaque" {
            isOpaque = true
        } else if opt == "--option=use_self_alpha" {
            useSelfAlpha = true
        } else if opt.hasPrefix("--clipping=") {
            let parts = opt.replacingOccurrences(of: "--clipping=", with: "").split(separator: " ").map(String.init)
            if parts.count >= 4,
               let left = Double(parts[0]), let top = Double(parts[1]),
               let right = Double(parts[2]), let bottom = Double(parts[3]) {
                clipping = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            }
        } else if opt == "--option=fixed" {
            // スクロール時に画像を動かさない（UKADOC \_b 仕様）。
            // 非指定時は既定でテキスト送り（\_l によるカーソル移動）に追従してスクロールする。
            isFixed = true
        } else if opt == "--option=background" {
            isForeground = false
        } else if opt == "--option=foreground" {
            isForeground = true
        }
    }
    
    /// Load balloon image from ghost directory
    private func loadBalloonImage(filepath: String, isOpaque: Bool, useSelfAlpha: Bool) -> NSImage? {
        // Build full path relative to ghost directory
        let imagePath: URL
        if filepath.hasPrefix("/") {
            imagePath = URL(fileURLWithPath: filepath)
        } else if filepath.contains(":/") {
            guard let remoteURL = URL(string: filepath) else { return nil }
            imagePath = remoteURL
        } else {
            // Windows-authored scripts use backslashes in ghost-relative paths.
            guard !filepath.hasPrefix("\\"), !filepath.contains(":\\") else { return nil }
            let relative = filepath.replacingOccurrences(of: "\\", with: "/")
            imagePath = ghostURL.appendingPathComponent("ghost/master").appendingPathComponent(relative)
        }
        
        guard let image = NSImage(contentsOf: imagePath) else {
            Log.info("[GhostManager] Failed to load balloon image: \(filepath)")
            return nil
        }
        
        return isOpaque || useSelfAlpha ? image : RetinaImageLoader.applyingLegacyTransparency(to: image)
    }

    /// Handle cursor position move - \_l[x,y]
    func handleCursorMove(x: String, y: String) {
        let vm = getBalloonVM(for: currentScope)
        let fontHeight = vm.fontSize
        let lineHeight = vm.textLineHeight
        let keepsAxis = [x, y].contains { value in
            let axis = value.trimmingCharacters(in: .whitespaces)
            return axis.isEmpty || axis.hasPrefix("@")
        }
        let base = keepsAxis ? vm.currentTextCursor(font: vm.textFont, lineHeight: lineHeight)
            : CGPoint(x: vm.cursorX, y: vm.cursorY)
        var center = CGPoint.zero
        if x.lowercased() == "centerx" || y.lowercased() == "centery" {
            let background = BalloonView.background(loader: balloonImageLoader, index: vm.balloonID,
                                                    scope: vm.scope, config: balloonConfig)
            let size = BalloonView.balloonSize(for: background.image, config: background.config)
            let textRect = BalloonView.textLayoutRect(for: background.config, size: size, alignment: vm.textAlign)
            center = CGPoint(x: size.width / 2 - textRect.minX, y: size.height / 2 - textRect.minY)
        }
        let newX = x.lowercased() == "centerx" ? center.x
            : parseCursorCoordinate(x, base: base.x, fontHeight: fontHeight, lineHeight: lineHeight)
        let newY = y.lowercased() == "centery" ? center.y
            : parseCursorCoordinate(y, base: base.y, fontHeight: fontHeight, lineHeight: lineHeight)
        vm.moveTextCursor(to: CGPoint(x: newX, y: newY))
    }

    private func parseCursorCoordinate(_ value: String, base: CGFloat, fontHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        var number = value.trimmingCharacters(in: .whitespaces).lowercased()
        let relative = number.hasPrefix("@")
        if relative { number.removeFirst() }
        var scale: CGFloat = 1
        for (unit, factor) in [("em", fontHeight), ("lh", lineHeight), ("%", fontHeight / 100), ("px", 1)] {
            guard number.hasSuffix(unit) else { continue }
            number.removeLast(unit.count)
            scale = factor
            break
        }
        guard let parsed = Double(number) else { return base }
        let result = (relative ? base : 0) + CGFloat(parsed) * scale
        return result.isFinite ? result : base
    }

    /// Handle balloon offset - \![set,balloonoffset,x,y]
    func handleBalloonOffset(x: String, y: String, isRelative: Bool = false) {
        let baseX = getBalloonVM(for: currentScope).balloonOffsetX
        let baseY = getBalloonVM(for: currentScope).balloonOffsetY
        
        let newX = parseBalloonCoordinate(value: x, base: baseX, isRelative: isRelative)
        let newY = parseBalloonCoordinate(value: y, base: baseY, isRelative: isRelative)
        
        DispatchQueue.main.async {
            guard let vm = self.balloonViewModels[self.currentScope] else { return }
            vm.balloonOffsetX = newX
            vm.balloonOffsetY = newY
            vm.useCustomOffset = true
            Log.debug("[GhostManager] Balloon offset set to: (\(newX), \(newY))")
            self.positionBalloonWindow()
        }
    }

    /// Parse balloon offset coordinate value
    private func parseBalloonCoordinate(value: String, base: CGFloat, isRelative: Bool) -> CGFloat {
        if value == "" || value == "@" {
            return base
        }
        
        var isValueRelative = false
        var cleanValue = value
        if value.hasPrefix("@") {
            isValueRelative = true
            cleanValue = String(value.dropFirst())
        }
        
        if let numValue = Double(cleanValue) {
            if isValueRelative || isRelative {
                return base + numValue
            }
            return numValue
        }
        
        return base
    }

    /// Handle balloon alignment - \![set,balloonalign,direction]
    func handleBalloonAlignment(direction: String) {
        DispatchQueue.main.async {
            guard let vm = self.balloonViewModels[self.currentScope] else { return }
            
            switch direction {
            case "left":
                vm.balloonAlignment = .left
            case "center":
                vm.balloonAlignment = .center
            case "top":
                vm.balloonAlignment = .top
            case "right":
                vm.balloonAlignment = .right
            case "bottom":
                vm.balloonAlignment = .bottom
            case "none":
                vm.balloonAlignment = .none
            default:
                Log.info("[GhostManager] Unknown balloon alignment: \(direction)")
            }
            
            Log.debug("[GhostManager] Balloon alignment set to: \(direction)")
            self.positionBalloonWindow()
        }
    }

    /// Parse font height value
    func parseFontHeight(_ value: String, baseFontSize: CGFloat) -> CGFloat {
        if value == "default" {
            return baseFontSize
        }
        
        if value.hasPrefix("+") {
            // Relative increase
            let deltaStr = String(value.dropFirst())
            if let delta = Double(deltaStr) {
                return baseFontSize + delta
            }
            return baseFontSize
        } else if value.hasPrefix("-") {
            // Relative decrease
            let deltaStr = String(value.dropFirst())
            if let delta = Double(deltaStr) {
                return baseFontSize - delta
            }
            return baseFontSize
        } else if value.hasSuffix("%") {
            // Percentage of default
            let pctStr = String(value.dropLast())
            if let pct = Double(pctStr) {
                return baseFontSize * (pct / 100.0)
            }
            return baseFontSize
        } else if let numValue = Double(value) {
            // Absolute pixel value
            return numValue
        }
        
        return baseFontSize
    }

    /// Parse color value
    func parseColor(from value: String, defaultValue: NSColor) -> NSColor {
        if value == "default" || value == "" {
            return defaultValue
        }
        
        // Check for hex color #RRGGBB or #RRGGBBAA
        if value.hasPrefix("#") {
            let hexValue = String(value.dropFirst())
            if hexValue.count == 6 {
                // #RRGGBB format
                let rStr = String(hexValue.prefix(2))
                let gStr = String(hexValue.dropFirst(2).prefix(2))
                let bStr = String(hexValue.dropFirst(4).prefix(2))
                if let r = UInt8(rStr, radix: 16),
                   let g = UInt8(gStr, radix: 16),
                   let b = UInt8(bStr, radix: 16) {
                    return NSColor(red: CGFloat(r)/255.0, green: CGFloat(g)/255.0, blue: CGFloat(b)/255.0, alpha: 1.0)
                }
            } else if hexValue.count == 8 {
                // #RRGGBBAA format
                let rStr = String(hexValue.prefix(2))
                let gStr = String(hexValue.dropFirst(2).prefix(2))
                let bStr = String(hexValue.dropFirst(4).prefix(2))
                let aStr = String(hexValue.dropFirst(6).prefix(2))
                if let r = UInt8(rStr, radix: 16),
                   let g = UInt8(gStr, radix: 16),
                   let b = UInt8(bStr, radix: 16),
                   let a = UInt8(aStr, radix: 16) {
                    return NSColor(red: CGFloat(r)/255.0, green: CGFloat(g)/255.0, blue: CGFloat(b)/255.0, alpha: CGFloat(a)/255.0)
                }
            }
            return defaultValue
        } else if value.hasPrefix("rgb(") || value.hasPrefix("r,g,b") || value.hasPrefix("r g b") {
            // RGB format: r,g,b or r g b
            let parts = value.components(separatedBy: CharacterSet(charactersIn: "rgb, ").inverted).joined(separator: ",").components(separatedBy: .whitespaces)
            if parts.count >= 3,
               let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]) {
                return NSColor(red: CGFloat(r)/255.0, green: CGFloat(g)/255.0, blue: CGFloat(b)/255.0, alpha: 1.0)
            }
            return defaultValue
        } else if value == "none" {
            return .clear
        } else {
            // Named colors
            let colorLower = value.lowercased()
            switch colorLower {
            case "red": return .red
            case "green": return .green
            case "blue": return .blue
            case "yellow": return .yellow
            case "cyan": return .cyan
            case "magenta": return .magenta
            case "black": return .black
            case "white": return .white
            case "gray": return .gray
            case "darkgray": return .darkGray
            default: return defaultValue
            }
        }
    }

    /// Parse color from command args (supports r,g,b positional triplets and scalar color spec).
    func parseColor(from values: [String], defaultValue: NSColor) -> NSColor {
        let normalized = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return defaultValue }
        if normalized.count >= 3,
           let r = Double(normalized[0]),
           let g = Double(normalized[1]),
           let b = Double(normalized[2]) {
            return NSColor(red: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
        }
        return parseColor(from: normalized.joined(separator: ","), defaultValue: defaultValue)
    }

    /// Parse tri-state value (0/1/true/false/default/disable).
    ///
    /// `default` and `disable` are semantic values, not unknown values: they
    /// must restore the corresponding balloon style instead of retaining the
    /// current style. The caller can provide a different disabled value for
    /// properties such as strike-through, which is part of the disabled text
    /// appearance.
    func parseTriState(
        _ value: String,
        currentValue: String,
        defaultValue: Bool = false,
        disabledValue: Bool = false
    ) -> Bool {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch v {
        case "1", "true":
            return true
        case "0", "false":
            return false
        case "default":
            return defaultValue
        case "disable":
            return disabledValue
        default:
            return currentValue == "1"
        }
    }

    /// 本文の既定スタイル（バルーンの descript.txt の font.height・font.color。UKADOC の既定値は 12・0,0,0）。
    /// バルーン設定が無いときは 12・`.textColor`。
    func applyBalloonFontDefaults(vm: BalloonViewModel) {
        let config = balloonConfig
        vm.fontSize = CGFloat(config?.fontHeight ?? 12)
        vm.fontColor = config?.fontColor ?? .textColor
    }

    /// バルーン設定の切り替え後、作成済みのバルーンにも新しい設定の既定（本文・アンカー・カーソル）を入れる。
    /// 本文の大きさ・色は、前の設定の既定のままのバルーンだけ更新する（スクリプトの \f[height] / \f[color] の指定は残す）。
    func applyBalloonConfigDefaultsToBalloonViewModels(previous: BalloonConfig? = nil) {
        let previousFontSize = CGFloat(previous?.fontHeight ?? 12)
        let previousFontColor = previous?.fontColor ?? .textColor
        let apply = { [weak self] in
            guard let self else { return }
            let config = self.balloonConfig
            for vm in self.balloonViewModels.values {
                let previousStyle = vm.textStyle
                if vm.fontSize == previousFontSize { vm.fontSize = CGFloat(config?.fontHeight ?? 12) }
                if vm.fontColor == previousFontColor { vm.fontColor = config?.fontColor ?? .textColor }
                vm.recordTextStyleChange(from: previousStyle)
                vm.applyBalloonConfigAnchorDefaults(config: config)
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// Reset font to default values
    func resetFontDefaults(vm: BalloonViewModel) {
        let config = balloonConfig
        setBalloonFont(vm, name: config?.fontName ?? "", directory: activeBalloonDirectoryURL)
        vm.fontSize = CGFloat(config?.fontHeight ?? 12)
        vm.fontWeight = .regular
        vm.fontItalic = false
        vm.fontUnderline = false
        vm.fontStrike = false
        vm.fontSubscript = false
        vm.fontSuperscript = false
        applyBalloonFontDefaults(vm: vm)
        vm.setTextAlignment(.left)
        vm.setVerticalTextAlignment(.top)
        vm.shadowColor = .clear
        vm.shadowStyle = .none
        vm.outlineWidth = 0
        if let config {
            vm.cursorStyle = AnchorDecorationStyle(shape: config.cursorStyle) ?? .square
            vm.cursorBrushColor = config.cursorBrushColor
            vm.cursorPenColor = config.cursorPenColor
            vm.cursorFontColor = config.cursorFontColor
            vm.cursorMethod = AnchorRasterOperation(name: config.cursorBlendMethod) ?? .none
        } else {
            vm.cursorStyle = .square
            vm.cursorBrushColor = .clear
            vm.cursorPenColor = .linkColor
            vm.cursorFontColor = .textColor
            vm.cursorMethod = .none
        }
        vm.cursorNotSelectStyle = .none
        vm.cursorNotSelectBrushColor = .clear
        vm.cursorNotSelectPenColor = .linkColor
        vm.cursorNotSelectFontColor = .textColor
        vm.cursorNotSelectMethod = .none
    }

    /// Set font to disabled style
    func setFontDisabled(vm: BalloonViewModel) {
        // Use system disabled font styling
        vm.fontName = ""
        vm.fontSize = 12
        vm.fontWeight = .regular
        vm.fontItalic = false
        vm.fontUnderline = false
        vm.fontStrike = true
        vm.fontSubscript = false
        vm.fontSuperscript = false
        vm.fontColor = .gray
        vm.shadowColor = .clear
        vm.shadowStyle = .none
        vm.outlineWidth = 0
    }

    /// Clear text - \c[char,line,...]
    func handleTextClear(args: [String]) {
        let apply = { [weak self] in
            guard let self else { return }
            let vm = self.getBalloonVM(for: self.currentScope)
            var charsToClear = 0
            var charStart: Int?
            var linesToClear = 0
            var lineStart: Int?

            if args.isEmpty {
                self.cancelBalloonHover(scope: self.currentScope)
                vm.resetBalloonContent()
                Log.debug("[GhostManager] Cleared all text")
                return
            }

            // 位置引数形式（UKADOC 準拠）: \c[char,N] / \c[line,N] / \c[char,N,start] / \c[all]。
            // 旧 `char=N` / `line=N` 形式も後方互換で受理する。
            switch args.first?.lowercased() {
            case "all":
                self.cancelBalloonHover(scope: self.currentScope)
                vm.resetBalloonContent()
                Log.debug("[GhostManager] Cleared all text")
                return
            case "char":
                if args.count >= 2, let count = Int(args[1]) { charsToClear = count }
                if args.count >= 3 { charStart = Int(args[2]) }
            case "line":
                if args.count >= 2, let count = Int(args[1]) { linesToClear = count }
                if args.count >= 3 { lineStart = Int(args[2]) }
            default:
                for arg in args {
                    if arg.lowercased() == "all" {
                        vm.resetBalloonContent()
                        Log.debug("[GhostManager] Cleared all text")
                        return
                    }
                    let parts = arg.split(separator: "=", maxSplits: 1).map(String.init)
                    if parts.count >= 2, let count = Int(parts[1]) {
                        if parts[0].lowercased() == "char" { charsToClear = count }
                        else if parts[0].lowercased() == "line" { linesToClear = count }
                    }
                }
            }

            if charsToClear > 0 {
                vm.clearCharacters(charsToClear, start: charStart)
                Log.debug("[GhostManager] Cleared \(charsToClear) chars at \(charStart.map(String.init) ?? "cursor")")
            } else if linesToClear > 0 {
                vm.clearLines(linesToClear, start: lineStart)
                Log.debug("[GhostManager] Cleared \(linesToClear) lines at \(lineStart.map(String.init) ?? "cursor")")
            }
        }

        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// Handle newline with custom height - \n[half] or \n[percent]
    func handleNewline(type: String) {
        let typeLower = type.lowercased()
        let apply = { [weak self] in
            guard let self else { return }
            let advance: CGFloat
            switch typeLower {
            case "half":
                advance = 0.5
                Log.debug("[GhostManager] Half-height newline")
            case let percent where typeLower.hasSuffix("%"):
                // Percentage-based newline - adjust line spacing
                advance = BalloonViewModel.newlineAdvance(for: percent)
                Log.debug("[GhostManager] \(percent) height newline")
            default:
                advance = BalloonViewModel.newlineAdvance(for: typeLower)
                Log.debug("[GhostManager] Newline advance: \(advance)")
            }
            self.appendNewline(advance: advance)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
    
    
}
