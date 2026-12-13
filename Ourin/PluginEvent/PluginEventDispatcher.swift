import Foundation
import AppKit
import OSLog

/// PLUGIN イベントをプラグインへ配送するディスパッチャ
final class PluginEventDispatcher {
    /// 登録済みプラグイン一覧
    private let registry: PluginRegistry
    /// OnSecondChange 用タイマー（PLUGIN descript の secondchangeinterval は plugin ごとに尊重する）
    private var timers: [Plugin: DispatchSourceTimer] = [:]
    /// プラグインごとの直列キュー
    private var queues: [Plugin: DispatchQueue] = [:]
    private let lifecycleLock = NSLock()
    private let activeRequests = DispatchGroup()
    private enum Phase { case active, finishing, stopped }
    private var phase = Phase.active

    private var isActive: Bool {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return phase == .active
    }

    /// Count accepted work before submitting it. Otherwise an idle queue and an
    /// OnGhostExit waiting behind a request are indistinguishable to stop().
    private func enqueue(on queue: DispatchQueue, _ operation: @escaping () -> Void) {
        lifecycleLock.lock()
        guard phase == .active else { lifecycleLock.unlock(); return }
        activeRequests.enter()
        lifecycleLock.unlock()
        queue.async { [self] in
            defer { activeRequests.leave() }
            lifecycleLock.lock()
            let run = phase != .stopped
            lifecycleLock.unlock()
            if run { operation() }
        }
    }
    /// ロガー
    private let logger = CompatLogger(subsystem: "Ourin", category: "PluginEvent")
    /// version 応答で交渉したプラグインごとの文字コード（複数キュー間で共有するため要ロック）
    private let charsetLock = NSLock()
    private var pluginCharsets: [Plugin: String] = [:]
    /// XPC プロセス分離が有効な場合のクライアント（nil ならインプロセス実行）
    private let xpcClient: PluginXpcClient?

    /// Explicit host menu selections only. A script may also request an event named OnMenuExec.
    var onMenuUse: (PluginCompatibilityEntry) -> Void = { PropertyManager.shared.recordPluginUse($0) }

    /// Optional unscoped host hooks when no ghost session is available.
    /// They do not carry a Target or caller and cannot retry a routed request.
    var onScript: ((String, Set<String>) -> Void)?
    var onEmitEvent: ((String, [String: String], Set<String>) -> Bool)?
    /// `raiseplugin` / `notifyplugin` の配送失敗を呼び出し元へ返すコールバック。
    /// 失敗イベント自身は呼び出し元ゴーストの SHIORI へ GET で送る。
    var onFailure: ((_ callerGhost: GhostManager?, _ notifyOnly: Bool, _ reason: String, _ plugin: String, _ event: String, _ references: [String]) -> Void)?

    /// プラグインへワイヤテキストを送信する。XPC 分離が有効なら別プロセスのワーカーへ、
    /// それ以外は従来通りインプロセス（CFBundle ロード）で実行する。
    private func transportSend(_ req: String, to plugin: Plugin, charset: String) -> String {
        // 内蔵エンジン型は既に別プロセス（yaya_core）か Ourin 同梱モジュールなので XPC を経由しない。
        if let xpc = xpcClient, plugin.engine == nil, plugin.windowsDLL == nil {
            if let resp = xpc.send(req, charset: charset, bundlePath: plugin.url.path) {
                return resp
            }
            logger.warning("plugin XPC send failed; bundle=\(plugin.url.lastPathComponent)")
            return ""
        }
        return plugin.send(req, charset: charset)
    }

    /// プラグインに適用する送信文字コードを取得する。
    /// version 応答前は descript.txt の charset、未指定なら SSP の省略時文字コードと同じ Shift_JIS。
    private func charset(for plugin: Plugin) -> String {
        charsetLock.lock(); defer { charsetLock.unlock() }
        return pluginCharsets[plugin] ?? Self.declaredCharset(registry.metas[plugin])
    }

    static func declaredCharset(_ meta: PluginMeta?) -> String {
        guard let raw = meta?.charset?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return "Shift_JIS"
        }
        return raw
    }

    /// version 応答から以後の文字コードを決める。Charset ヘッダが無ければ Shift_JIS（ukadoc plugin-event: version）。
    static func negotiatedCharset(fromVersionResponse resp: String) -> String? {
        guard let parsed = try? PluginProtocolParser.parseResponse(resp) else { return nil }
        let hasCharsetHeader = resp.components(separatedBy: "\r\n").dropFirst().contains { line in
            line.lowercased().hasPrefix("charset:")
        }
        return hasCharsetHeader ? parsed.charset : "Shift_JIS"
    }

    /// version 応答で得た文字コードを保存する
    private func setCharset(_ cs: String, for plugin: Plugin) {
        charsetLock.lock(); defer { charsetLock.unlock() }
        pluginCharsets[plugin] = cs
    }

    /// 初期化時にプラグインメタ情報を参照してタイマーを開始する
    init(registry: PluginRegistry) {
        self.registry = registry
        // プロセス分離モードが有効なら XPC クライアントを用意する（既定はインプロセス）
        if let serviceName = PluginIsolation.resolvedXpcServiceName() {
            self.xpcClient = PluginXpcClient(serviceName: serviceName)
            logger.info("plugin isolation=xpc service=\(serviceName)")
        } else {
            self.xpcClient = nil
        }
        // 各プラグイン用の直列キューを生成
        for plugin in registry.plugins {
            queues[plugin] = DispatchQueue(label: "plugin.queue." + plugin.url.lastPathComponent)
        }
        setupTimer()
        sendVersion()
    }

    // MARK: - Timer
    /// `secondchangeinterval` に従い DispatchSourceTimer を生成
    private func setupTimer() {
        for plugin in registry.plugins {
            // ukadoc descript/plugin: secondchangeinterval の既定は 1 秒、0 で通知しない。
            let interval = registry.metas[plugin]?.secondChangeInterval ?? 1
            guard interval > 0 else { continue }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
            timer.setEventHandler { [weak self, plugin] in
                self?.sendFrame(id: "OnSecondChange", refs: [], to: plugin)
            }
            timer.resume()
            timers[plugin] = timer
        }
    }

    /// No new request can start after stop. Requests already inside a module
    /// may need the main run loop (e.g. a dialog), so drain them asynchronously.
    func stop(finishPending: Bool = false, whenIdle: (() -> Void)? = nil) {
        lifecycleLock.lock()
        if phase == .active {
            // Reload drops queued work for the old generation. On quit, queued
            // notifications still belong in the state saved by unload.
            phase = finishPending ? .finishing : .stopped
        }
        lifecycleLock.unlock()
        for timer in timers.values {
            timer.cancel()
        }
        timers.removeAll()
        if let whenIdle {
            if activeRequests.wait(timeout: .now()) == .success {
                whenIdle()
            } else {
                activeRequests.notify(queue: .main, execute: whenIdle)
            }
        }
    }

    // MARK: - Event helpers
    /// フレームを構築し全プラグインへ送信する
    private func sendFrame(id: String, refs: [String], notify: Bool = false, securityLevel: PluginSecurityLevel = .local) {
        for plugin in registry.plugins {
            sendFrame(id: id, refs: refs, notify: notify, securityLevel: securityLevel, to: plugin)
        }
    }

    private func sendFrame(
        id: String,
        refs: [String],
        notify: Bool = false,
        securityLevel: PluginSecurityLevel = .local,
        to plugin: Plugin,
        callerGhost: GhostManager? = nil,
        sender: String? = nil,
        reportsFailure: Bool = false,
        menuSelection: Bool = false
    ) {
        guard isActive else { return }
        let pluginName = displayName(for: plugin)
        guard let q = queues[plugin] else {
            if reportsFailure {
                reportFailure(
                    callerGhost: callerGhost,
                    notifyOnly: notify,
                    reason: "error",
                    plugin: pluginName,
                    event: id,
                    references: refs
                )
            }
            return
        }
        let sender = sender ?? PluginFrame.hostSender
        let hasCaller = callerGhost != nil
        enqueue(on: q) { [self, logger, id, plugin, notify, pluginName, refs, reportsFailure, weak callerGhost] in
            // version 応答で決まる文字コードを反映するため、送信直前（同じ直列キュー上）で組み立てる。
            let charset = self.charset(for: plugin)
            let req = PluginFrame(
                id: id,
                references: refs,
                charset: charset,
                notify: notify,
                securityLevel: securityLevel,
                sender: sender
            ).build()
            let start = Date()
            let resp = self.transportSend(req, to: plugin, charset: charset)
            guard self.isActive else { return }
            let elapsed = Date().timeIntervalSince(start)
            logger.debug("ID \(id) to \(plugin.url.lastPathComponent) (\(elapsed)s)")
            if elapsed > 3 {
                logger.warning("timeout: \(id) >3s")
            }
            if reportsFailure {
                guard !resp.isEmpty else {
                    self.reportFailure(
                        callerGhost: callerGhost,
                        notifyOnly: notify,
                        reason: "error",
                        plugin: pluginName,
                        event: id,
                        references: refs
                    )
                    return
                }
                guard let parsed = try? PluginProtocolParser.parseResponse(resp) else {
                    self.reportFailure(
                        callerGhost: callerGhost,
                        notifyOnly: notify,
                        reason: "error",
                        plugin: pluginName,
                        event: id,
                        references: refs
                    )
                    return
                }
                guard parsed.statusCode == 200 else {
                    self.reportFailure(
                        callerGhost: callerGhost,
                        notifyOnly: notify,
                        reason: String(parsed.statusCode),
                        plugin: pluginName,
                        event: id,
                        references: refs
                    )
                    return
                }
            }
            if !notify, !resp.isEmpty {
                // Target resolution consults AppKit and the main-thread ghost sessions.
                // Keep DLL I/O serialized off the main queue, then route its result there.
                DispatchQueue.main.async { [weak self, weak callerGhost] in
                    guard let self, self.isActive, !hasCaller || callerGhost?.didShutdown == false else { return }
                    self.handleResponse(resp, from: plugin, callerGhost: callerGhost, menuSelection: menuSelection)
                }
            }
        }
    }

    private func reportFailure(
        callerGhost: GhostManager?,
        notifyOnly: Bool,
        reason: String,
        plugin: String,
        event: String,
        references: [String]
    ) {
        onFailure?(callerGhost, notifyOnly, reason, plugin, event, references)
    }

    private func displayName(for plugin: Plugin) -> String {
        guard let meta = registry.metas[plugin] else {
            return plugin.url.deletingPathExtension().lastPathComponent
        }
        return meta.id.isEmpty ? meta.name : meta.id
    }

    /// プラグインからの応答を解釈し、Script/Event をホスト側へ引き渡す。
    /// `OurinPluginEventBridge.transportAction` / `shouldHandleTarget` と同じ判定を再利用するため、
    /// GhostManager+System.swift:173-187 と同一のルーティング規則が適用される。
    private func handleResponse(_ resp: String, from plugin: Plugin, callerGhost: GhostManager?, menuSelection: Bool) {
        guard let parsed = try? PluginProtocolParser.parseResponse(resp) else { return }
        if menuSelection, parsed.statusCode == 200 || parsed.statusCode == 204,
           let meta = registry.metas[plugin], meta.canDispatchRequests {
            onMenuUse(meta.compatibilityEntry)
        }
        guard parsed.statusCode == 200 else { return }
        guard var action = OurinPluginEventBridge.transportAction(from: parsed, notifyOnly: false) else { return }
        action.originPluginID = displayName(for: plugin)
        deliverResponse(action, callerGhost: callerGhost)
    }

    func deliverResponse(_ action: PluginTransportAction, callerGhost: GhostManager?) {
        let bridge = EventBridge.shared
        let routed = bridge.canResolvePluginTarget(action.target, caller: callerGhost)
        guard routed || (callerGhost == nil && action.target == nil) else {
            logger.debug("ignored target: \(action.target ?? "nil") from \(action.originPluginID ?? "")")
            return
        }
        OurinPluginEventBridge.deliver(
            action,
            runScript: { action in
                if routed {
                    _ = bridge.runPluginResponseScript(action, caller: callerGhost)
                } else if let script = action.script {
                    onScript?(script, action.scriptOptions)
                }
            },
            emitEvent: { action in
                guard let eventName = action.eventName else { return false }
                guard routed else {
                    return onEmitEvent?(eventName, action.references, action.eventOptions) ?? false
                }
                // false also means the addressed SHIORI returned 204 or empty text.
                // Let deliver use Script on that same target, without dispatching again.
                return bridge.dispatchPluginResponseEvent(
                    eventName,
                    params: action.references,
                    notifyOnly: action.sendsEventAsNotify,
                    target: action.target,
                    caller: callerGhost,
                    scriptOptions: action.scriptOptions,
                    originPluginID: action.originPluginID
                )
            }
        )
    }

    /// version イベントを全プラグインへ送信し応答を受け取る
    private func sendVersion() {
        for plugin in registry.plugins {
            let initialCharset = Self.declaredCharset(registry.metas[plugin])
            let req = PluginFrame(id: "version", charset: initialCharset).build()
            guard let queue = queues[plugin] else { continue }
            enqueue(on: queue) { [self, logger, req, plugin] in
                let resp = self.transportSend(req, to: plugin, charset: initialCharset)
                let name = plugin.url.lastPathComponent
                // 応答の Charset ヘッダを以降の通信へ適用する（無ければ Shift_JIS。PLUGIN_EVENT/2.0M §4.1）
                if let negotiated = Self.negotiatedCharset(fromVersionResponse: resp) {
                    self.setCharset(negotiated, for: plugin)
                    logger.debug("version <- \(name): charset=\(negotiated)")
                } else {
                    logger.debug("version request -> \(name)")
                }
            }
        }
    }

    // MARK: - Catalog events
    /// インストール済みプラグイン一覧を通知する。
    /// ukadoc: Reference* はプラグインごとに「プラグイン名 0x01 プラグインID」。
    func notifyInstalledPlugin() {
        sendFrame(id: "installedplugin", refs: Self.installedPluginReferences(registry.allMetas), notify: true)
    }

    static func installedPluginReferences(_ metas: [PluginMeta]) -> [String] {
        metas.map { ListDelimiter.join([$0.name, $0.id]) }
    }

    /// 読み込み中フォルダのパスリストを通知するユーティリティ（各 Reference に 1 フォルダ、末尾区切り付き）
    private func notifyPathList(id: String, paths: [String]) {
        let normalized = paths.map { PathNormalizer.directory($0) }
        sendFrame(id: id, refs: normalized, notify: true)
    }

    func notifyPluginPathList(paths: [String]) { notifyPathList(id: "pluginpathlist", paths: paths) }
    func notifyGhostPathList(paths: [String]) { notifyPathList(id: "ghostpathlist", paths: paths) }
    func notifyBalloonPathList(paths: [String]) { notifyPathList(id: "balloonpathlist", paths: paths) }
    func notifyHeadlinePathList(paths: [String]) { notifyPathList(id: "headlinepathlist", paths: paths) }
    func notifyCalendarSkinPathList(paths: [String]) { notifyPathList(id: "calendarskinpathlist", paths: paths) }
    func notifyCalendarPluginPathList(paths: [String]) { notifyPathList(id: "calendarpluginpathlist", paths: paths) }

    func notifyInstalledGhostName(names0: [String], names1: [String], names2: [String]) {
        let r0 = ListDelimiter.join(names0)
        let r1 = ListDelimiter.join(names1)
        let r2 = ListDelimiter.join(names2)
        sendFrame(id: "installedghostname", refs: [r0, r1, r2], notify: true)
    }

    func notifyInstalledBalloonName(names: [String]) {
        let r0 = ListDelimiter.join(names)
        sendFrame(id: "installedballoonname", refs: [r0], notify: true)
    }

    /// ゴースト起動時イベント
    func onGhostBoot(windows: [NSWindow], ghostName: String, shellName: String, ghostID: String, path: String) {
        let ref0 = WindowIDMapper.ids(for: windows)
        let pathPosix = PathNormalizer.directory(path)
        sendFrame(id: "OnGhostBoot", refs: [ref0, ghostName, shellName, ghostID, pathPosix])
    }

    /// メニュー実行時イベント
    func onMenuExec(windows: [NSWindow], ghostName: String, shellName: String, ghostID: String, path: String) {
        let ref0 = WindowIDMapper.ids(for: windows)
        let pathPosix = PathNormalizer.directory(path)
        sendFrame(id: "OnMenuExec", refs: [ref0, ghostName, shellName, ghostID, pathPosix])
    }

    static func menuExecReferences(
        menuItemID: String,
        windows: [NSWindow],
        ghostName: String,
        shellName: String,
        ghostID: String,
        path: String
    ) -> [String] {
        [
            WindowIDMapper.ids(for: windows),
            ghostName,
            shellName,
            ghostID,
            PathNormalizer.directory(path),
            menuItemID
        ]
    }

    /// ホストの plugin menu から選択された項目を、該当 plugin だけへ GET で送る。
    ///
    /// Ref0..4 は PLUGIN_EVENT/2.0M §4.14 の既存構成を維持し、Ref5 に選択項目 ID を追加する。
    func onMenuExec(
        menuItemID: String,
        targetPluginID: String,
        windows: [NSWindow],
        ghostName: String,
        shellName: String,
        ghostID: String,
        path: String,
        callerGhost: GhostManager? = nil
    ) {
        guard let plugin = resolveLoadedPlugin(id: targetPluginID, name: "", path: "") else {
            logger.info("no plugin target matched for menu: \(targetPluginID)")
            return
        }
        let refs = Self.menuExecReferences(
            menuItemID: menuItemID,
            windows: windows,
            ghostName: ghostName,
            shellName: shellName,
            ghostID: ghostID,
            path: path
        )
        // メニューを開いたゴーストから呼ばれる扱いなので Sender はゴースト名（daumaker 等が ghostlist(Sender) を引く）。
        sendFrame(id: "OnMenuExec", refs: refs, to: plugin, callerGhost: callerGhost,
                  sender: Self.senderName(for: callerGhost) ?? ghostName, menuSelection: true)
    }

    /// インストール完了イベント（単一値）
    /// 後方互換のため維持。複数インストールを一度に通知する場合は
    /// `onInstallComplete(types:names:paths:)` を使用すること。
    func onInstallComplete(type: String, name: String, path: String) {
        let pathPosix = PathNormalizer.directory(path)
        sendFrame(id: "OnInstallComplete", refs: [type, name, pathPosix])
    }

    /// インストール完了イベント（複数値対応）
    /// 仕様 PLUGIN_EVENT/2.0M §4.15: Ref0/Ref1/Ref2 はそれぞれ 0x01 区切りを許容する。
    /// 各配列の要素を ListDelimiter(0x01) で結合して単一 Reference に格納する。
    func onInstallComplete(types: [String], names: [String], paths: [String]) {
        let r0 = ListDelimiter.join(types)
        let r1 = ListDelimiter.join(names)
        let r2 = ListDelimiter.join(paths.map { PathNormalizer.posix($0) })
        sendFrame(id: "OnInstallComplete", refs: [r0, r1, r2])
    }

    /// NAR の実設置結果をそのまま完了イベントへ変換する。
    /// 付属バルーン等を主対象だけに縮退させず、設置された全対象を通知する。
    func onInstallComplete(objects: [NarInstalledObject]) {
        guard !objects.isEmpty else { return }
        onInstallComplete(
            types: objects.map(\.identifier),
            names: objects.map(\.name),
            paths: objects.map(\.path)
        )
    }

    /// ゴースト終了通知（NOTIFY）
    func onGhostExit(windows: [NSWindow], ghostName: String, shellName: String, ghostID: String, path: String) {
        let ref0 = WindowIDMapper.ids(for: windows)
        let pathPosix = PathNormalizer.directory(path)
        sendFrame(id: "OnGhostExit", refs: [ref0, ghostName, shellName, ghostID, pathPosix], notify: true)
    }

    /// ゴースト情報更新通知（NOTIFY）
    func onGhostInfoUpdate(windows: [NSWindow], ghostName: String, shellName: String, ghostID: String, path: String) {
        let ref0 = WindowIDMapper.ids(for: windows)
        let pathPosix = PathNormalizer.directory(path)
        sendFrame(id: "OnGhostInfoUpdate", refs: [ref0, ghostName, shellName, ghostID, pathPosix], notify: true)
    }

    /// その他ゴーストのトークイベント
    func onOtherGhostTalk(
        ghostName: String,
        baseName: String,
        reasons: String,
        eventID: String,
        script: String,
        refs: [String],
        securityLevel: PluginSecurityLevel = .local,
        phase: PluginOtherGhostTalkTiming = .after
    ) {
        // 仕様(PLUGIN_EVENT/2.0M): Reference5 は 0x01 区切りで束ねた単一の Reference
        let arr = PluginFrame.otherGhostTalkReferences(ghostName: ghostName, baseName: baseName, reasons: reasons,
                                                       eventID: eventID, script: script, refs: refs)
        // 仕様 §4.10: Ref2 原因列挙は固定語彙(break/communicate/sstp-send/owned/remote/
        // notranslate/plugin-script/plugin-event)のカンマ区切り。DEBUG ビルドでは未知トークンを警告。
        #if DEBUG
        let reasonTokens = reasons.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let unknownTokens = reasonTokens.filter { !$0.isEmpty && !PluginFrame.talkReasons.contains($0) }
        if !unknownTokens.isEmpty {
            let joined = unknownTokens.joined(separator: ",")
            logger.warning("OnOtherGhostTalk reasons contain non-spec tokens: \(joined)")
        }
        #endif
        for plugin in registry.plugins {
            guard registry.metas[plugin]?.receivesOtherGhostTalk(at: phase) == true else { continue }
            sendFrame(id: "OnOtherGhostTalk", refs: arr, securityLevel: securityLevel, to: plugin)
        }
    }

    /// 他ゴーストのサーフェス変更を、descript.txt で `othersurfacechange` を有効にしたプラグインへ送る。
    /// Reference は SHIORI の OnOtherSurfaceChange と同じ並び。
    func onOtherSurfaceChange(refs: [String]) {
        for plugin in registry.plugins where registry.metas[plugin]?.otherSurfaceChange == true {
            sendFrame(id: "OnOtherSurfaceChange", refs: refs, to: plugin)
        }
    }

    /// 選択/アンカー選択等の横流しイベント
    /// SSTP 経由など外部由来で中継する場合は `securityLevel: .external` を指定する。
    func onArbitraryEvent(id: String, refs: [String], notify: Bool = false, securityLevel: PluginSecurityLevel = .local) {
        sendFrame(id: id, refs: refs, notify: notify, securityLevel: securityLevel)
    }

    /// 選択肢・アンカー選択を、そのスクリプトを送ったプラグインだけへ横流しする。該当が無ければ false。
    @discardableResult
    func forwardSelection(id: String, refs: [String], notify: Bool, toPluginID pluginID: String,
                          sender: String? = nil, callerGhost: GhostManager? = nil) -> Bool {
        guard let plugin = resolveLoadedPlugin(id: pluginID, name: pluginID, path: "") else { return false }
        // Keep menu follow-ups scoped to the same ghost, including the reply.
        sendFrame(id: id, refs: refs, notify: notify, to: plugin, callerGhost: callerGhost,
                  sender: sender ?? Self.senderName(for: callerGhost))
        return true
    }

    func dispatch(pluginSpec: String, event: String, references: [String], notifyOnly: Bool, callerGhost: GhostManager? = nil) {
        let targets = registry.resolveTargets(spec: pluginSpec)
        guard !targets.isEmpty else {
            logger.info("no plugin target matched: \(pluginSpec)")
            reportFailure(
                callerGhost: callerGhost,
                notifyOnly: notifyOnly,
                reason: "notfound",
                plugin: pluginSpec,
                event: event,
                references: references
            )
            return
        }
        for plugin in targets {
            sendFrame(
                id: event,
                refs: references,
                notify: notifyOnly,
                to: plugin,
                callerGhost: callerGhost,
                sender: Self.senderName(for: callerGhost),
                reportsFailure: true
            )
        }
    }

    /// notifyplugin 経路のディスパッチ（常に [NOTIFY] を強制）。
    /// 仕様 PLUGIN_EVENT/2.0M §4.17: notifyplugin は [NOTIFY] 固定。
    /// 呼び出し元のフラグに依らず NOTIFY として送信する専用エントリポイント。
    func dispatchNotifyPlugin(pluginSpec: String, event: String, references: [String], callerGhost: GhostManager? = nil) {
        let targets = registry.resolveTargets(spec: pluginSpec)
        guard !targets.isEmpty else {
            logger.info("no plugin target matched (notifyplugin): \(pluginSpec)")
            reportFailure(
                callerGhost: callerGhost,
                notifyOnly: true,
                reason: "notfound",
                plugin: pluginSpec,
                event: event,
                references: references
            )
            return
        }
        for plugin in targets {
            sendFrame(
                id: event,
                refs: references,
                notify: true,
                to: plugin,
                callerGhost: callerGhost,
                sender: Self.senderName(for: callerGhost),
                reportsFailure: true
            )
        }
    }

    func propertyGet(pluginID: String, name: String, path: String, key: String) -> String? {
        guard let plugin = resolveLoadedPlugin(id: pluginID, name: name, path: path) else { return nil }
        let charset = charset(for: plugin)
        let req = PluginFrame(id: "property.get", references: [key], charset: charset).build()
        let resp = transportSend(req, to: plugin, charset: charset)
        guard let parsed = try? PluginProtocolParser.parseResponse(resp), parsed.statusCode == 200 else {
            return nil
        }
        return parsed.value
    }

    func propertySet(pluginID: String, name: String, path: String, key: String, value: String) -> Bool {
        guard let plugin = resolveLoadedPlugin(id: pluginID, name: name, path: path) else { return false }
        let charset = charset(for: plugin)
        let req = PluginFrame(id: "property.set", references: [key, value], charset: charset).build()
        let resp = transportSend(req, to: plugin, charset: charset)
        guard let parsed = try? PluginProtocolParser.parseResponse(resp) else { return false }
        return parsed.statusCode == 200 || parsed.statusCode == 204
    }

    /// PLUGIN/2.0 仕様: ゴーストから呼ばれた場合の Sender はゴースト名（descript.txt の name）。
    static func senderName(for ghost: GhostManager?) -> String? {
        guard let ghost else { return nil }
        let name = ghost.ghostConfig?.name ?? ghost.ghostURL.lastPathComponent
        return name.isEmpty ? nil : name
    }

    private func resolveLoadedPlugin(id: String, name: String, path: String) -> Plugin? {
        registry.plugins.first { plugin in
            guard let meta = registry.metas[plugin] else { return false }
            // pluginlist has already selected a concrete package. A namesake
            // must not receive its ext.* calls when its ID is unavailable.
            let samePath = meta.matchesPath(path)
            if !id.isEmpty {
                return meta.id.caseInsensitiveCompare(id) == .orderedSame && (path.isEmpty || samePath)
            }
            return path.isEmpty ? !name.isEmpty && meta.name.caseInsensitiveCompare(name) == .orderedSame : samePath
        }
    }
}
