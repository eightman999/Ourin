import AppKit
import Combine
import SwiftUI

struct GhostExplorerEntry: Identifiable {
    let path: URL
    let name: String
    private let searchable: [String]

    static func folded(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "ja_JP"))
        return folded.applyingTransform(.hiraganaToKatakana, reverse: false) ?? folded
    }

    func matches(_ words: [String]) -> Bool {
        words.allSatisfy { word in searchable.contains { $0.contains(word) } }
    }

    // NarPackageItem.id は走査ごとに変わり、表示名は複数のゴーストで重複し得る。
    var id: String { path.standardizedFileURL.path }

    init(item: NarPackageItem) {
        path = item.path
        let master = item.path.appendingPathComponent("ghost/master", isDirectory: true)
        let config = GhostConfiguration.load(from: master)
        let title = config?.name ?? ""
        name = title.isEmpty ? item.name : title
        let fields: [String?] = [name, config?.craftman, config?.craftmanw, path.standardizedFileURL.path,
                                 config?.sakuraName, config?.keroName]
        searchable = fields.compactMap { $0 }.map(Self.folded)
    }
}

struct GhostExplorerCatalog {
    private static let key = "OurinGhostExplorerFavorites"
    private let defaults: UserDefaults
    private(set) var entries: [GhostExplorerEntry] = []
    private(set) var favorites: Set<String>
    private static let filterKey = "OurinGhostExplorerFavoritesOnly"
    private static let previousKey = "OurinPreviousGhostPaths"
    let startup: Bool
    let previous: [String]
    var query = ""
    var favoritesOnly: Bool {
        didSet { defaults.set(favoritesOnly, forKey: Self.filterKey) }
    }

    init(defaults: UserDefaults = .standard, startup: Bool = false) {
        self.defaults = defaults
        self.startup = startup
        favorites = Set(defaults.stringArray(forKey: Self.key) ?? [])
        favoritesOnly = defaults.bool(forKey: Self.filterKey)
        previous = startup ? defaults.stringArray(forKey: Self.previousKey) ?? [] : []
    }

    static func rememberRunning(_ paths: [URL], defaults: UserDefaults = .standard) {
        guard !paths.isEmpty else { return }
        defaults.set(paths.map { $0.standardizedFileURL.path }, forKey: previousKey)
    }

    struct Group: Identifiable {
        let title: String
        let entries: [GhostExplorerEntry]
        var id: String { title }
    }

    var groups: [Group] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map { GhostExplorerEntry.folded(String($0)) }
        let matches = words.isEmpty ? entries : entries.filter { $0.matches(words) }
        let main = favoritesOnly ? matches.filter { favorites.contains($0.id) } : matches
        var result = main.isEmpty ? [] : [Group(title: "", entries: main)]
        guard startup && favoritesOnly else { return result }
        let prior = Set(previous)
        let others = matches.filter { !favorites.contains($0.id) }
        let recent = others.filter { prior.contains($0.id) }
        if !recent.isEmpty { result.append(Group(title: "前回起動", entries: recent)) }
        if main.isEmpty {
            let fallback = others.filter { !prior.contains($0.id) }
            if !fallback.isEmpty { result.append(Group(title: "ハート以外", entries: fallback)) }
        }
        return result
    }

    var visible: [GhostExplorerEntry] { groups.flatMap(\.entries) }

    var initialSelection: Set<String> {
        let shown = visible
        let restored = Set(previous).intersection(shown.map(\.id))
        if !restored.isEmpty { return restored }
        let preferred = defaults.string(forKey: "OurinStartupGhost")
        let first = shown.first { $0.path.lastPathComponent == preferred } ?? shown.first
        return Set(first.map { [$0.id] } ?? [])
    }

    // Only visible, still installed paths can be launched. Preserve the
    // previous primary when several ghosts are selected.
    func launchPaths(selection: Set<String>, installed: [NarPackageItem]) -> [URL] {
        let valid = Set(installed.filter { $0.type == "ghost" }.map { $0.path.standardizedFileURL.path })
        let selected = visible.filter { selection.contains($0.id) && valid.contains($0.id) }
        var byID = Dictionary(selected.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
        let ordered = previous.compactMap { byID.removeValue(forKey: $0) }
        return ordered + selected.compactMap { byID.removeValue(forKey: $0.id) }
    }

    mutating func reload(_ items: [NarPackageItem]) {
        entries = items.filter { $0.type == "ghost" }.map(GhostExplorerEntry.init(item:)).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    mutating func toggle(_ entry: GhostExplorerEntry) {
        if !favorites.insert(entry.id).inserted { favorites.remove(entry.id) }
        defaults.set(favorites.sorted(), forKey: Self.key)
    }
}

private struct FavoriteHeartStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.8 : 1)
            .background(Circle().fill(Color.pink.opacity(configuration.isPressed ? 0.2 : 0)))
    }
}

// SwiftUI FocusState is unavailable on macOS 11. Keep the native search
// field and the table in this window's responder chain; no global key hooks.
private extension NSView {
    func descendant<T: NSView>(_ type: T.Type) -> T? {
        if let view = self as? T { return view }
        for child in subviews {
            if let view = child.descendant(type) { return view }
        }
        return nil
    }
}

final class GhostExplorerPanel: NSWindow {
    var cancelStartup: (() -> Void)?

    override func close() {
        let cancel = cancelStartup
        cancelStartup = nil
        super.close()
        cancel?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.charactersIgnoringModifiers?.lowercased() == "f",
           modifiers == .control || modifiers == .command,
           let field = contentView?.descendant(NSSearchField.self) {
            makeFirstResponder(field)
            field.selectText(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

struct GhostSearchField: NSViewRepresentable {
    @Binding var query: String

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        let query: Binding<String>
        init(_ query: Binding<String>) { self.query = query }

        @objc func apply(_ field: NSSearchField) { query.wrappedValue = field.stringValue }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard let field = control as? NSSearchField, !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.cancelOperation(_:)) {
                if field.stringValue.isEmpty {
                    field.window?.performClose(nil)
                } else {
                    field.stringValue = ""
                    apply(field)
                }
                return true
            }
            if command == #selector(NSResponder.insertNewline(_:)) {
                apply(field)
                DispatchQueue.main.async { [weak field] in
                    guard let window = field?.window else { return }
                    window.makeFirstResponder(window.contentView?.descendant(NSTableView.self))
                }
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($query) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "名前・作者・パスで絞り込み"
        field.identifier = .init("GhostExplorerSearch")
        field.sendsSearchStringImmediately = false
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.apply(_:))
        field.stringValue = query
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        // Do not overwrite marked text or a pending debounced search action.
        if field.currentEditor() == nil && field.stringValue != query { field.stringValue = query }
    }
}

private struct GhostExplorerView: View {
    @State private var catalog: GhostExplorerCatalog
    @State private var running: Set<String> = []
    @State private var selection: Set<String> = []

    private let installedItems: () -> [NarPackageItem]
    private let start: ([URL]) -> Void

    init(startup: Bool, defaults: UserDefaults, installedItems: @escaping () -> [NarPackageItem],
         start: @escaping ([URL]) -> Void) {
        _catalog = State(initialValue: GhostExplorerCatalog(defaults: defaults, startup: startup))
        self.installedItems = installedItems
        self.start = start
    }

    var body: some View {
        let groups = catalog.groups
        let visible = groups.flatMap(\.entries)
        VStack(spacing: 0) {
            HStack {
                Text("\(visible.count) 件").foregroundColor(.secondary)
                Spacer()
                Button("Finderで開く") {
                    if let base = try? NarRegistry.shared.baseDirectory() {
                        NSWorkspace.shared.open(base.appendingPathComponent("ghost", isDirectory: true))
                    }
                }
                if !catalog.startup { Button("再読み込み") { reload() } }
            }
            .padding(12)
            Divider()
            List(selection: $selection) {
                ForEach(groups) { group in
                    if group.title.isEmpty {
                        ForEach(group.entries) { entry in row(entry).tag(entry.id) }
                    } else {
                        Section(header: HStack { Text(group.title); Rectangle().frame(height: 1) }
                            .foregroundColor(.secondary)) {
                            ForEach(group.entries) { entry in row(entry).tag(entry.id) }
                        }
                    }
                }
            }
            .overlay(Group {
                if visible.isEmpty {
                    Text(catalog.entries.isEmpty ? "インストール済みのゴーストはありません" :
                            (catalog.query.isEmpty ? "お気に入りはありません" : "該当するゴーストはありません"))
                        .foregroundColor(.secondary)
                }
            })
            Divider()
            HStack {
                Toggle("♥ のみ", isOn: $catalog.favoritesOnly)
                GhostSearchField(query: $catalog.query)
                    .frame(minWidth: 140, idealWidth: 240, maxWidth: 320, minHeight: 24)
                    .help("空白で複数の語を指定できます。Ctrl+F で検索、Esc でクリア、Enter で一覧へ移動します。")
                Spacer()
                Button("閉じる") { GhostExplorerWindow.close() }
                if catalog.startup {
                    Button("実行") { launchSelection() }
                        .disabled(!visible.contains { selection.contains($0.id) })
                }
            }
            .padding(12)
        }
        .frame(minWidth: 470, minHeight: 280)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if !catalog.startup, (note.object as? NSWindow)?.identifier?.rawValue == "GhostExplorerWindow" { reload() }
        }
        .onAppear {
            reload()
            if catalog.startup { selection = catalog.initialSelection }
        }
        .onReceive(NotificationCenter.default.publisher(for: .fmoNeedsRefresh).receive(on: RunLoop.main)) { _ in
            refreshRunning()
        }
    }

    private func launchSelection() {
        let paths = catalog.launchPaths(selection: selection, installed: installedItems())
        guard !paths.isEmpty else { reload(); return }
        start(paths)
    }

    private func row(_ entry: GhostExplorerEntry) -> some View {
        let favorite = catalog.favorites.contains(entry.id)
        let action = favorite ? "お気に入りから外す" : "お気に入りに追加"
        let active = running.contains(entry.id)
        return HStack(spacing: 10) {
            Button { catalog.toggle(entry) } label: {
                Image(systemName: favorite ? "heart.fill" : "heart")
                    .foregroundColor(favorite ? .pink : .secondary)
            }
            .buttonStyle(FavoriteHeartStyle())
            .accessibility(label: Text("\(entry.name)を\(action)"))
            .help(action)
            Text(verbatim: entry.name)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { reveal(entry) } label: {
                Label(entry.path.lastPathComponent, systemImage: "folder")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(BorderlessButtonStyle())
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(entry.id)
            if !catalog.startup {
                Button(active ? "起動中" : "起動") { launch(entry) }
                    .buttonStyle(BorderedButtonStyle())
                    .disabled(active)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button(action) { catalog.toggle(entry) }
            Button("Finderに表示") { reveal(entry) }
            if !catalog.startup { Button("起動") { launch(entry) }.disabled(active) }
        }
    }

    private func reload() {
        catalog.reload(installedItems())
        refreshRunning()
    }

    private func refreshRunning() {
        guard !catalog.startup else { return }
        running = Set(AppDelegate.resolve()?.allGhostManagers.map { $0.ghostURL.standardizedFileURL.path } ?? [])
    }

    private func reveal(_ entry: GhostExplorerEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([entry.path])
    }

    private func launch(_ entry: GhostExplorerEntry) {
        guard let app = AppDelegate.resolve(),
              installedItems().contains(where: {
                  $0.path.standardizedFileURL.path == entry.id
              }) else {
            reload()
            return
        }
        refreshRunning()
        guard !running.contains(entry.id) else { return }
        if app.ghostManager == nil {
            app.runGhost(at: entry.path)
        } else {
            app.launchAdditionalGhost(at: entry.path)
        }
        refreshRunning()
    }
}

@MainActor enum GhostExplorerWindow {
    private static var window: GhostExplorerPanel?

    static func close() { window?.performClose(nil) }

    static func start(_ paths: [URL]) {
        guard let window, window.cancelStartup != nil, let app = AppDelegate.resolve() else { return }
        window.cancelStartup = nil
        window.close()
        self.window = nil
        for path in paths {
            if app.ghostManager == nil { app.runGhost(at: path) }
            else { app.launchAdditionalGhost(at: path) }
        }
    }

    static func makePanel(startup: Bool, defaults: UserDefaults, installedItems: @escaping () -> [NarPackageItem],
                          start: @escaping ([URL]) -> Void) -> GhostExplorerPanel {
        let view = GhostExplorerView(startup: startup, defaults: defaults, installedItems: installedItems, start: start)
        let win = GhostExplorerPanel(contentViewController: NSHostingController(rootView: view))
        win.title = startup ? "起動するゴーストを選択" : "ゴーストエクスプローラ"
        win.identifier = NSUserInterfaceItemIdentifier("GhostExplorerWindow")
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.isReleasedWhenClosed = false
        win.setContentSize(NSSize(width: 620, height: 420))
        return win
    }

    static func show(startup: Bool = false) {
        if window == nil {
            let win = makePanel(startup: startup, defaults: .standard, installedItems: {
                NarRegistry.shared.installedItems(ofType: "ghost")
            }, start: start)
            if startup {
                win.cancelStartup = { NSApp.terminate(nil) }
            }
            win.center()
            window = win
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
