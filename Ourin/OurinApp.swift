import SwiftUI
import AppKit
import ApplicationServices
import UserNotifications

// Plugin host
import Foundation
// FMO 機能を組み込み、起動時に初期化する

/// アプリプロセスの正常終了／異常終了を次回起動時に判定する永続マーカー。
enum BootRecoveryMarker {
    static let activeKey = "OurinCrashRecovery.active"
    static let ghostNameKey = "OurinCrashRecovery.ghostName"

    /// 前回セッションのマーカーを読み取り、現在セッションを未終了状態へ切り替える。
    @discardableResult
    static func beginSession(defaults: UserDefaults = .standard) -> GhostBootRecovery? {
        let recovery = defaults.bool(forKey: activeKey)
            ? GhostBootRecovery(previousGhostName: defaults.string(forKey: ghostNameKey) ?? "")
            : nil
        defaults.set(true, forKey: activeKey)
        defaults.removeObject(forKey: ghostNameKey)
        return recovery
    }

    static func recordActiveGhost(name: String, defaults: UserDefaults = .standard) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        defaults.set(trimmed, forKey: ghostNameKey)
    }

    static func clearSession(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: activeKey)
        defaults.removeObject(forKey: ghostNameKey)
    }
}

enum OurinUserGuide {
    static func url(language: String? = Locale.preferredLanguages.first) -> URL? {
        let edition = language?.lowercased().hasPrefix("en") == true ? "en-us" : "ja-jp"
        return Bundle.main.url(forResource: "USER_GUIDE_" + edition, withExtension: "html",
                               subdirectory: "UserGuide")
    }

    static func open() {
        guard let page = url(), NSWorkspace.shared.open(page) else {
            NSSound.beep()
            return
        }
    }
}

struct OurinApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        // Settings window - hidden by default, can be opened from menu
        WindowGroup("Settings", id: "Settings") {
            ContentView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") {
                    openSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appSettings) {
                Button("プラグインを探す・管理…") { PluginBrowserWindow.show() }
                Button("桜鈴の使い方") { OurinUserGuide.open() }
            }
            CommandGroup(replacing: .appInfo) {
                Button("About Ourin") {
                    appDelegate.showAboutWindow()
                }
                Button(NSLocalizedString("アップデートを確認…", comment: "App update menu")) {
                    AppUpdater.shared.checkForUpdates(userInitiated: true)
                }
            }
        }

        WindowGroup("DevTools", id: "DevTools") {
            DevToolsView()
        }
        
        // The right-click menu has moved to the menu bar.
        if #available(macOS 13.0, *) {
            MenuBarExtra("Ourin") {
                RightClickMenu()
            }
            .commands {
                ModernDevToolsCommands()
            }
        }
    }

    private func openSettingsWindow() {
        // If a Settings window already exists, just focus it (identify by custom identifier or localized title)
        let settingsID = NSUserInterfaceItemIdentifier("SettingsWindow")
        for window in NSApplication.shared.windows {
            if window.identifier == settingsID || window.title == NSLocalizedString("Settings", comment: "Settings window title") {
                window.makeKeyAndOrderFront(nil)
                NSApplication.shared.activate(ignoringOtherApps: true)
                return
            }
        }

        // Create an in-app Settings window (instead of opening System Settings)
        let controller = NSHostingController(rootView: ContentView())
        let win = NSWindow(contentViewController: controller)
        win.identifier = settingsID
        win.title = NSLocalizedString("Settings", comment: "Settings window title")
        win.setContentSize(NSSize(width: 900, height: 600))
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func openAboutWindow() {
        for window in NSApplication.shared.windows {
            if window.title == NSLocalizedString("About Ourin", comment: "About window title") {
                window.makeKeyAndOrderFront(nil)
                return
            }
        }
        // Create the About window by opening the scene
        NSApp.sendAction(Selector(("showAboutWindow:")), to: nil, from: nil)
        // Fallback: explicitly open via scene id
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// SwiftUI の `NSApplicationDelegateAdaptor` は `NSApp.delegate` に
    /// `SwiftUI.AppDelegate` プロキシを置くため、直接の型キャストでは
    /// この実体へ到達できない。アプリが生成した実体を保持し、旧来の
    /// AppKit 直結構成では直接 delegate を優先して解決する。
    private(set) static weak var current: AppDelegate?

    override init() {
        super.init()
        Self.current = self
    }

    /// 本番（SwiftUI）とテスト（AppKit直接delegate）の両構成で同じ実体を返す。
    static func resolve() -> AppDelegate? {
        guard Thread.isMainThread else {
            return DispatchQueue.main.sync { resolve() }
        }
        if let direct = NSApp.delegate as? AppDelegate {
            return direct
        }
        return current
    }

    var fmo: FmoManager?
    var pluginRegistry: PluginRegistry?
    var headlineRegistry: HeadlineRegistry?
    var eventBridge: EventBridge?
    /// 外部 SHIORI イベントサーバ
    var externalServer: OurinExternalServer?
    /// PLUGIN Event 配送用ディスパッチャ
    var pluginDispatcher: PluginEventDispatcher?
    private var unloadingPlugins = false
    private var pluginTerminationCompletion: (() -> Void)?
    /// NAR インストーラ
    private let narInstaller = NarInstaller()
    /// The currently running ghost's manager (primary). 既存の単一ゴースト経路の互換のため維持。
    var ghostManager: GhostManager?
    /// 同時起動している追加ゴースト（プライマリ以外）。複数ゴースト同時実行用。
    var additionalGhosts: [GhostManager] = []
    /// アプリ全体終了時の OnCloseAll 集約状態。
    private var closeAllSequenceActive = false
    private var pendingCloseAllManagers: Set<ObjectIdentifier> = []
    /// ベースウェア更新後の再起動で OnBasewareUpdated を一度だけ発火するための状態。
    private var pendingBasewareUpdateVersion: String?
    private var pendingBasewareUpdateMarkerURL: URL?
    /// 前回プロセス異常終了時の OnBoot Reference6/7 を、最初の主ゴーストへ一度だけ渡す。
    private var pendingBootRecovery: GhostBootRecovery?
    /// update,platform からの終了では OnClose を使う（通常終了は OnCloseAll）。
    private var basewareUpdateTerminationRequested = false
    let shioriRuntimeCache = ShioriRuntimeCache(capacity: 2)
    /// 起動中の全ゴースト（プライマリ＋追加）。FMO 集約・一括終了に使う。
    var allGhostManagers: [GhostManager] {
        ([ghostManager].compactMap { $0 }) + additionalGhosts
    }

    private func updateRunningGhosts() {
        let active = allGhostManagers.filter { !$0.didShutdown }
        PropertyManager.shared.updateRunningGhosts(paths: active.map { $0.ghostURL.path })
        if let primary = active.first { PropertyManager.shared.bindCurrentGhostRuntime(primary) }
    }

    func refreshInstalledPackages() {
        let paths = allGhostManagers.filter { !$0.didShutdown }.map { $0.ghostURL.path }
        PropertyManager.shared.refreshInstalledPackages(activePaths: paths)
    }

    /// SHIORI 要求（SSTP/Web/Resource ブリッジ）の宛先ゴーストを解決する。
    /// ヘッダに ReceiverGhostName 指定があれば該当ゴースト、無ければプライマリゴーストの
    /// YayaAdapter を返す。宛先が見つからなければ nil。
    /// `ghostManager` / `additionalGhosts` はメインスレッドで更新されるため、参照解決は
    /// 常にメインスレッドで行う（バックグラウンドの SSTP キューからの並行読みによる data race を防ぐ）。
    func yayaAdapterForShioriRequest(headers: [String: String]) -> YayaAdapter? {
        if Thread.isMainThread {
            return resolveYayaAdapter(headers: headers)
        }
        return DispatchQueue.main.sync { self.resolveYayaAdapter(headers: headers) }
    }

    /// SHIORI要求の宛先ランタイムを解決する。YAYA・里々・ネイティブSHIORIを同じ境界で扱う。
    func shioriRuntimeForShioriRequest(headers: [String: String]) -> GhostShioriRuntime? {
        if Thread.isMainThread {
            return resolveGhostManager(headers: headers)?.shioriRuntime
        }
        return DispatchQueue.main.sync { self.resolveGhostManager(headers: headers)?.shioriRuntime }
    }

    /// SSTP 応答ヘッダ副作用（Surface/Balloon/Icon 等）の宛先 GhostManager を解決する。
    /// 照合規則は `yayaAdapterForShioriRequest` と同一（ReceiverGhostName → プライマリへフォールバック）。
    func ghostManagerForShioriRequest(headers: [String: String]) -> GhostManager? {
        if Thread.isMainThread {
            return resolveGhostManager(headers: headers)
        }
        return DispatchQueue.main.sync { self.resolveGhostManager(headers: headers) }
    }

    /// SSTP のルーティング事前判定（ReceiverGhostName の 512/404、EXECUTE GetNames 系）に使う、
    /// 起動中ゴースト（プライマリ＋追加、プライマリが先頭）の名前。
    /// `name` は descript.txt の name（`ghostConfig` 未ロード中はフォルダ名）、`folderName` はインストールフォルダ名。
    /// 宛先は `resolveGhostManager` と同じく name / フォルダ名のどちらでも指定できる。
    /// `ghostManager` / `additionalGhosts` を読むため、メインスレッドで呼ぶこと
    /// （バックグラウンドの SSTP キューからは `LiveSstpRoutingRegistry` がメインへ同期で戻す）。
    func runningGhostRoutingNames() -> [(name: String, folderName: String)] {
        allGhostManagers.map { manager in
            let folderName = manager.ghostURL.lastPathComponent
            let configuredName = manager.ghostConfig?.name
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (name: configuredName.isEmpty ? folderName : configuredName, folderName: folderName)
        }
    }

    /// DevTools のゴースト選択値が、設定名またはインストールフォルダ名に一致するかを判定する。
    /// SSTP の ReceiverGhostName と同じ大小文字・percent encoding 規則を使う。
    static func ghostSelectionMatches(
        _ selection: String,
        configName: String?,
        folderName: String?
    ) -> Bool {
        guard let target = receiverTargetKey(headers: ["ReceiverGhostName": selection]) else {
            return false
        }
        return [configName, folderName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .contains(target)
    }

    /// DevTools のスクリプトを選択されたゴーストへ配送する。
    /// 未起動の選択ゴーストは追加ゴーストとして起動し、起動完了後にスクリプトを再生する。
    /// 完了コールバックはUI表示用の実行対象メッセージを返す。
    func runDevToolsScript(
        _ script: String,
        selectedGhostName: String?,
        completion: @escaping (String) -> Void
    ) {
        let work = { [weak self] in
            guard let self else {
                completion(NSLocalizedString("実行対象: なし（アプリデリゲート未接続）", comment: "DevTools script target missing"))
                return
            }

            let requestedName = selectedGhostName?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let target = self.devToolsGhostManager(named: requestedName) {
                target.runScript(script)
                completion(String(format: NSLocalizedString("実行対象: %@", comment: "DevTools script target"), self.devToolsDisplayName(for: target)))
                return
            }

            guard !requestedName.isEmpty else {
                completion(NSLocalizedString("実行対象: なし（ゴースト未起動）", comment: "DevTools script target missing"))
                return
            }

            guard let item = NarRegistry.shared.installedItems(ofType: "ghost")
                .first(where: { $0.name.caseInsensitiveCompare(requestedName) == .orderedSame }) else {
                completion(String(format: NSLocalizedString("実行対象: なし（ゴースト %@ が見つかりません）", comment: "DevTools script target missing"), requestedName))
                return
            }

            _ = self.launchAdditionalGhost(at: item.path) { [weak self] target, result in
                let finish = {
                    guard result.succeeded else {
                        self?.terminateAdditionalGhost(target)
                        completion(String(format: NSLocalizedString("実行対象: なし（ゴースト %@ の起動に失敗）", comment: "DevTools script target failed"), requestedName))
                        return
                    }
                    target.runScript(script)
                    completion(String(format: NSLocalizedString("実行対象: %@", comment: "DevTools script target"), self?.devToolsDisplayName(for: target) ?? requestedName))
                }
                if Thread.isMainThread {
                    finish()
                } else {
                    DispatchQueue.main.async(execute: finish)
                }
            }
        }

        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func resolveYayaAdapter(headers: [String: String]) -> YayaAdapter? {
        resolveGhostManager(headers: headers)?.yayaAdapter
    }

    private func devToolsGhostManager(named name: String) -> GhostManager? {
        guard !name.isEmpty else { return ghostManager }
        return allGhostManagers.first {
            Self.ghostSelectionMatches(
                name,
                configName: $0.ghostConfig?.name,
                folderName: $0.ghostURL.lastPathComponent
            )
        }
    }

    private func devToolsDisplayName(for manager: GhostManager) -> String {
        manager.ghostConfig?.name ?? manager.ghostURL.lastPathComponent
    }

    /// ReceiverGhostName ヘッダから照合キーを作る純関数部（テスト用に static 公開）。
    /// SSTPDispatcher のレジストリ照合に合わせて percent デコード＋小文字化する。
    /// 未指定・空白のみの場合は nil（＝プライマリゴーストへフォールバック）。
    static func receiverTargetKey(headers: [String: String]) -> String? {
        guard let receiver = headers["ReceiverGhostName"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !receiver.isEmpty else { return nil }
        return (receiver.removingPercentEncoding ?? receiver).lowercased()
    }

    private func resolveGhostManager(headers: [String: String]) -> GhostManager? {
        if let session = headers[SstpGhostTarget.sessionHeader] {
            // A recipient which exited after dispatch must not fall through to
            // the primary ghost or another installation with the same name.
            return allGhostManagers.first { $0.sstpUniqueID == session && !$0.didShutdown }
        }
        if let target = Self.receiverTargetKey(headers: headers) {
            if let gm = allGhostManagers.first(where: {
                ($0.ghostConfig?.name.lowercased() == target) ||
                ($0.ghostURL.lastPathComponent.lowercased() == target)
            }) {
                return gm
            }
        }
        return ghostManager
    }
    /// DevTools window for legacy macOS
    private var devToolsWindow: NSWindow?
    /// About window
    private var aboutWindow: NSWindow?
    private var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// SwiftUI は先頭シーン `WindowGroup("Settings")` の窓を起動時に自動で開き、前回終了時に開いていれば復元もする。
    /// メニュー・ゴーストから開く設定画面は識別子 `SettingsWindow` の独自窓なので、
    /// WindowGroup 由来（`Settings-AppWindow-N`）の窓は自動表示だけと見なして閉じてよい。
    static func isAutoOpenedSettingsWindow(identifier: String?) -> Bool {
        guard let identifier else { return false }
        return identifier.hasPrefix("Settings-AppWindow")
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        false
    }

    /// 起動直後に生成・復元される WindowGroup 由来の設定窓を閉じる。
    /// 生成タイミングが didFinishLaunching より後になるため、短時間だけ窓の表示を監視する。
    private func suppressLaunchSettingsWindows() {
        let closeAutoOpened = {
            for window in NSApplication.shared.windows where Self.isAutoOpenedSettingsWindow(identifier: window.identifier?.rawValue) {
                window.close()
            }
        }
        var observers: [NSObjectProtocol] = []
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didUpdateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let window = note.object as? NSWindow,
                      Self.isAutoOpenedSettingsWindow(identifier: window.identifier?.rawValue) else { return }
                window.close()
            })
        }
        DispatchQueue.main.async(execute: closeAutoOpened)
        // ビルド直後の初回起動など、窓の生成・復元が遅れる場合に備えて少し長めに見張る
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
            closeAutoOpened()
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }

    private func startPlugins(in directories: [URL]) {
        // プラグインを探索してロード
        let registry = PluginRegistry()
        registry.discoverAndLoad(in: directories)
        pluginRegistry = registry
        // プラグイン読み込み後にディスパッチャを開始
        let dispatcher = PluginEventDispatcher(registry: registry)
        pluginDispatcher = dispatcher
        PropertyManager.shared.invalidatePluginList()
        // EventBridge receives the target, caller and plugin ID directly from the dispatcher.
        // An empty GET reply requests the plugin's fallback script, never another GET.
        dispatcher.onFailure = { callerGhost, notifyOnly, reason, plugin, event, references in
            callerGhost?.dispatchPluginEventFailure(
                notifyOnly: notifyOnly,
                reason: reason,
                plugin: plugin,
                event: event,
                references: references
            )
        }
    }

    /// Each dispatcher owns timers, queues and charset negotiation for one
    /// generation of plugins. Never let an old timer reach a reloaded DLL.
    func reloadPlugins(in directories: [URL] = PluginRegistry.searchPaths()) {
        guard !closeAllSequenceActive, !unloadingPlugins, pluginDispatcher != nil, pluginRegistry != nil else { return }
        unloadPlugins(reload: directories)
    }

    /// Storage belongs to the plugin generation that opened it. If quit
    /// interrupts reload, wait for that unload and never start its replacement.
    func stopPluginsForTermination(whenReady: @escaping () -> Void) {
        guard pluginTerminationCompletion == nil else { return }
        pluginTerminationCompletion = whenReady
        if !unloadingPlugins { unloadPlugins(reload: nil) }
    }

    private func unloadPlugins(reload directories: [URL]?) {
        let old = pluginDispatcher
        let registry = pluginRegistry
        unloadingPlugins = true
        pluginDispatcher = nil
        pluginRegistry = nil
        PropertyManager.shared.invalidatePluginList()
        let finish = { [weak self] in
            registry?.unloadAll()
            guard let self else { return }
            self.unloadingPlugins = false
            if let completion = self.pluginTerminationCompletion {
                self.pluginTerminationCompletion = nil
                completion()
                return
            }
            guard let directories, !self.closeAllSequenceActive,
                  self.pluginDispatcher == nil, self.pluginRegistry == nil else { return }
            self.startPlugins(in: directories)
            self.notifyPluginCatalogs()
            NotificationCenter.default.post(name: .ourinPluginsDidReload, object: nil)
        }
        if let old {
            old.stop(finishPending: directories == nil, whenIdle: finish)
        } else {
            finish()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.current = self
        if BasewareUpdateHelper.runIfRequested() {
            return
        }
        if isRunningUnderTests {
            NSLog("[AppDelegate] Detected XCTest environment; skipping full app bootstrap")
            return
        }

        pendingBootRecovery = BootRecoveryMarker.beginSession()
        if let pendingBootRecovery {
            NSLog("[AppDelegate] Previous Ourin session did not terminate cleanly; OnBoot recovery is pending")
        }

        // SSP 互換の単一インスタンス: 既に稼働中の Ourin があれば、それを前面に出して自分が終了する。
        // 他の Ourin（利用者のインスタンスや XCTest ホスト）を強制終了しない。
        if ProcessKiller.hasOtherOurinInstance() {
            NSLog("Another Ourin instance is already running. Activating it and terminating.")
            ProcessKiller.activateOtherInstance()
            NSApplication.shared.terminate(nil)
            return
        }
        // Freeze approvals for the whole session, even when no DLL is used at startup.
        _ = WindowsDLLConfiguration.current

        // 前回のクラッシュ等で親を失った yaya_core だけを片付ける。
        ProcessKiller.killOrphanedYaya()

        // 共有メモリの存在で他のベースウェアが起動しているか判定（Ourin が居なければ残留とみなす）
        if FmoManager.isAnotherInstanceRunning() {
            NSLog("FMO exists but no other Ourin process was found. Reclaiming stale FMO resources.")
            FmoManager.reclaimStaleResources()
        }

        // FMO を初期化（クラッシュ後の残留セマフォ/共有メモリは自動的に上書き再作成される）
        do {
            fmo = try FmoManager()
        } catch {
            NSLog("FMO init failed: \(error)")
            NSLog("Continuing without FMO (single instance enforcement disabled)")
        }

        // READFMO（YAYA builtin）から現在の FMO スナップショットを同期的に取得できるようにする。
        // yaya_core からの host_op:"fmo" 問い合わせに対し、起動中ゴーストのレコードから
        // SSP 互換 `id.key\x01value\r\n` 文字列を構築して返す。
        YayaAdapter.fmoSnapshotProvider = { [weak self] () -> String in
            guard let self else { return "" }
            return FmoManager.buildSnapshot(records: self.collectFmoRecords())
        }

        // 旧データ（Application Support / 旧サンドボックスコンテナ）を ~/Documents/Ourin へ一度だけ移行する。
        // plugin/headline 探索や startup ghost より前に行い、各 Registry が移行後の公開フォルダを参照できるようにする。
        OurinPaths.migrateLegacyDataIfNeeded()
        if let markerURL = try? BasewareUpdateMarker.defaultURL(),
           let version = BasewareUpdateMarker.appliedVersion(at: markerURL) {
            pendingBasewareUpdateVersion = version
            pendingBasewareUpdateMarkerURL = markerURL
        }

        // 起動時に設定画面を出さない（SSP と同様、設定はメニューから開く）。
        suppressLaunchSettingsWindows()

        // 配布版の自動アップデート確認（設定「自動アップデート確認」、既定オン）。
        AppUpdater.shared.startAutomaticChecks()

        // Register handler for x-ukagaka-link scheme early
        WebHandler.shared.register()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWebHomeURL(_:)),
            name: .ourinWebHomeURLReceived,
            object: nil
        )
        UNUserNotificationCenter.current().delegate = self

        // FMO 更新通知を監視
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleFmoRefresh(_:)),
            name: .fmoNeedsRefresh,
            object: nil
        )

        startPlugins(in: PluginRegistry.searchPaths())
        // HEADLINE モジュールも探索してロード
        let hRegistry = HeadlineRegistry()
        hRegistry.discoverAndLoad()
        headlineRegistry = hRegistry
        notifyPluginCatalogs()

        // SSTP / Web / Resource からの SHIORI 要求を、稼働中のゴースト（YAYA）へ橋渡しする。
        // ネイティブ SHIORI バンドルが無い通常構成では BridgeToSHIORI のホストが nil のため、
        // このリゾルバが実ゴーストへ要求を送り、ReferenceN/Value/Status を保持した応答を返す。
        // クロージャは SSTP サーバのバックグラウンドキューから呼ばれ、宛先は呼び出し時に解決する。
        BridgeToSHIORI.liveGhostResolver = { [weak self] method, event, references, headers in
            guard let self else { return nil }
            // 宛先ランタイムはメインスレッドで解決する（ghostManager / additionalGhosts はメインで更新される）。
            guard let runtime = self.shioriRuntimeForShioriRequest(headers: headers) else { return nil }
            let headers = headers.filter { $0.key.caseInsensitiveCompare(SstpGhostTarget.sessionHeader) != .orderedSame }
            // IPC 自体は呼び出し元キュー（SSTP バックグラウンド等）で同期実行する。
            // 直列リスナーキューを長時間塞がないよう短めのタイムアウトにする。
            let res: ShioriRuntimeResponse?
            if event == "Resource", let key = references.first {
                // Resource 疑似イベント（ResourceBridge 由来）は SHIORI Resource GET（ID=リソース名）へ正規化する。
                res = runtime.request(method: "GET", id: key, headers: headers, refs: [], timeout: 2.0)
            } else {
                res = runtime.request(method: method, id: event, headers: headers, refs: references, timeout: 2.0)
            }
            guard let res, res.ok else { return nil }
            return BridgeToSHIORI.BridgeShioriResponse(status: res.status, headers: res.headers ?? [:], value: res.value)
        }

        // 外部 SSTP サーバを起動
        SstpSessionStore.shared.enablePersistence()
        SstpSessionStore.shared.loadFromDisk()
        let ext = OurinExternalServer()
        let securitySettings = ExternalServerSecuritySettings.load()
        ext.updateConfig(securitySettings.asServerConfig())
        ext.start()
        externalServer = ext

        // ユーザーが選択したゴースト、またはデフォルトのゴーストを起動
        let startupGhostKey = "OurinStartupGhost"
        if let target = Self.requestedStartupGhost(in: CommandLine.arguments) {
            runNamedGhost(name: target)
        } else if UserDefaults.standard.bool(forKey: "OurinChooseGhostAtStartup"),
                  !NarRegistry.shared.installedItems(ofType: "ghost").isEmpty {
            GhostExplorerWindow.show(startup: true)
        } else if let ghostName = UserDefaults.standard.string(forKey: startupGhostKey), !ghostName.isEmpty {
            self.runNamedGhost(name: ghostName)
        } else {
            self.installDefaultGhost()
        }
        
        // オーナードローメニューアクションの通知を監視
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOwnerDrawMenuAction(_:)),
            name: NSNotification.Name("OwnerDrawMenuAction"),
            object: nil
        )
    }
    
    @objc private func handleOwnerDrawMenuAction(_ notification: Notification) {
        guard let action = notification.userInfo?["action"] as? String else { return }
        ghostManager?.handleMenuAction(action)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Don't terminate when Settings window is closed - ghost windows should remain visible
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // アプリ全体終了では、起動中の全ゴーストへ OnCloseAll を送り、各応答スクリプト
        // （お別れトーク、末尾 \- を含む）を再生してから終了する（UKADOC）。
        if isRunningUnderTests { return .terminateNow }
        if closeAllSequenceActive {
            return .terminateLater
        }
        guard !allGhostManagers.isEmpty else {
            guard pluginDispatcher != nil || pluginRegistry != nil || unloadingPlugins else {
                return .terminateNow
            }
            closeAllSequenceActive = true
            finishCloseAllSequence()
            return .terminateLater
        }
        // Snapshot the primary and additional ghosts before OnCloseAll removes them.
        GhostExplorerCatalog.rememberRunning(allGhostManagers.map(\.ghostURL))
        let reason = basewareUpdateTerminationRequested ? "update" : "user"
        let eventID = basewareUpdateTerminationRequested ? EventID.OnClose.rawValue : EventID.OnCloseAll.rawValue
        if beginCloseAllSequence(reason: reason, eventID: eventID) {
            return .terminateLater
        }
        return .terminateNow
    }

    /// ステージ済みベースウェア更新の helper を起動した後、通常の終了シーケンスへ移る。
    /// helper は親プロセスの終了を待つため、ここで直接アプリバンドルを変更しない。
    func beginBasewareUpdateShutdown(version: String) {
        let begin = {
            guard !self.basewareUpdateTerminationRequested else { return }
            self.basewareUpdateTerminationRequested = true
            EventBridge.shared.request(
                .OnBasewareUpdating,
                params: EventReferenceTable.params(forEvent: EventID.OnBasewareUpdating.rawValue,
                                                   refs: ["version": version])
            )
            NSApplication.shared.terminate(nil)
        }
        if Thread.isMainThread {
            begin()
        } else {
            DispatchQueue.main.async(execute: begin)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // XCTest ホストは起動時に本体の bootstrap を省略している。終了時だけ本体用の
        // 後始末（ProcessKiller による yaya_core の後始末、起動回復マーカー消去）を
        // 走らせると、利用者が起動中の Ourin の起動回復状態などを乱してしまう。
        if isRunningUnderTests {
            return
        }
        BootRecoveryMarker.clearSession()
        NotificationCenter.default.removeObserver(self, name: .ourinWebHomeURLReceived, object: nil)
        NotificationCenter.default.removeObserver(self, name: .fmoNeedsRefresh, object: nil)
        // 終了時に共有メモリとセマフォを開放
        fmo?.cleanup()
        if pluginDispatcher != nil || pluginRegistry != nil { stopPluginsForTermination {} }
        headlineRegistry?.unloadAll()
        eventBridge?.stop()
        externalServer?.stop()
        // ゴーストをシャットダウン（追加ゴースト→プライマリ）
        terminateAllAdditionalGhosts()
        ghostManager?.shutdown()
        shioriRuntimeCache.removeAll()
        SSTPOwnershipRegistry.shared.removeAll()
        // 念のため自分の yaya_core と孤児だけを掃除する（他の Ourin の SHIORI には触れない）
        ProcessKiller.killOwnAndOrphanedYaya()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        let info = response.notification.request.content.userInfo
        guard (info["ourinTrayBalloon"] as? String) == "1" else { return }
        if let pluginOrigin = info["ourinPluginOrigin"] as? String,
           pluginDispatcher?.forwardSelection(
               id: "OnTrayBalloonClick",
               refs: [response.notification.request.identifier, (info["title"] as? String) ?? "", (info["message"] as? String) ?? ""],
               notify: false,
               toPluginID: pluginOrigin,
               sender: (info["ourinGhostName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
           ) == true {
            return
        }
        EventBridge.shared.notify(.OnTrayBalloonClick, refs: [
            "identifier": response.notification.request.identifier,
            "title": (info["title"] as? String) ?? "",
            "message": (info["message"] as? String) ?? ""
        ])
    }

    func application(_ app: NSApplication, openFiles filenames: [String]) {
        let all = filenames.map(URL.init(fileURLWithPath:))
        importNiseHarunaDistributions(in: all)
        let urls = all.filter { ["nar", "zip"].contains($0.pathExtension.lowercased()) }
        installNars(at: urls)
        app.reply(toOpenOrPrint: NSApplication.DelegateReply.success)
    }

    func application(_ app: NSApplication, open urls: [URL]) {
        importNiseHarunaDistributions(in: urls)
        installNars(at: urls.filter { ["nar", "zip"].contains($0.pathExtension.lowercased()) })
    }

    /// 開かれたものが偽春菜期の配布物のフォルダ（`sakura.exe` のあるフォルダ）なら、
    /// ゴーストとして取り込んで起動する。取り込み済みならそのまま起動する。
    private func importNiseHarunaDistributions(in urls: [URL]) {
        for url in urls where url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard NiseHarunaDistribution(root: url) != nil else { continue }
            do {
                let ghosts = try OurinPaths.baseDirectory().appendingPathComponent("ghost", isDirectory: true)
                let ghostURL: URL
                do {
                    ghostURL = try NiseHarunaGhostInstaller.install(from: url, intoGhostsDirectory: ghosts)
                    NSLog("[NiseHaruna] Imported \(url.path) to \(ghostURL.path)")
                } catch NiseHarunaGhostInstaller.InstallError.alreadyInstalled(let existing) {
                    NSLog("[NiseHaruna] Already imported at \(existing.path); running it")
                    // 写しから作る派生物（descript、サーフェス、バルーン）だけ作り直す。写しと利用者の設定は変えない。
                    if NiseHarunaGhostInstaller.distributionRoot(inGhost: existing) != nil {
                        try NiseHarunaGhostInstaller.materialize(ghostURL: existing)
                    }
                    ghostURL = existing
                }
                runGhost(at: ghostURL)
            } catch {
                NSLog("[NiseHaruna] Import failed for \(url.path): \(error)")
                NSApp.presentAlert(style: .warning,
                                   title: NSLocalizedString("Import failed", comment: "Alert title when a legacy ghost folder could not be imported"),
                                   text: error.localizedDescription)
            }
            return
        }
    }

    @objc private func handleFmoRefresh(_ notification: Notification) {
        refreshFmo()
    }

    @objc private func handleWebHomeURL(_ notification: Notification) {
        guard let urlString = notification.userInfo?["url"] as? String,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            NSLog("[WebHandler] Ignored invalid homeurl notification")
            return
        }

        ResourceManager().homeurl = urlString
        ghostManager?.resourceManager.homeurl = urlString
        ghostManager?.ghostConfig?.homeurl = urlString
        ghostManager?.checkGhostUpdate(options: ["web-homeurl"])
        NSLog("[WebHandler] Applied homeurl from web link: \(urlString)")
    }

    /// Install bundled sakura.nar and run it if present
    func installDefaultGhost() {
        // 既に sakura が導入済みなら再インストールせず起動する。
        if let ghost = NarRegistry.shared.installedItems(ofType: "ghost").first(where: { $0.name == "sakura" }) {
            NSLog("[installDefaultGhost] sakura already installed at \(ghost.path.path); running it")
            runGhost(at: ghost.path)
            return
        }

        if let url = Bundle.main.url(forResource: "sakura", withExtension: "nar") {
            NSLog("[installDefaultGhost] Found sakura.nar at: \(url.path)")
            installNar(at: url)
        } else {
            NSLog("[installDefaultGhost] Bundled sakura.nar not found and sakura not installed")
        }
    }

    static func requestedStartupGhost(in arguments: [String]) -> String? {
        var options = arguments.dropFirst().makeIterator()
        while let item = options.next(), item != "--" {
            let name: String
            if item == "--ghost" {
                guard let next = options.next(), !next.hasPrefix("--") else { return nil }
                name = next
            } else if item.hasPrefix("--ghost=") {
                name = String(item.dropFirst("--ghost=".count))
            } else { continue }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    func runNamedGhost(name: String) {
        guard let ghost = NarRegistry.shared.ghost(matching: name) else {
            NSLog("Could not find ghost named \(name)")
            DispatchQueue.main.async {
                let title = NSLocalizedString("Ghost not found", comment: "Alert title when ghost is missing")
                let format = NSLocalizedString("The ghost '%@' could not be found. It may have been moved or deleted.", comment: "Alert body when ghost is missing")
                let text = String(format: format, name)
                NSApp.presentAlert(style: .critical, title: title, text: text)
            }
            return
        }
        runGhost(at: ghost.path)
    }

    private func installNar(at url: URL) {
        installNars(at: [url])
    }

    /// 複数 NAR の D&D/関連付けを順番に処理し、全件成功時だけ OnInstallCompleteAll を最後に送る。
    private func installNars(at urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSLog("[installNar] Installing NAR files: \(urls.map(\.path))")
        // 起動中ゴーストがある場合は、SHIORI 経由のインストールと同じ
        // accept／reroute／failure／completion イベント経路を使う。
        let eventManager = ghostManager ?? additionalGhosts.first
        DispatchQueue.global(qos: .userInitiated).async {
            var installed: [(url: URL, result: NarInstallResult)] = []
            var failures: [(url: URL, error: Error, eventAlreadySent: Bool)] = []
            var refusals: [URL] = []
            for url in urls {
                if let eventManager {
                    switch eventManager.installNarFile(url) {
                    case .installed(let result):
                        installed.append((url, result))
                        NSLog("[installNar] Installed to: \(result.target.path)")
                    case .refused:
                        refusals.append(url)
                        NSLog("[installNar] Install refused for \(url.path)")
                    case .failed(let error):
                        failures.append((url, error, true))
                        NSLog("[installNar] Install failed for \(url.path): \(error)")
                    }
                } else {
                    // 起動中の SHIORI がまだない初期インストールでは、イベントの
                    // 宛先がないため従来の直接インストールを使う。
                    EventBridge.shared.notifyCustom("OnInstallBegin", params: [:])
                    do {
                        let result = try self.narInstaller.installWithResult(fromNar: url)
                        installed.append((url, result))
                        NSLog("[installNar] Installed to: \(result.target.path)")
                    } catch {
                        failures.append((url, error, false))
                        NSLog("[installNar] Install failed for \(url.path): \(error)")
                    }
                }
            }

            DispatchQueue.main.async {
                if eventManager == nil {
                    for item in installed {
                        EventBridge.shared.notifyCustom("OnInstallComplete", refs: [
                            "identifier": item.result.objects.first?.identifier ?? "",
                            "name": item.result.objects.first?.name ?? ""
                        ])
                    }
                }

                // UKADOC: 複数 NAR がすべて成功した場合のみ、各 Complete/Ex の後に一度発火する。
                // 既存のゴーストを runGhost で置き換える前に、元の受信先へ送る。
                if urls.count > 1, failures.isEmpty, refusals.isEmpty, !installed.isEmpty {
                    let separator = String(UnicodeScalar(1))
                    let objects = installed.flatMap { $0.result.objects }
                    let refs = [
                        "identifiers": objects.map(\.identifier).joined(separator: separator),
                        "names": objects.map(\.name).joined(separator: separator),
                        "paths": objects.map(\.path).joined(separator: separator)
                    ]
                    if let eventManager {
                        _ = EventBridge.shared.notifyCustom("OnInstallCompleteAll", refs: refs, to: eventManager)
                    } else {
                        EventBridge.shared.notifyCustom("OnInstallCompleteAll", refs: refs)
                    }
                }

                for item in installed {
                    self.notifyInstallComplete(for: item.result)
                    if item.result.manifest.type.lowercased() == "ghost" {
                        NSLog("[installNar] Running ghost at: \(item.result.target.path)")
                        self.runGhost(at: item.result.target)
                    }
                }

                self.notifyPluginCatalogs()
                for item in failures {
                    let reason = (eventManager?.installFailureReason(item.error)) ?? "unsupported"
                    if !item.eventAlreadySent {
                        if let eventManager {
                            _ = EventBridge.shared.notifyCustom("OnInstallFailure", refs: ["reason": reason], to: eventManager)
                        } else {
                            EventBridge.shared.notifyCustom("OnInstallFailure", refs: ["reason": reason])
                        }
                    }
                    let title = NSLocalizedString("Install failed", comment: "Alert title for install failure")
                    NSApp.presentAlert(style: .critical, title: title, text: String(describing: item.error))
                }
                if !refusals.isEmpty {
                    let title = NSLocalizedString("Install refused", comment: "Install refusal alert title")
                    let names = refusals.map(\.lastPathComponent).joined(separator: ", ")
                    NSApp.presentAlert(style: .informational, title: title, text: names)
                }
                for item in installed {
                    let title = NSLocalizedString("Installed", comment: "Alert title for installed file")
                    let fmt = NSLocalizedString("Installed: %@", comment: "Alert body for installed file")
                    let text = String(format: fmt, item.url.lastPathComponent)
                    NSApp.presentAlert(style: .informational, title: title, text: text)
                }
            }
        }
    }

    private func notifyPluginCatalogs() {
        guard let dispatcher = pluginDispatcher else { return }
        dispatcher.notifyInstalledPlugin()
        // *pathlist は SSP の「フォルダ設定」と同じく格納フォルダ（個々の設置物ではない）の絶対パスを送る。
        let storageFolder = { (name: String) -> [String] in
            (try? OurinPaths.subdirectory(name)).map { [$0.path] } ?? []
        }
        var pluginFolders: [String] = []
        for path in storageFolder("plugin") + PluginRegistry.searchPaths().map({ $0.standardizedFileURL.path })
        where FileManager.default.fileExists(atPath: path) && !pluginFolders.contains(path) {
            pluginFolders.append(path)
        }
        dispatcher.notifyPluginPathList(paths: pluginFolders)
        dispatcher.notifyCalendarSkinPathList(paths: CalendarRegistry.shared.installedSkins().map { $0.path.path })
        dispatcher.notifyCalendarPluginPathList(paths: CalendarRegistry.shared.installedPlugins().map { $0.path.path })

        let ghosts = NarRegistry.shared.installedItems(ofType: "ghost")
        var ghostNames: [String] = []
        var sakuraNames: [String] = []
        var keroNames: [String] = []
        for ghost in ghosts {
            ghostNames.append(ghost.name)
            let root = ghost.path.appendingPathComponent("ghost/master", isDirectory: true)
            if let config = GhostConfiguration.load(from: root) {
                sakuraNames.append(config.sakuraName)
                keroNames.append(config.keroName ?? "")
            } else {
                sakuraNames.append("")
                keroNames.append("")
            }
        }
        dispatcher.notifyInstalledGhostName(names0: ghostNames, names1: sakuraNames, names2: keroNames)
        dispatcher.notifyGhostPathList(paths: storageFolder("ghost"))

        let balloons = NarRegistry.shared.installedItems(ofType: "balloon")
        dispatcher.notifyInstalledBalloonName(names: balloons.map { $0.name })
        dispatcher.notifyBalloonPathList(paths: storageFolder("balloon"))

        dispatcher.notifyHeadlinePathList(paths: storageFolder("headline"))
    }

    private func notifyInstallComplete(for result: NarInstallResult) {
        pluginDispatcher?.onInstallComplete(objects: result.objects)
    }

    /// 起動中の全ゴースト（プライマリ＋追加）から FmoGhostRecord を収集する。
    /// 複数ゴースト同時実行時は各ゴーストが固有FMO IDを持つ1レコードを占める。
    func collectFmoRecords() -> [FmoGhostRecord] {
        var records: [FmoGhostRecord] = []
        var ownershipEntries: [SSTPOwnershipRegistry.Entry] = []
        for gm in allGhostManagers {
            guard let config = gm.ghostConfig else { continue }
            var record = FmoGhostRecord()
            record.id = gm.fmoID
            record.name = config.sakuraName
            record.keroname = config.keroName ?? ""
            record.path = gm.ghostURL.path
            record.shell = gm.activeShellName
            record.balloon = gm.balloonConfig?.name ?? ""
            record.sakuraSurface = gm.characterViewModels[0]?.currentSurfaceID ?? 0
            record.keroSurface = gm.characterViewModels[1]?.currentSurfaceID ?? 10

            // 標準 SSP/UKADOC FMO フィールド
            record.fullname = config.name
            record.ghostname = config.name
            record.ghostpath = gm.ghostURL.path
            var moduleState = FmoModuleState()
            moduleState.shiori = gm.shioriRuntime?.isLoaded == true ? .running : .critical
            if gm.ghostMakotoTranslator != nil {
                moduleState.ghostMakoto = .running
            }
            if gm.shellMakotoTranslator != nil {
                moduleState.shellMakoto = .running
            }
            record.moduleState = moduleState.value

            // ウィンドウ識別子: 実ウィンドウ番号（NSWindow.windowNumber, 安定・一意・非ゼロ）を優先。
            // ウィンドウが未生成・未表示で番号が取れない場合はゴーストパス由来の安定ハッシュで代替する。
            // ハッシュは各スコープにスコープ番号を加味し、ゴースト間・スコープ間で衝突しないようにする。
            func stableID(forScope scope: Int) -> Int {
                if let n = gm.characterWindows[scope]?.windowNumber, n != 0 {
                    return n
                }
                // 安定ハッシュ（負値や 0 を避けるため絶対値+1）
                var hasher = Hasher()
                hasher.combine(gm.ghostURL.standardizedFileURL.path)
                hasher.combine(scope)
                let h = hasher.finalize()
                return abs(h % 0x7FFF_FFFF) + 1
            }

            record.hwnd = stableID(forScope: 0)
            record.kerohwnd = stableID(forScope: 1)

            // hwndlist: このゴーストの全キャラクターウィンドウ識別子をスコープ順で並べる。
            // 実ウィンドウが存在するスコープのみ列挙し、無ければ sakura/kero の安定 ID を使う。
            if !gm.characterWindows.isEmpty {
                record.hwndList = gm.characterWindows
                    .sorted(by: { $0.key < $1.key })
                    .map { String(stableID(forScope: $0.key)) }
                    .joined(separator: ",")
            } else {
                record.hwndList = "\(record.hwnd),\(record.kerohwnd)"
            }

            records.append(record)
            ownershipEntries.append(.init(
                targetKeys: [config.name, config.sakuraName, gm.ghostURL.lastPathComponent],
                ids: [gm.sstpUniqueID, gm.fmoID]
            ))
        }
        SSTPOwnershipRegistry.shared.replaceEntries(ownershipEntries)
        return records
    }

    /// FMO 共有メモリを現在のゴースト状態で更新する
    func refreshFmo() {
        guard let fmo else { return }
        let records = collectFmoRecords()
        fmo.writeSnapshot(records: records)
    }

    func runGhost(at root: URL, bootRequest: GhostBootRequest? = nil) {
        NSLog("[runGhost] Starting ghost from: \(root.path)")
        // If a ghost is already running, shut it down first.
        if let existingManager = self.ghostManager {
            NSLog("[runGhost] Shutting down existing ghost")
            if let cached = existingManager.shutdown(preserveRuntimeForCache: true) {
                shioriRuntimeCache.store(runtime: cached.runtime, context: cached.context)
            }
            self.ghostManager = nil
        }

        // Create and start the new ghost manager.
        NSLog("[runGhost] Creating GhostManager for: \(root.path)")
        let newManager = GhostManager(ghostURL: root)
        self.ghostManager = newManager
        updateRunningGhosts()
        let bootRecovery = pendingBootRecovery
        pendingBootRecovery = nil
        NSLog("[runGhost] Starting GhostManager")
        newManager.start(bootRequest: bootRequest, bootRecovery: bootRecovery) { [weak self] manager, result in
            guard result.succeeded, let self else { return }
            PropertyManager.shared.recordGhostUse(manager)
            guard let version = self.pendingBasewareUpdateVersion else { return }
            EventBridge.shared.request(
                .OnBasewareUpdated,
                params: EventReferenceTable.params(forEvent: EventID.OnBasewareUpdated.rawValue,
                                                   refs: ["version": version])
            )
            if let markerURL = self.pendingBasewareUpdateMarkerURL {
                BasewareUpdateMarker.remove(at: markerURL)
            }
            self.pendingBasewareUpdateVersion = nil
            self.pendingBasewareUpdateMarkerURL = nil
        }
    }

    /// 主ゴースト名を異常終了マーカーへ記録する。追加ゴーストは上書きしない。
    func recordActiveGhostForCrashRecovery(name: String, manager: GhostManager) {
        let record = {
            guard self.ghostManager === manager else { return }
            BootRecoveryMarker.recordActiveGhost(name: name)
        }
        if Thread.isMainThread {
            record()
        } else {
            DispatchQueue.main.async(execute: record)
        }
    }

    // MARK: - Multiple concurrent ghosts

    /// 追加ゴーストを同時起動する（プライマリは置き換えない）。
    /// EventBridge は各ゴーストを個別セッションとして登録し、NOTIFY を全ゴーストへ配信する。
    /// SSTP は ReceiverGhostName で対象を絞り込める。
    /// - Returns: 起動した GhostManager（既に同一パスが起動中なら既存を返す）
    @discardableResult
    func launchAdditionalGhost(
        at root: URL,
        bootRequest: GhostBootRequest? = nil,
        completion: ((GhostManager, GhostBootResult) -> Void)? = nil
    ) -> GhostManager {
        if let existing = allGhostManagers.first(where: { $0.ghostURL.standardizedFileURL == root.standardizedFileURL }) {
            NSLog("[launchAdditionalGhost] already running: \(root.lastPathComponent)")
            if let bootRequest, let completion {
                existing.requestLifecycleEvent(bootRequest, completion: completion)
            }
            return existing
        }
        NSLog("[launchAdditionalGhost] launching: \(root.path)")
        let manager = GhostManager(ghostURL: root)
        additionalGhosts.append(manager)
        updateRunningGhosts()
        manager.start(bootRequest: bootRequest) { manager, result in
            if result.succeeded { PropertyManager.shared.recordGhostUse(manager) }
            completion?(manager, result)
        }
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
        return manager
    }

    /// インストール済みゴースト名から追加ゴーストを起動する。
    @discardableResult
    func launchAdditionalGhost(
        named name: String,
        bootRequest: GhostBootRequest? = nil,
        completion: ((GhostManager, GhostBootResult) -> Void)? = nil
    ) -> GhostManager? {
        guard let item = NarRegistry.shared.ghost(matching: name) else {
            NSLog("[launchAdditionalGhost] not found: \(name)")
            return nil
        }
        return launchAdditionalGhost(at: item.path, bootRequest: bootRequest, completion: completion)
    }

    /// ゴースト切替完了後に、切替先をプライマリへ昇格し、切替元を終了する。
    /// 追加ゴーストの単なる起動と異なり、主ゴーストの所有権をここで一度だけ入れ替える。
    @discardableResult
    func completeGhostSwitch(from source: GhostManager, to target: GhostManager) -> Bool {
        guard source !== target, allGhostManagers.contains(where: { $0 === target }) else { return false }

        let sourceWasPrimary = ghostManager === source
        let sourceIndex = additionalGhosts.firstIndex(where: { $0 === source })
        guard sourceWasPrimary || sourceIndex != nil else { return false }

        if let targetIndex = additionalGhosts.firstIndex(where: { $0 === target }) {
            additionalGhosts.remove(at: targetIndex)
        }

        if sourceWasPrimary {
            ghostManager = target
        } else {
            // targetIndex の削除で source の添字がずれる可能性があるため、参照で再取得する。
            if let sourceIndex = additionalGhosts.firstIndex(where: { $0 === source }) {
                additionalGhosts.remove(at: sourceIndex)
            } else {
                return false
            }
        }

        source.shutdown()
        updateRunningGhosts()
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
        return true
    }

    /// 追加ゴーストを終了する（プライマリは対象外）。
    func terminateAdditionalGhost(_ manager: GhostManager) {
        guard let idx = additionalGhosts.firstIndex(where: { $0 === manager }) else { return }
        additionalGhosts.remove(at: idx)
        manager.shutdown()
        updateRunningGhosts()
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
    }

    /// すべての追加ゴーストを終了する。
    func terminateAllAdditionalGhosts() {
        let managers = additionalGhosts
        additionalGhosts.removeAll()
        for m in managers { m.shutdown() }
        updateRunningGhosts()
        NotificationCenter.default.post(name: .fmoNeedsRefresh, object: nil)
    }

    /// アプリケーション終了時に全ゴーストの OnCloseAll 応答を集約する。
    /// 各 GhostManager は応答の再生完了後に1回だけ完了コールバックを呼ぶため、
    /// 1体の応答が空でも、別ゴーストの再生中にアプリを終了しない。
    @discardableResult
    private func beginCloseAllSequence(reason: String, eventID: String = EventID.OnCloseAll.rawValue) -> Bool {
        guard !closeAllSequenceActive else { return false }
        let managers = allGhostManagers
        guard !managers.isEmpty else { return false }

        closeAllSequenceActive = true
        pendingCloseAllManagers = Set(managers.map(ObjectIdentifier.init))
        for manager in managers {
            let started = manager.beginCloseSequence(
                eventID: eventID,
                reason: reason,
                completion: { [weak self, weak manager] in
                    self?.closeAllManagerDidFinish(manager)
                }
            )
            if !started {
                pendingCloseAllManagers.remove(ObjectIdentifier(manager))
            }
        }
        if pendingCloseAllManagers.isEmpty {
            finishCloseAllSequence()
        }
        return true
    }

    private func closeAllManagerDidFinish(_ manager: GhostManager?) {
        guard closeAllSequenceActive, let manager else { return }
        pendingCloseAllManagers.remove(ObjectIdentifier(manager))
        if pendingCloseAllManagers.isEmpty {
            finishCloseAllSequence()
        }
    }

    private func finishCloseAllSequence() {
        guard closeAllSequenceActive, pluginTerminationCompletion == nil else { return }
        pendingCloseAllManagers.removeAll()
        // 応答スクリプトをすべて再生し終えた後でだけ、ランタイムを破棄する。
        let primary = ghostManager
        terminateAllAdditionalGhosts()
        primary?.shutdown()
        stopPluginsForTermination { [weak self] in
            // Even if every plugin was idle, return .terminateLater before
            // replying. The main run loop remains available for pending dialogs.
            DispatchQueue.main.async {
                self?.closeAllSequenceActive = false
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
    }

    /// Show DevTools window on macOS < 13
    func showDevTools() {
        if devToolsWindow == nil {
            let controller = NSHostingController(rootView: DevToolsView())
            let win = NSWindow(contentViewController: controller)
            win.setContentSize(NSSize(width: 700, height: 500))
            win.title = NSLocalizedString("DevTools", comment: "DevTools window title")
            devToolsWindow = win
        }
        devToolsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Show About window
    func showAboutWindow() {
        if aboutWindow == nil {
            let controller = NSHostingController(rootView: AboutView())
            let win = NSWindow(contentViewController: controller)
            win.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            win.isReleasedWhenClosed = false
            win.center()
            win.setContentSize(NSSize(width: 520, height: 280))
            win.title = NSLocalizedString("About Ourin", comment: "About window title")
            aboutWindow = win
        }
        aboutWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let devToolsReload = Notification.Name("devToolsReload")
    static let ourinPluginsDidReload = Notification.Name("ourinPluginsDidReload")
    static let fmoNeedsRefresh = Notification.Name("fmoNeedsRefresh")
}

private extension NSApplication {
    func presentAlert(style: NSAlert.Style, title: String, text: String) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}
