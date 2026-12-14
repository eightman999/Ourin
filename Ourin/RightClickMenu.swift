import SwiftUI
import AppKit

// メニューバーからもゴースト操作を行える補助メニュー。

/// 右クリックメニュー UI の SwiftUI 実装（メニューバーエクストラ用）
@available(macOS 11.0, *)
struct RightClickMenu: View {
    private var ghostManager: GhostManager? {
        AppDelegate.resolve()?.ghostManager
    }

    var body: some View {
        Group {
            // ゴースト切り替え
            ghostSubmenu

            // シェル切り替え
            shellSubmenu

            // バルーン切り替え
            balloonSubmenu

            // 着せ替え
            dressupSubmenu

            // プラグイン
            pluginSubmenu

            Divider()

            // 情報
            Button("情報(I)") {
                ghostManager?.handleMenuAction("menu_ghost_info")
            }

            // 話しかける
            Button("話しかける(T)") {
                ghostManager?.handleMenuAction("menu_communicate")
            }

            Divider()

            // 再読み込み
            Button("再読み込み(R)") {
                ghostManager?.handleMenuAction("menu_reload")
            }

            Button("NARを読み込む...") {
                selectAndLoadNAR()
            }

            Divider()

            Button("設定(O)") {
                ghostManager?.handleMenuAction("menu_settings")
            }

            Button("DevTools") {
                AppDelegate.resolve()?.showDevTools()
            }

            Button("アップデートを確認...") {
                AppUpdater.shared.checkForUpdates(userInitiated: true)
            }

            Divider()

            Button("終了(Q)") { NSApplication.shared.terminate(nil) }
        }
    }

    // MARK: - Ghost Submenu

    @ViewBuilder
    private var ghostSubmenu: some View {
        let ghosts = NarRegistry.shared.installedItems(ofType: "ghost").map(\.name).sorted()
        if !ghosts.isEmpty {
            Menu("ゴースト(G)") {
                ForEach(ghosts, id: \.self) { ghost in
                    let isCurrent = ghost == ghostManager?.ghostConfig?.name
                    Button {
                        ghostManager?.handleMenuAction("switch_ghost:\(percentEncode(ghost))")
                    } label: {
                        Text("\(isCurrent ? "● " : "")\(ghost)")
                    }
                }
            }
        }
    }

    // MARK: - Shell Submenu

    @ViewBuilder
    private var shellSubmenu: some View {
        if let manager = ghostManager {
            let shellRoot = manager.ghostURL.appendingPathComponent("shell", isDirectory: true)
            let shells = shellNames(in: shellRoot)
            if shells.count > 1 {
                Menu("シェル(S)") {
                    ForEach(shells, id: \.self) { shell in
                        let isCurrent = shell == manager.activeShellName
                        Button {
                            manager.handleMenuAction("switch_shell:\(percentEncode(shell))")
                        } label: {
                            Text("\(isCurrent ? "● " : "")\(shell)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Balloon Submenu

    @ViewBuilder
    private var balloonSubmenu: some View {
        let balloons = NarRegistry.shared.installedItems(ofType: "balloon").map(\.name).sorted()
        if !balloons.isEmpty {
            Menu("バルーン(B)") {
                ForEach(balloons, id: \.self) { balloon in
                    Button {
                        ghostManager?.handleMenuAction("switch_balloon:\(percentEncode(balloon))")
                    } label: {
                        Text(balloon)
                    }
                }
            }
        }
    }

    // MARK: - Dressup Submenu

    @ViewBuilder
    private var dressupSubmenu: some View {
        if let manager = ghostManager {
            let scope = manager.currentScope
            let entries = manager.dressupMenuEntries(for: scope)
            if !entries.isEmpty {
                Menu("着せ替え(D)") {
                    ForEach(entries, id: \.bindGroupID) { entry in
                        let enabled = manager.isDressupBindGroupEnabled(scope: scope, bindGroupID: entry.bindGroupID)
                        Button {
                            manager.toggleDressupBindGroup(scope: scope, bindGroupID: entry.bindGroupID)
                        } label: {
                            if let image = manager.dressupThumbnailImage(for: entry) {
                                Label {
                                    Text("\(enabled ? "✓ " : "")\(entry.category) / \(entry.part)")
                                } icon: {
                                    Image(nsImage: image)
                                        .resizable()
                                        .frame(width: 16, height: 16)
                                }
                            } else {
                                Text("\(enabled ? "✓ " : "")\(entry.category) / \(entry.part)")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Plugin Submenu

    @ViewBuilder
    private var pluginSubmenu: some View {
        let entries = AppDelegate.resolve()?.pluginRegistry?.pluginMenuEntries() ?? []
        Menu("プラグイン(P)") {
            Button("プラグインを探す・管理…") { PluginBrowserWindow.show() }
            if !entries.isEmpty { Divider() }
            ForEach(entries, id: \.actionIdentifier) { entry in
                Button(entry.title) {
                    ghostManager?.handleMenuAction(entry.actionIdentifier)
                }
                .disabled(!entry.canDispatchRequests)
            }
        }
    }

    // MARK: - Helpers

    private func selectAndLoadNAR() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        // フォルダは、偽春菜期の配布物（sakura.exe のあるフォルダ）を取り込むために選べるようにする。
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.init(filenameExtension: "nar")].compactMap { $0 }
        panel.title = NSLocalizedString("NARファイルを選択", comment: "NAR open panel title")
        panel.message = NSLocalizedString("読み込むNARファイルを選択してください", comment: "NAR open panel message")

        panel.begin { response in
            if response == .OK, let url = panel.url {
                NSApp.delegate?.application?(NSApp, openFiles: [url.path])
            }
        }
    }

    private func shellNames(in root: URL) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter(\.hasDirectoryPath).map(\.lastPathComponent).sorted()
    }

    private func percentEncode(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
