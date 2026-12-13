import AppKit
import SwiftUI

/// The close button, Esc, settings and the programmatic show/hide command
/// all use the same preference. Stopping observers is not a user close.
final class DictationPalette: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = DictationPalette()
    static let visibilityKey = "OurinDictationPaletteVisible"

    private let defaults: UserDefaults
    private var panel: NSPanel?
    private weak var manager: GhostManager?
    @Published private(set) var recipient = ""
    @Published private(set) var menu = DictationMenu(items: [])
    @Published private(set) var status = ""

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var visible: Bool { panel?.isVisible == true }
    var restoresOnLaunch: Bool { defaults.bool(forKey: Self.visibilityKey) }

    func rememberVisibility(_ visible: Bool) {
        defaults.set(visible, forKey: Self.visibilityKey)
    }

    func toggle(for ghost: GhostManager) {
        showPalette(!visible, for: ghost)
    }

    func showPalette(_ show: Bool, for ghost: GhostManager? = nil) {
        guard show else {
            if let panel { panel.close() } else { rememberVisibility(false) }
            return
        }
        if panel == nil {
            let window = SpeechPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 440),
                                     styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
            window.title = "音声認識"
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.isFloatingPanel = true
            window.isRestorable = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: PaletteView(model: self))
            window.center()
            window.setFrameAutosaveName("OurinDictationPalette")
            panel = window
        }
        bind(ghost ?? AppDelegate.resolve()?.ghostManager)
        panel?.makeKeyAndOrderFront(nil)
        rememberVisibility(true)
        SpeechObserver.shared.paletteVisibilityChanged(true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        panel = nil
        rememberVisibility(false)
        bind(nil)
        SpeechObserver.shared.paletteVisibilityChanged(false)
    }

    private func bind(_ ghost: GhostManager?) {
        manager = ghost
        recipient = ghost?.ghostConfig?.name ?? ""
        menu = DictationMenu(items: ghost?.baseMenuItems() ?? [])
    }

    func updateStatus(_ value: String) {
        guard visible else { return }
        if manager == nil || manager?.didShutdown == true || recipient != (manager?.ghostConfig?.name ?? "") {
            if let current = AppDelegate.resolve()?.ghostManager, !current.didShutdown {
                bind(current)
            } else if manager != nil || !recipient.isEmpty {
                bind(nil)
            }
        }
        if status != value { status = value }
    }

    func recognize(_ text: String) {
        guard visible else { return }
        let key = DictationMenu.key(text)
        if menu.section == nil, let app = AppDelegate.resolve(), !key.isEmpty {
            let ghosts = [app.ghostManager].compactMap { $0 } + app.additionalGhosts
            let matches = ghosts.filter { ghost in
                guard !ghost.didShutdown, let config = ghost.ghostConfig else { return false }
                return [config.name, config.sakuraName, config.keroName ?? ""].contains {
                    DictationMenu.key($0) == key
                }
            }
            if matches.count == 1 { bind(matches[0]); return }
        }
        guard manager?.didShutdown == false else { return }
        menu.recognize(text)
    }

    func select(_ index: Int?) {
        menu.select(index)
    }

    func confirm(_ row: DictationMenu.Row) {
        guard visible, let manager, !manager.didShutdown, menu.visibleRows.contains(row) else { return }
        // Nothing from the transcript is interpolated into a command.
        menu.select(nil)
        if row.action.hasPrefix("call_ghost:") {
            let value = String(row.action.dropFirst("call_ghost:".count))
            manager.callGhost(named: value.removingPercentEncoding ?? value, options: [])
        } else {
            manager.handleMenuAction(row.action)
        }
    }
}

private final class SpeechPanel: NSPanel {
    override func cancelOperation(_ sender: Any?) { close() }
}

private struct PaletteView: View {
    @ObservedObject var model: DictationPalette

    var body: some View {
        let menu = model.menu
        return VStack(alignment: .leading, spacing: 10) {
            Text(model.recipient.isEmpty ? "会話相手なし" : "会話相手　" + model.recipient).font(.headline)
            Text(model.status == "available" ? "音声認識を利用できます" : "音声認識を利用できません。設定と権限を確認してください。")
                .font(.caption).foregroundColor(.secondary)
            Divider()
            if let section = menu.section {
                HStack {
                    Text(menu.sections[section].title).bold()
                    Spacer()
                    Button("キャンセル") { model.select(nil) }
                }
                Text("項目名か番号を話すと候補を示します。実行するには項目をクリックしてください。").font(.caption)
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(Array(menu.visibleRows.indices), id: \.self) { index in
                            let row = menu.sections[section].rows[index]
                            Button {
                                model.confirm(row)
                            } label: {
                                HStack {
                                    Text(String(index % 10 + 1)).font(.body.monospacedDigit())
                                    Text(verbatim: row.title)
                                    Spacer()
                                    if menu.candidate == index { Image(systemName: "checkmark") }
                                }
                                .contentShape(Rectangle())
                            }
                        }
                    }
                }
                HStack {
                    Button("前へ") { model.recognize("前へ") }.disabled(menu.page == 0)
                    Spacer()
                    Text("\(menu.page + 1) / \(menu.pageCount)")
                    Spacer()
                    Button("次へ") { model.recognize("次へ") }.disabled(menu.page + 1 >= menu.pageCount)
                }
            } else {
                Text("お願い").bold()
                Text("「メニュー」に続けて項目名を話すか、項目名だけを話してください。").font(.caption)
                ForEach(menu.sections.indices, id: \.self) { index in
                    Button(menu.sections[index].phrase) { model.select(index) }
                }
                Spacer()
            }
            Divider()
            Text("閉じると認識を停止します。開いたまま終了すると次回も開きます。").font(.caption)
        }
        .padding()
        .frame(width: 340, height: 440)
    }
}
