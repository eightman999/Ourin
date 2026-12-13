//
//  ContentView.swift
//  MacUkagaka
//
//  Created by eightman on 2025/07/26.
//

import SwiftUI
import AppKit
import OSLog
import ServiceManagement
import Network
import Speech

enum HeadlineBalloonSelection {
    /// Picker の初期値を、@State 更新前の古い配列ではなく実データから決める。
    static func initialGhost(current: String, installed: [String]) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if installed.contains(trimmed) {
            return trimmed
        }
        return installed.first ?? ""
    }
}

struct ContentView: View {
    enum Section: String, CaseIterable, Identifiable {
        case general = "General"
        case advanced = "詳細設定"
        case shioriResource = "SHIORI Resource"
        case plugins = "プラグインを探す・管理"
        case pluginsEvents = "Plugins & Events"
        case windowsDLL = "Windows DLL"
        case external = "External"
        case headline = "Headline / Balloon"
        case narInstall = "NAR Install"
        case logging = "Logging & Diagnostics"
        case network = "Network"

        var id: String { rawValue }

        var localized: LocalizedStringKey {
            LocalizedStringKey(rawValue)
        }
    }

    @State private var selection: Section? = .general
    @State private var runningTask: Task<Void, Never>? = nil

    private let logger = CompatLogger(subsystem: "jp.ourin.devtools", category: "ui")

    var body: some View {
        NavigationView {
            List(selection: $selection) {
                ForEach(Section.allCases) { section in
                    Text(section.localized)
                        .tag(section)
                }
            }
            .listStyle(SidebarListStyle())
            .frame(minWidth: 200)

            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(ToolbarModifierIfAvailable(
            reload: reload,
            start: startSelectedGhost,
            export: exportDiagnostics
        ))
        .onReceive(NotificationCenter.default.publisher(for: .devToolsReload)) { _ in
            reload()
        }
    }

    @ViewBuilder
    private var detailView: some View {
        switch selection {
        case .general:
            GeneralSettingsView()
        case .advanced:
            AdvancedSettingsView()
        case .shioriResource:
            ShioriResourceView()
        case .plugins:
            PluginBrowserView()
        case .pluginsEvents:
            PluginEventView()
        case .windowsDLL:
            WindowsDLLSettingsView()
        case .external:
            ExternalEventsView()
        case .headline:
            HeadlineBalloonView()
        case .narInstall:
            NarInstallView()
        case .logging:
            LoggingDiagnosticsView()
        case .network:
            NetworkStatusView()
        case .none:
            Text("Select a section")
        }
    }

    private func reload() {
        logger.info("reload triggered")
        ResourceBridge.shared.invalidateAll()
        AppDelegate.resolve()?.reloadPlugins()
    }

    private func startSelectedGhost() {
        let startupGhostKey = "OurinStartupGhost"
        if let ghostName = UserDefaults.standard.string(forKey: startupGhostKey), !ghostName.isEmpty {
            logger.info("starting selected ghost: \(ghostName)")
            if let delegate = AppDelegate.resolve() {
                delegate.runNamedGhost(name: ghostName)
            }
        } else {
            logger.info("no selected ghost, starting default")
            if let delegate = AppDelegate.resolve() {
                delegate.installDefaultGhost()
            }
        }
    }

    private func exportDiagnostics() {
        logger.info("export diagnostics")

        if #available(macOS 11.0, *) {
            let since = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
            // OSLogStore 取得はメインをブロックするためバックグラウンドで実行する。
            DispatchQueue.global(qos: .userInitiated).async {
                let logStore = LogStore()
                let entries = logStore.fetchLogEntries(subsystem: "jp.ourin.devtools", category: "", level: .undefined, since: since)

                var logText = "Ourin Diagnostics Log - Exported at \(Date())\n\n"
                logText += "Found \(entries.count) entries in the last 24 hours for subsystem 'jp.ourin.devtools'.\n\n"

                for entry in entries {
                    logText += "[\(entry.timestamp)] [\(entry.level.uppercased())] [\(entry.category)] \(entry.message)\n"
                }

                let url = FileManager.default.temporaryDirectory.appendingPathComponent("OurinDiagnostics.txt")
                do {
                    try logText.write(to: url, atomically: true, encoding: .utf8)
                    DispatchQueue.main.async {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                        self.logger.info("Diagnostics exported to \(url.path)")
                    }
                } catch {
                    self.logger.error("Failed to write diagnostics file: \(error.localizedDescription)")
                }
            }
        } else {
            // Fallback for older macOS versions
            let format = NSLocalizedString("Diagnostics exported at %@", comment: "Diagnostics export message")
            let text = String(format: format, Date().description)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("OurinDiagnostics.txt")
            try? text.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

// MARK: - Conditional toolbar modifier for macOS 11.0+
private struct ToolbarModifierIfAvailable: ViewModifier {
    var reload: () -> Void
    var start: () -> Void
    var export: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button(action: reload) {
                    Image(systemName: "arrow.clockwise")
                }.help(Text("Reload"))

                Button(action: start) {
                    Image(systemName: "play.fill")
                }.help(Text("Start"))

                Button(action: export) {
                    Image(systemName: "square.and.arrow.up")
                }.help(Text("Export"))
            }
        }
    }
}

#Preview {
    ContentView()
}

// MARK: - SHIORI Resource Viewer

fileprivate struct ShioriResourceView: View {
    // Data model for a table row
    fileprivate struct ResourceItem: Identifiable {
        let id = UUID()
        let key: String
        var value: String? // Value from SHIORI
        var overlay: String // User-defined overlay
        var effectiveValue: String { overlay.isEmpty ? (value ?? "") : overlay }
        var lastFetched: Date
    }

    // Filter categories for the segmented control
    fileprivate enum ResourceFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case shiori = "SHIORI"
        case ghost = "Ghost"
        case menu = "Menu"
        case colors = "Colors"
        case update = "Update"
        var id: String { rawValue }
    }

    // Sort field selector
    private enum SortField: String, CaseIterable, Identifiable {
        case key = "Key"
        case value = "Value"
        case effective = "Effective"
        case lastFetched = "Last Fetched"
        var id: String { rawValue }
    }

    @State private var items: [ResourceItem] = []
    @State private var filter: ResourceFilter = .all
    @State private var selection: ResourceItem.ID?
    @State private var overlayStore: [String: String] = [:]
    @State private var didRestoreOverlays = false
    @State private var searchText: String = ""
    @State private var sortField: SortField = .key
    @State private var sortAscending: Bool = true
    @State private var showOnlyOverridden: Bool = false

    private var displayedItems: [ResourceItem] {
        // 1) Category filter
        var arr: [ResourceItem]
        if filter == .all {
            arr = items
        } else {
            arr = items.filter { item in
                let key = item.key.lowercased()
                switch filter {
                case .all: return true
                case .shiori: return key.hasPrefix("version") || key.hasPrefix("shiori.") || key.hasPrefix("name") || key.hasPrefix("craftman")
                case .ghost: return key.hasPrefix("ghost.") || key.hasPrefix("shell.")
                case .menu: return key.hasPrefix("menu.")
                case .colors: return key.contains(".color")
                case .update: return key.hasPrefix("update.")
                }
            }
        }
        // 2) Overridden only
        if showOnlyOverridden {
            arr = arr.filter { !$0.overlay.isEmpty }
        }
        // 3) Search
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            arr = arr.filter { item in
                item.key.lowercased().contains(q) ||
                (item.value ?? "").lowercased().contains(q) ||
                item.effectiveValue.lowercased().contains(q)
            }
        }
        // 4) Sort
        arr.sort { lhs, rhs in
            let cmp: ComparisonResult
            switch sortField {
            case .key:
                cmp = lhs.key.localizedCaseInsensitiveCompare(rhs.key)
            case .value:
                cmp = (lhs.value ?? "").localizedCaseInsensitiveCompare(rhs.value ?? "")
            case .effective:
                cmp = lhs.effectiveValue.localizedCaseInsensitiveCompare(rhs.effectiveValue)
            case .lastFetched:
                cmp = lhs.lastFetched.compare(rhs.lastFetched)
            }
            return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
        return arr
    }
    
    private var selectedItem: ResourceItem? {
        guard let selection = selection else { return nil }
        return items.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toolBar
            Divider()
            HSplitView {
                resourceTable
                previewPane
            }
        }
        .onAppear(perform: loadResources)
    }

    private var toolBar: some View {
        HStack(spacing: 12) {
            Picker("Filter", selection: $filter) {
                ForEach(ResourceFilter.allCases) { f in Text(LocalizedStringKey(f.rawValue)).tag(f) }
            }
            .pickerStyle(SegmentedPickerStyle())
            .frame(maxWidth: 420)

            Toggle("Overridden only", isOn: $showOnlyOverridden).toggleStyle(.switch)

            Spacer(minLength: 8)

            // Sort controls (compact)
            Picker("Sort", selection: $sortField) {
                ForEach(SortField.allCases) { f in Text(LocalizedStringKey(f.rawValue)).tag(f) }
            }.frame(width: 140)
            Toggle("Asc", isOn: $sortAscending).frame(width: 60)

            // Search
            if #available(macOS 12.0, *) {
                TextField("Search…", text: $searchText)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .frame(width: 220)
            } else {
                TextField("Search…", text: $searchText).frame(width: 220)
            }

            Button(action: loadResources) { Label("Reload", systemImage: "arrow.clockwise") }
            Button(action: applyOverlay) { Label("Apply", systemImage: "checkmark.circle") }
                .help("実行中ゴーストの ResourceBridge に反映し、次回起動にも引き継ぎます")
            Button(action: clearOverlay) { Label("Clear", systemImage: "xmark.circle") }
            Text("Overlay: 実行中ゴーストへ適用")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var resourceTable: some View {
        if #available(macOS 12.0, *) {
            Table(displayedItems, selection: $selection) {
                TableColumn("Key") { item in
                    Text(item.key)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .width(min: 180, ideal: 220)

                TableColumn("Value (read-only)") { item in
                    Text(item.value ?? "N/A")
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .width(min: 180, ideal: 240)

                TableColumn("Overlay (Ourin)") { item in
                    if let index = items.firstIndex(where: { $0.id == item.id }) {
                        TextField("Override", text: $items[index].overlay)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(applyOverlay)
                    } else {
                        Text("")
                    }
                }
                .width(min: 180, ideal: 220)

                TableColumn("Effective") { item in
                    HStack(spacing: 6) {
                        Text(item.effectiveValue)
                            .font(item.overlay.isEmpty ? .body : .body.bold())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if !item.overlay.isEmpty {
                            Text("Overridden")
                                .font(.caption2)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15))
                                .cornerRadius(6)
                        }
                    }
                }
                .width(min: 200, ideal: 260)

                TableColumn("Last Fetched") { item in
                    Text(item.lastFetched, style: .time)
                        .foregroundColor(.secondary)
                }
                .width(min: 100, ideal: 120)
            }
            .frame(minWidth: 800)
            .contextMenu { contextMenu }
        } else {
            List(displayedItems, selection: $selection) { item in
                HStack {
                    Text(item.key).font(.system(.body, design: .monospaced)).frame(width: 160, alignment: .leading)
                    Text(item.effectiveValue).lineLimit(1)
                    Spacer()
                }
            }.contextMenu { contextMenu }
        }
    }

    @ViewBuilder
    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let item = selectedItem {
                Text("Preview for \(item.key)").font(.headline).padding(.bottom, 5)
                if item.key.lowercased().contains(".color.") {
                    colorPreview(forKey: item.key)
                } else if item.key.lowercased().hasSuffix(".caption") {
                    menuCaptionPreview(forKey: item.key)
                } else if let url = urlIfPath(from: item.effectiveValue) {
                    imagePreview(from: url)
                } else {
                    Text("No preview available.").foregroundColor(.secondary)
                }
                Spacer()
            } else {
                Text("Select an item to see a preview.").foregroundColor(.secondary)
            }
        }.padding()
    }
    
    @ViewBuilder
    private func colorPreview(forKey key: String) -> some View {
        let baseKey = key.components(separatedBy: ".color.")[0] + ".color"
        let r = Int(items.first { $0.key == "\(baseKey).r" }?.effectiveValue ?? "0") ?? 0
        let g = Int(items.first { $0.key == "\(baseKey).g" }?.effectiveValue ?? "0") ?? 0
        let b = Int(items.first { $0.key == "\(baseKey).b" }?.effectiveValue ?? "0") ?? 0
        let color = Color(NSColor(red: Double(r)/255.0, green: Double(g)/255.0, blue: Double(b)/255.0, alpha: 1.0))
        
        VStack(alignment: .leading) {
            Text("Color Preview (\(baseKey))")
            Rectangle().fill(color).frame(width: 100, height: 100).border(Color.primary, width: 1)
            Text("R: \(r), G: \(g), B: \(b)")
        }
    }
    
    private func menuCaptionPreview(forKey key: String) -> some View {
        guard let item = items.first(where: { $0.key == key }) else {
            return AnyView(Text("Item not found"))
        }
        
        let caption = item.effectiveValue
        var displayCaption = caption
        var shortcut: Character?
        if let amp = caption.firstIndex(of: "&"), caption.index(after: amp) < caption.endIndex {
            shortcut = caption[caption.index(after: amp)]
            displayCaption.remove(at: amp)
        }
        let visibleKey = key.replacingOccurrences(of: ".caption", with: ".visible")
        let visibleStr = items.first(where: { $0.key == visibleKey })?.effectiveValue.lowercased()
        let visible = ["1", "true", "on"].contains(visibleStr ?? "")

        return AnyView(VStack(alignment: .leading) {
            Text("Menu Item Preview")
            Text("Caption: \(displayCaption)")
            Text("Shortcut: \(shortcut.map(String.init) ?? NSLocalizedString("None", comment: "No shortcut"))")
            (visible ? Text("Visible: Yes") : Text("Visible: No"))
        })
    }
    
    private func urlIfPath(from path: String) -> URL? {
        if ["png", "jpg", "jpeg", "gif", "bmp"].contains(path.split(separator: ".").last?.lowercased() ?? "") {
            return URL(fileURLWithPath: path)
        }
        return nil
    }
    
    @ViewBuilder
    private func imagePreview(from url: URL) -> some View {
        VStack(alignment: .leading) {
            Text("Bitmap Preview")
            if url.isFileURL, let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: 200, maxHeight: 200).border(Color.secondary)
            } else {
                Text("Preview not available.")
            }
        }
    }

    private func loadResources() {
        let keys = [
            "version", "name", "craftman", "shiori.version", "ghost.name", "shell.name",
            "menu.background.color.r", "menu.background.color.g", "menu.background.color.b",
            "menu.foreground.color.r", "menu.foreground.color.g", "menu.foreground.color.b",
            "menu.item1.caption", "menu.item1.visible", "update.url", "ghostpath", "shellpath", "homeurl"
        ]
        restoreOverlaysIfNeeded()
        ResourceBridge.shared.invalidate(keys: keys)
        let now = Date()
        self.items = keys.map { key in
            ResourceItem(key: key, value: ResourceBridge.shared.get(key), overlay: overlayStore[key] ?? "", lastFetched: now)
        }
    }
    
    private func applyOverlay() {
        for item in items {
            if !item.overlay.isEmpty {
                overlayStore[item.key] = item.overlay
                ResourceBridge.shared.set(item.key, value: item.overlay)
            } else {
                overlayStore.removeValue(forKey: item.key)
                ResourceBridge.shared.clearOverride(item.key)
            }
        }
        persistOverlays()
        ResourceBridge.shared.invalidateAll()
    }
    
    private func clearOverlay() {
        for index in items.indices {
            items[index].overlay = ""
            ResourceBridge.shared.clearOverride(items[index].key)
        }
        overlayStore.removeAll()
        persistOverlays()
        ResourceBridge.shared.invalidateAll()
    }

    private func restoreOverlaysIfNeeded() {
        guard !didRestoreOverlays else { return }
        didRestoreOverlays = true
        guard let saved = UserDefaults.standard.dictionary(forKey: "OurinDevToolsResourceOverlays") as? [String: String] else {
            return
        }
        overlayStore = saved
        for (key, value) in saved {
            ResourceBridge.shared.set(key, value: value)
        }
    }

    private func persistOverlays() {
        if overlayStore.isEmpty {
            UserDefaults.standard.removeObject(forKey: "OurinDevToolsResourceOverlays")
        } else {
            UserDefaults.standard.set(overlayStore, forKey: "OurinDevToolsResourceOverlays")
        }
    }
}

// MARK: - Context Menu for copy
fileprivate extension ShioriResourceView {
    @ViewBuilder
    var contextMenu: some View {
        Button("Copy key") {
            if let item = selectedItem { NSPasteboard.general.setString(item.key, forType: .string) }
        }
        Button("Copy value") {
            if let item = selectedItem { NSPasteboard.general.setString(item.value ?? "", forType: .string) }
        }
        Button("Copy effective") {
            if let item = selectedItem { NSPasteboard.general.setString(item.effectiveValue, forType: .string) }
        }
    }
}

// MARK: - General Settings View

fileprivate struct GeneralSettingsView: View {
    @State private var dataFolderPath = ""
    @State private var defaultEncoding = "UTF-8"
    @State private var acceptCP932 = true
    @State private var autoStart = false
    @State private var autoUpdate = true
    @State private var detectOffscreen = true
    @State private var detectOverlap = true
    @State private var rosettaStatus = "Unknown"
    @State private var startupGhost = ""
    @State private var chooseGhostAtStartup = false
    @State private var availableGhosts: [String] = []
    @State private var logOutputPath = ""
    @State private var enableFileLogging = false
    @State private var speechRecognitionStatus = NSLocalizedString("未確認", comment: "Speech recognition status before checking")

    private let logger = CompatLogger(subsystem: "jp.ourin.devtools", category: "settings")
    private let startupGhostKey = "OurinStartupGhost"
    private let chooseGhostKey = "OurinChooseGhostAtStartup"
    private let logOutputPathKey = "OurinLogOutputPath"
    private let enableFileLoggingKey = "OurinEnableFileLogging"
    private let acceptCP932Key = "OurinAcceptCP932"
    private let defaultEncodingKey = "OurinDefaultEncoding"

    /// macOS 13未満ではSMAppServiceが使えないため自動起動トグルを無効化する
    private var autoStartAvailable: Bool {
        if #available(macOS 13.0, *) { return true }
        return false
    }
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Group {
                    Text("基本設定").font(.headline)
                    HStack(alignment: .top) {
                        Text("データフォルダ:")
                            .frame(minWidth: 100, alignment: .trailing)
                        // 基準フォルダ（~/Documents/Ourin）は固定。表示のみ・編集不可。
                        TextField("パス", text: $dataFolderPath)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .disabled(true)
                        Button("Finderで開く") {
                            openDataFolderInFinder()
                        }
                    }

                    HStack(alignment: .top) {
                        Text("文字コード:")
                            .frame(minWidth: 100, alignment: .trailing)
                        Picker("文字コード", selection: $defaultEncoding) {
                            Text("UTF-8").tag("UTF-8")
                            Text("Shift_JIS").tag("Shift_JIS")
                        }
                        .pickerStyle(MenuPickerStyle())
                        .frame(minWidth: 100)

                        Toggle("CP932 受理", isOn: $acceptCP932)
                        Spacer()
                    }

                    HStack(alignment: .top) {
                        Text("Rosetta互換:")
                            .frame(minWidth: 100, alignment: .trailing)
                        Text(rosettaStatus)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                }
            
                Group {
                    Text("システム設定").font(.headline)
                    Toggle("自動起動", isOn: $autoStart)
                        .disabled(!autoStartAvailable)
                        .help(autoStartAvailable ? Text(verbatim: "") : Text("macOS 13以降で利用可能です"))
                    if !autoStartAvailable {
                        Text("自動起動はmacOS 13以降で利用可能です")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.leading, 100)
                    }
                    HStack {
                        Toggle("自動アップデート確認", isOn: $autoUpdate)
                        Button("今すぐ確認") {
                            AppUpdater.shared.checkForUpdates(userInitiated: true)
                        }
                    }
                    Text("1日1回、新しい版を確認します。署名を確かめてから置き換えて再起動します。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.leading, 100)
                    HStack(alignment: .top) {
                        Text("起動ゴースト:")
                            .frame(minWidth: 100, alignment: .trailing)
                        Picker("起動ゴースト", selection: $startupGhost) {
                            ForEach(availableGhosts, id: \.self) { ghost in
                                Text(ghost).tag(ghost)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(MenuPickerStyle())
                        .frame(minWidth: 150)
                        Button("ゴースト一覧…") { GhostExplorerWindow.show() }
                        Spacer()
                    }
                    Toggle("ゴーストを起動時に選択する", isOn: $chooseGhostAtStartup)
                }

                Group {
                    Text("キャラクターの位置判定").font(.headline)
                    Toggle("画面からの見切れを判定する", isOn: $detectOffscreen)
                    Toggle("キャラクター同士の重なりを判定する", isOn: $detectOverlap)
                    Text("判定をオフにしても、ゴーストが移動中の通知を指定した場合は、そのゴーストにだけ通知します。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Group {
                    Text("音声認識").font(.headline)
                    HStack(alignment: .top) {
                        Text("権限状態:")
                            .frame(minWidth: 100, alignment: .trailing)
                        Text(speechRecognitionStatus)
                            .foregroundColor(.secondary)
                        Button("音声認識を許可") {
                            SpeechObserver.shared.requestSpeechAuthorization()
                        }
                        .disabled(SFSpeechRecognizer.authorizationStatus() != .notDetermined)
                        Spacer()
                    }
                    Text("起動時には権限を要求しません。必要な場合だけ、このボタンからmacOSの確認を開始します。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.leading, 100)
                    SpeechControls()
                }

                Group {
                    Text("ログ設定").font(.headline)
                    Toggle("ファイルへのログ出力を有効化", isOn: $enableFileLogging)
                    HStack(alignment: .top) {
                        Text("ログ出力先:")
                            .frame(minWidth: 100, alignment: .trailing)
                        TextField("パス", text: $logOutputPath)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .disabled(!enableFileLogging)
                        Button("参照...") {
                            selectLogOutputPath()
                        }
                        .disabled(!enableFileLogging)
                    }
                    Text("ログはシステムログと同時にファイルにも出力されます")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.leading, 100)
                }

                Group {
                    Text("操作").font(.headline)
                    HStack {
                        Button("設定を保存") {
                            saveSettings()
                        }
                        .buttonStyle(DefaultButtonStyle())

                        Button("デフォルトに戻す") {
                            resetToDefaults()
                        }
                        .buttonStyle(BorderedButtonStyle())

                        Spacer()
                    }
                }
            }
            .padding()
        }
        .onAppear(perform: loadSettings)
        .onReceive(NotificationCenter.default.publisher(
            for: SpeechObserver.authorizationStatusDidChangeNotification
        )) { _ in
            refreshSpeechRecognitionStatus()
        }
    }
    
    private func loadSettings() {
        // データフォルダパスを取得
        if let url = try? OurinPaths.baseDirectory() {
            dataFolderPath = url.path
        }

        // Rosetta状態を確認
        checkRosettaStatus()
        refreshSpeechRecognitionStatus()

        // "OurinGeneralSettings" 辞書から一般設定を読み戻す
        if let settings = UserDefaults.standard.dictionary(forKey: "OurinGeneralSettings") {
            if let saved = settings["defaultEncoding"] as? String {
                defaultEncoding = saved
            }
            if let saved = settings["acceptCP932"] as? Bool {
                acceptCP932 = saved
            }
            if let saved = settings["autoStart"] as? Bool {
                autoStart = saved
            }
            if let saved = settings["autoUpdate"] as? Bool {
                autoUpdate = saved
            }
        }

        chooseGhostAtStartup = UserDefaults.standard.bool(forKey: chooseGhostKey)
        detectOffscreen = !UserDefaults.standard.bool(forKey: "ghost.nomikire")
        detectOverlap = !UserDefaults.standard.bool(forKey: "ghost.nokasanari")

        // 自動起動はSMAppServiceの実状態を優先して表示する（macOS 13以降）
        if #available(macOS 13.0, *) {
            autoStart = SMAppService.mainApp.status == .enabled
        }

        // Load ghosts
        availableGhosts = NarRegistry.shared.installedGhosts()
        if let savedGhost = UserDefaults.standard.string(forKey: startupGhostKey), availableGhosts.contains(savedGhost) {
            startupGhost = savedGhost
        } else if let firstGhost = availableGhosts.first {
            startupGhost = firstGhost
        }

        // Load log settings
        enableFileLogging = UserDefaults.standard.bool(forKey: enableFileLoggingKey)
        logOutputPath = UserDefaults.standard.string(forKey: logOutputPathKey) ?? ""
        // デフォルトのログパスを設定
        if logOutputPath.isEmpty {
            logOutputPath = NSHomeDirectory() + "/Library/Logs/Ourin/ourin.log"
        }

        logger.info("General settings loaded")
    }

    private func refreshSpeechRecognitionStatus() {
        let authorization = SFSpeechRecognizer.authorizationStatus()
        let available = authorization == .authorized
            ? (SFSpeechRecognizer(locale: Locale.current)?.isAvailable ?? false)
            : false
        speechRecognitionStatus = SpeechObserver.voiceRecognitionStatus(
            authorization: authorization,
            recognizerAvailable: available
        )
    }
    
    private func openDataFolderInFinder() {
        let rawPath = dataFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL: URL
        if rawPath.isEmpty {
            guard let base = try? OurinPaths.baseDirectory() else {
                logger.warning("Failed to resolve Ourin base directory for Finder open")
                return
            }
            targetURL = base
            dataFolderPath = base.path
        } else {
            targetURL = URL(fileURLWithPath: rawPath, isDirectory: true)
        }

        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
        } catch {
            logger.warning("Failed to prepare data directory for Finder open: \(error.localizedDescription)")
            return
        }

        NSWorkspace.shared.activateFileViewerSelecting([targetURL])
        logger.info("Opened data folder in Finder: \(targetURL.path)")
    }

    private func selectLogOutputPath() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "ourin.log"
        panel.title = NSLocalizedString("ログファイルの保存先を選択", comment: "Log file panel title")
        panel.message = NSLocalizedString("ログファイルを保存する場所を選択してください", comment: "Log file panel message")

        panel.begin { response in
            if response == .OK, let url = panel.url {
                logOutputPath = url.path
                logger.info("Log output path selected: \(url.path)")
            }
        }
    }
    
    private func checkRosettaStatus() {
        #if arch(x86_64)
        rosettaStatus = "Rosetta2 (Intel emulation)"
        #elseif arch(arm64)
        rosettaStatus = "Native Apple Silicon"
        #else
        rosettaStatus = "Unknown Architecture"
        #endif
    }
    
    private func saveSettings() {
        // 設定の保存処理（データフォルダは固定パスのため保存対象から除外）
        let settings = [
            "defaultEncoding": defaultEncoding,
            "acceptCP932": acceptCP932,
            "autoStart": autoStart,
            "autoUpdate": autoUpdate
        ] as [String : Any]

        UserDefaults.standard.set(settings, forKey: "OurinGeneralSettings")
        // 消費側（EncodingNormalizer/Logなど）が読みやすいよう個別キーでも併記保存する
        UserDefaults.standard.set(acceptCP932, forKey: acceptCP932Key)
        UserDefaults.standard.set(defaultEncoding, forKey: defaultEncodingKey)
        UserDefaults.standard.set(startupGhost, forKey: startupGhostKey)
        UserDefaults.standard.set(chooseGhostAtStartup, forKey: chooseGhostKey)
        UserDefaults.standard.set(!detectOffscreen, forKey: "ghost.nomikire")
        UserDefaults.standard.set(!detectOverlap, forKey: "ghost.nokasanari")
        UserDefaults.standard.set(enableFileLogging, forKey: enableFileLoggingKey)
        UserDefaults.standard.set(logOutputPath, forKey: logOutputPathKey)
        logger.info("Settings saved: \(settings)")

        // 自動起動トグルに応じてログイン項目を登録/解除する（macOS 13以降のみ）
        if #available(macOS 13.0, *) {
            do {
                if autoStart {
                    if SMAppService.mainApp.status != .enabled {
                        try SMAppService.mainApp.register()
                    }
                } else {
                    if SMAppService.mainApp.status == .enabled {
                        try SMAppService.mainApp.unregister()
                    }
                }
            } catch {
                Log.error("SMAppService toggle failed: \(error.localizedDescription)")
            }
        }

        // 設定適用の通知
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("設定が保存されました", comment: "Settings saved title")
        alert.informativeText = NSLocalizedString("変更は次回起動時に適用されます", comment: "Settings saved note")
        alert.alertStyle = .informational
        alert.runModal()
    }
    
    private func resetToDefaults() {
        dataFolderPath = (try? OurinPaths.baseDirectory())?.path ?? ""
        defaultEncoding = "UTF-8"
        acceptCP932 = true
        autoStart = false
        autoUpdate = true
        chooseGhostAtStartup = false
        detectOffscreen = true
        detectOverlap = true
        if let firstGhost = availableGhosts.first {
            startupGhost = firstGhost
        }
        enableFileLogging = false
        logOutputPath = NSHomeDirectory() + "/Library/Logs/Ourin/ourin.log"
        UserDefaults.standard.removeObject(forKey: startupGhostKey)
        UserDefaults.standard.removeObject(forKey: chooseGhostKey)
        UserDefaults.standard.removeObject(forKey: enableFileLoggingKey)
        UserDefaults.standard.removeObject(forKey: logOutputPathKey)
        UserDefaults.standard.removeObject(forKey: acceptCP932Key)
        UserDefaults.standard.removeObject(forKey: defaultEncodingKey)

        logger.info("Settings reset to defaults")
    }
}


// MARK: - Headline/Balloon Test View

fileprivate struct HeadlineBalloonView: View {
    @State private var headlineURL = "https://example.com/feed.rss"
    @State private var headlineResponse = ""
    @State private var selectedGhost = ""
    @State private var selectedShell = ""
    @State private var selectedBalloon = ""
    @State private var balloonPreviewScale = 1.0
    @State private var showDPI = false
    @State private var testScript = "\\h\\s[0]こんにちは！\\nこれはテストメッセージです。\\e"
    @StateObject private var previewBalloonViewModel = BalloonViewModel()
    @State private var previewBalloonConfig: BalloonConfig?
    @State private var previewBalloonLoader: BalloonImageLoader?
    
    @State private var ghosts: [String] = []
    @State private var shells: [String] = []
    @State private var balloons: [String] = []
    
    var body: some View {
        HSplitView {
            // Headline セクション
            VStack(alignment: .leading, spacing: 15) {
                Text("Headline テスト").font(.headline)
                
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("URL/Path:")
                        TextField("Headline URL", text: $headlineURL)
                    }
                    
                    HStack {
                        Button("更新テスト") {
                            testHeadlineUpdate()
                        }
                        Button("クリア") {
                            headlineResponse = ""
                        }
                        Spacer()
                    }
                    
                    Text("レスポンス:")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    ScrollView {
                        (headlineResponse.isEmpty ? Text("更新テストを実行してください") : Text(verbatim: headlineResponse))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color.gray.opacity(0.1))
                            .cornerRadius(5)
                    }
                    .frame(height: 150)
                }
                
                Spacer()
            }
            .padding()
            .frame(minWidth: 300)
            
            // Balloon セクション
            VStack(alignment: .leading, spacing: 15) {
                Text("Balloon テスト").font(.headline)
                
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("ゴースト:")
                        Picker("ゴースト", selection: $selectedGhost) {
                            ForEach(ghosts, id: \.self) { ghost in
                                Text(ghost).tag(ghost)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .frame(width: 120)
                    }
                    Text("スクリプト実行は選択したゴーストへ送信します。未起動なら追加ゴーストとして起動します。")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    HStack {
                        Text("シェル:")
                        Picker("シェル", selection: $selectedShell) {
                            ForEach(shells, id: \.self) { shell in
                                Text(shell).tag(shell)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .frame(width: 120)
                    }
                    
                    HStack {
                        Text("バルーン:")
                        Picker("バルーン", selection: $selectedBalloon) {
                            ForEach(balloons, id: \.self) { balloon in
                                Text(balloon).tag(balloon)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .frame(width: 120)
                    }
                    
                    HStack {
                        Text("スケール:")
                        Slider(value: $balloonPreviewScale, in: 0.5...2.0, step: 0.1)
                        Text("\(String(format: "%.1f", balloonPreviewScale))x")
                            .frame(width: 40)
                    }
                    
                    Toggle("DPI情報を表示", isOn: $showDPI)
                    
                    Text("テストスクリプト:")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    TextEditor(text: $testScript)
                        .frame(height: 80)
                        .border(Color.gray.opacity(0.3), width: 1)
                    
                    HStack {
                        Button("プレビュー") {
                            previewBalloon()
                        }
                        Button("スクリプト実行") {
                            executeScript()
                        }
                        Spacer()
                    }
                }
                
                // バルーンプレビューエリア
                VStack {
                    Text("バルーンプレビュー")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("（インストール済みバルーンの実画像）")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if let loader = previewBalloonLoader {
                        BalloonView(
                            viewModel: previewBalloonViewModel,
                            config: previewBalloonConfig,
                            imageLoader: loader
                        )
                        .scaleEffect(balloonPreviewScale, anchor: .topLeading)
                        .frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
                        .clipped()
                    } else {
                        Text("インストール済みバルーンがありません")
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
                    }

                    if showDPI, let image = previewBalloonLoader?.loadSurface(index: 0) {
                        Text("実画像: \(Int(image.size.width))×\(Int(image.size.height)) pt")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                
                Spacer()
            }
            .padding()
            .frame(minWidth: 350)
        }
        .onAppear(perform: loadData)
        .onChange(of: selectedGhost) { newGhost in
            let installedShells = NarRegistry.shared.installedShells(for: newGhost)
            shells = installedShells
            if !installedShells.contains(selectedShell) {
                selectedShell = installedShells.first ?? ""
            }
        }
        .onChange(of: selectedBalloon) { _ in
            loadPreviewBalloon()
        }
    }

    private func loadData() {
        let installedGhosts = NarRegistry.shared.installedGhosts()
        let resolvedGhost = HeadlineBalloonSelection.initialGhost(
            current: selectedGhost,
            installed: installedGhosts
        )
        let installedShells = NarRegistry.shared.installedShells(for: resolvedGhost)
        let installedBalloons = NarRegistry.shared.installedBalloons()

        self.ghosts = installedGhosts
        self.shells = installedShells
        self.balloons = installedBalloons
        self.selectedGhost = resolvedGhost
        if !installedShells.contains(selectedShell) {
            selectedShell = installedShells.first ?? ""
        }
        if !installedBalloons.contains(selectedBalloon) {
            selectedBalloon = installedBalloons.first ?? ""
        }
        loadPreviewBalloon()
    }

    private func loadPreviewBalloon() {
        guard let item = NarRegistry.shared.installedItems(ofType: "balloon")
            .first(where: { $0.name == selectedBalloon }) else {
            previewBalloonConfig = nil
            previewBalloonLoader = nil
            previewBalloonViewModel.text = ""
            return
        }

        let root = item.path
        previewBalloonConfig = BalloonConfig.load(from: root.appendingPathComponent("descript.txt").path)
        previewBalloonLoader = BalloonImageLoader(balloonPath: root.path)
        previewBalloonViewModel.balloonID = 0
        previewBalloonViewModel.text = NSLocalizedString("こんにちは！\nこれは実バルーン画像の確認です。", comment: "Balloon preview sample text")
    }
    
    private func testHeadlineUpdate() {
        // Headline URL からデータを取得するテスト
        guard let url = URL(string: headlineURL) else {
            let fmt = NSLocalizedString("Error: %@", comment: "error prefix with message")
            headlineResponse = String(format: fmt, NSLocalizedString("Invalid URL", comment: "invalid URL"))
            return
        }
        
        headlineResponse = NSLocalizedString("Loading...", comment: "loading status")
        
        URLSession.shared.dataTask(with: url) { data, response, error in
            DispatchQueue.main.async {
                if let error = error {
                    let fmt = NSLocalizedString("Error: %@", comment: "error prefix with message")
                    headlineResponse = String(format: fmt, error.localizedDescription)
                    return
                }
                
                if let httpResponse = response as? HTTPURLResponse {
                    let statusFmt = NSLocalizedString("Status: %d", comment: "http status code line")
                    headlineResponse = String(format: statusFmt, httpResponse.statusCode) + "\n"
                    let headersFmt = NSLocalizedString("Headers: %@", comment: "http headers line")
                    headlineResponse += String(format: headersFmt, String(describing: httpResponse.allHeaderFields)) + "\n\n"
                }
                
                if let data = data {
                    let utf8 = String(data: data, encoding: .utf8)
                    let content = utf8 ?? String(format: NSLocalizedString("Binary data (%d bytes)", comment: "binary data placeholder"), data.count)
                    let contentTitle = NSLocalizedString("Content:\n%@", comment: "content block")
                    let body = String(content.prefix(500))
                    headlineResponse += String(format: contentTitle, body)
                    if content.count > 500 {
                        headlineResponse += "\n" + NSLocalizedString("... (truncated)", comment: "truncated suffix")
                    }
                }
            }
        }.resume()
    }
    
    private func previewBalloon() {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Balloon Preview", comment: "Balloon preview title")
        let shellLabel = NSLocalizedString("Shell:", comment: "shell label")
        let balloonLabel = NSLocalizedString("Balloon:", comment: "balloon label")
        let scaleLabel = NSLocalizedString("Scale:", comment: "scale label")
        let dpiLabel = NSLocalizedString("DPI:", comment: "dpi label")
        let enabled = NSLocalizedString("Enabled", comment: "enabled state")
        let disabled = NSLocalizedString("Disabled", comment: "disabled state")
        let imageInfo: String
        if let image = previewBalloonLoader?.loadSurface(index: 0) {
            imageInfo = String(format: NSLocalizedString("実画像: %lld×%lld pt", comment: "Balloon image size"), Int(image.size.width), Int(image.size.height))
        } else {
            imageInfo = NSLocalizedString("実画像: 読み込み不可", comment: "Balloon image unavailable")
        }
        alert.informativeText = "\(shellLabel) \(selectedShell)\n\(balloonLabel) \(selectedBalloon)\n\(scaleLabel) \(String(format: "%.1f", balloonPreviewScale))x\n\(dpiLabel) \(showDPI ? enabled : disabled)\n\(imageInfo)"
        alert.alertStyle = .informational
        alert.runModal()
    }
    
    private func executeScript() {
        let engine = SakuraScriptEngine()
        let tokens = engine.parse(script: testScript)
        let parsedText = tokens.compactMap { token -> String? in
            guard case .text(let text) = token else { return nil }
            return text
        }.joined()
        let tokenSummary = tokens.enumerated()
            .map { "\($0.offset): \(String(describing: $0.element))" }
            .joined(separator: "\n")

        let presentResult: (String) -> Void = { executionState in
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Script Result", comment: "Script execution result title")
            let execLabel = NSLocalizedString("Executed Script:", comment: "executed script label")
            let parseLabel = NSLocalizedString("Parse Result:", comment: "parse result label")
            let none = NSLocalizedString("（なし）", comment: "Nothing")
            let textLabel = NSLocalizedString("表示テキスト:", comment: "Parsed display text label")
            let tokenLabel = NSLocalizedString("トークン:", comment: "Token list label")
            alert.informativeText = "\(executionState)\n\n\(execLabel)\n\(testScript)\n\n\(parseLabel)\n\(textLabel) \(parsedText.isEmpty ? none : parsedText)\n\n\(tokenLabel)\n\(tokenSummary.isEmpty ? none : tokenSummary)"
            alert.alertStyle = .informational
            alert.runModal()
        }

        // 選択値を実行対象へ渡す。未起動ゴーストの起動完了後に結果ダイアログを表示する。
        guard let appDelegate = AppDelegate.resolve() else {
            presentResult(NSLocalizedString("実行対象: なし（アプリデリゲート未接続）", comment: "DevTools script target missing"))
            return
        }
        appDelegate.runDevToolsScript(
            testScript,
            selectedGhostName: selectedGhost,
            completion: presentResult
        )
    }
}

// MARK: - Plugin Manager & Event Injector

fileprivate struct PluginEventView: View {
    // Data model for a plugin
    fileprivate struct PluginInfo: Identifiable {
        let id: String
        let pluginID: String
        let name: String
        let status: String
        let charset: String
        let packagePath: String
        let executablePath: String
        let compatibilityPath: String
    }

    // Event definition
    fileprivate struct EventDefinition {
        let id: String
        let refs: [String]
        let notify: Bool
    }

    @State private var plugins: [PluginInfo] = []
    @State private var selection: PluginInfo.ID?
    @State private var selectedEventId: String = "OnGhostBoot"
    @State private var refs: [String] = Array(repeating: "", count: 5)
    @State private var manualEventId: String = "version"
    @State private var manualNotify: Bool = false
    @State private var propertyKey: String = ""
    @State private var propertyValue: String = ""
    @State private var consoleResult: String = ""

    private let logger = CompatLogger(subsystem: "jp.ourin.devtools", category: "plugin")
    private var appDelegate: AppDelegate? { AppDelegate.resolve() }
    private var dispatcher: PluginEventDispatcher? { appDelegate?.pluginDispatcher }
    private var registry: PluginRegistry? { appDelegate?.pluginRegistry }

    private let eventDefs: [EventDefinition] = [
        .init(id: "OnGhostBoot", refs: ["WindowIDs", "GhostName", "ShellName", "GhostID", "Path"], notify: false),
        .init(id: "OnGhostExit", refs: ["WindowIDs", "GhostName", "ShellName", "GhostID", "Path"], notify: true),
        .init(id: "OnMenuExec", refs: ["WindowIDs", "GhostName", "ShellName", "GhostID", "Path"], notify: false),
        .init(id: "OnInstallComplete", refs: ["Type", "Name", "Path"], notify: false),
        .init(id: "OnSecondChange", refs: [], notify: false),
    ]

    private var selectedEventDef: EventDefinition? {
        eventDefs.first { $0.id == selectedEventId }
    }

    var body: some View {
        HSplitView {
            pluginList.frame(minWidth: 300, idealWidth: 400)
            eventInjector.frame(minWidth: 400)
        }
        .onAppear(perform: loadPlugins)
        .onReceive(NotificationCenter.default.publisher(for: .ourinPluginsDidReload)) { _ in loadPlugins() }
    }

    private var pluginList: some View {
        VStack(alignment: .leading) {
            Text("Loaded Plugins").font(.headline).padding([.top, .leading])
            if #available(macOS 12.0, *) {
                Table(plugins, selection: $selection) {
                    TableColumn("Name", value: \.name)
                    TableColumn("ID", value: \.pluginID)
                    TableColumn("State", value: \.status)
                    TableColumn("Charset", value: \.charset)
                    TableColumn("Package", value: \.packagePath)
                    TableColumn("Executable", value: \.executablePath)
                }
            } else {
                List(plugins) { item in
                    HStack {
                        Text(item.name)
                        Spacer()
                        Text(item.pluginID).font(.caption).foregroundColor(.secondary)
                        Text(item.charset).font(.caption2).foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private var eventInjector: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Event Injector").font(.headline)
            Picker("Event ID", selection: $selectedEventId) {
                ForEach(eventDefs, id: \.id) { def in
                    Text(def.id).tag(def.id)
                }
            }
            .pickerStyle(MenuPickerStyle())
            .onChange(of: selectedEventId) { _ in
                refs = Array(repeating: "", count: 5)
            }

            if let def = selectedEventDef {
                ForEach(0..<def.refs.count, id: \.self) { i in
                    HStack {
                        Text("Ref\(i): \(def.refs[i])").frame(width: 120, alignment: .trailing)
                        TextField("Value", text: $refs[i])
                    }
                }
            }

            HStack {
                Spacer()
                Button(action: dispatchEvent) {
                    Label("Dispatch", systemImage: "paperplane.fill")
                }
            }
            Divider()
            Text("Selected Plugin Console").font(.headline)
            HStack {
                TextField("Event", text: $manualEventId)
                Toggle("NOTIFY", isOn: $manualNotify)
                Button(action: dispatchSelectedEvent) {
                    Label("Send", systemImage: "paperplane")
                }
            }
            HStack {
                TextField("Property", text: $propertyKey)
                TextField("Value", text: $propertyValue)
                Button(action: getSelectedProperty) {
                    Label("Get", systemImage: "doc.text.magnifyingglass")
                }
                Button(action: setSelectedProperty) {
                    Label("Set", systemImage: "square.and.pencil")
                }
            }
            if !consoleResult.isEmpty {
                Text(consoleResult)
                    .font(.system(.caption, design: .monospaced))
            }
            Spacer()
        }
        .padding()
    }

    private func loadPlugins() {
        guard let registry = registry else {
            logger.info("PluginRegistry is not ready")
            return
        }
        self.plugins = registry.compatibilityEntries.map { entry in
            PluginInfo(
                id: "\(entry.id)|\(entry.path)",
                pluginID: entry.id,
                name: entry.name,
                status: entry.executionState == .windowsDLL ?
                    (WindowsDLLConfiguration.current?.backend == .wine ? "Windows DLL (Wine)" : "Windows DLL (内蔵)") :
                    (entry.executionState == .native ? "Native" : "Legacy metadata"),
                charset: entry.charset,
                packagePath: entry.packagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "",
                executablePath: URL(fileURLWithPath: entry.executablePath).lastPathComponent,
                compatibilityPath: entry.compatibilityPath
            )
        }
        logger.info("Loaded \(self.plugins.count) plugins for display")
    }

    private func dispatchEvent() {
        guard let dispatcher = dispatcher, let def = selectedEventDef else {
            logger.warning("Dispatcher or event definition not found")
            return
        }
        let finalRefs = Array(refs.prefix(def.refs.count))
        logger.info("Dispatching \(def.id) with refs: \(finalRefs.joined(separator: ", "))")
        dispatcher.onArbitraryEvent(id: def.id, refs: finalRefs, notify: def.notify)
    }

    private func selectedPlugin() -> PluginInfo? {
        guard let selection else { return nil }
        return plugins.first { $0.id == selection }
    }

    private func dispatchSelectedEvent() {
        guard let dispatcher, let plugin = selectedPlugin() else {
            consoleResult = "Select a loaded native plugin."
            return
        }
        let finalRefs = refs.filter { !$0.isEmpty }
        dispatcher.dispatch(pluginSpec: plugin.pluginID, event: manualEventId, references: finalRefs, notifyOnly: manualNotify)
        consoleResult = "\(manualNotify ? "NOTIFY" : "GET") \(manualEventId) -> \(plugin.name)"
    }

    private func getSelectedProperty() {
        guard let dispatcher, let plugin = selectedPlugin() else {
            consoleResult = "Select a loaded native plugin."
            return
        }
        let value = dispatcher.propertyGet(pluginID: plugin.pluginID, name: plugin.name, path: plugin.compatibilityPath, key: propertyKey)
        consoleResult = value ?? "(nil)"
    }

    private func setSelectedProperty() {
        guard let dispatcher, let plugin = selectedPlugin() else {
            consoleResult = "Select a loaded native plugin."
            return
        }
        let ok = dispatcher.propertySet(pluginID: plugin.pluginID, name: plugin.name, path: plugin.compatibilityPath, key: propertyKey, value: propertyValue)
        consoleResult = ok ? "OK" : "Failed"
    }
}

// MARK: - External Events Harness

fileprivate struct ExternalEventsView: View {
    @State private var tcpStatus = "Stopped"
    @State private var httpStatus = "Stopped"
    @State private var xpcStatus = "Stopped"
    @State private var totalRequests = 0
    @State private var sampleRequest = "NOTIFY SSTP/1.1\r\nSender: ExternalTester\r\nEvent: OnSecondChange\r\n\r\n"
    @State private var lastResponse = ""

    private let logger = CompatLogger(subsystem: "jp.ourin.devtools", category: "external")
    private let externalServer = AppDelegate.resolve()?.externalServer

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("External Events Harness").font(.largeTitle).padding(.bottom)

            serversStatus
            Divider()
            utilityTools
            Spacer()
        }
        .padding()
        .onAppear(perform: loadStatus)
    }

    private var serversStatus: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("Server Status").font(.headline)
                Spacer()
                Button("更新") { loadStatus() }
                // 生SSTP/HTTP は 9801 単一リスナーで多重化されているため個別制御は不可。
                // 全サーバ（unified + XPC + Distributed IPC）をまとめて再起動する。
                Button("全サーバ再起動") { restartAllServers() }
            }

            // TCP SSTP Server
            HStack {
                VStack(alignment: .leading) {
                    Text("SSTP (TCP/9801)").font(.subheadline)
                    Text("Status: \(Text(LocalizedStringKey(tcpStatus)))").foregroundColor(tcpStatus == "Running" ? .green : .red)
                }
                Spacer()
            }
            .padding()
            .background(Color.gray.opacity(0.1))
            .cornerRadius(8)

            // HTTP Server
            HStack {
                VStack(alignment: .leading) {
                    Text("HTTP (/api/sstp/v1)").font(.subheadline)
                    Text("Status: \(Text(LocalizedStringKey(httpStatus)))").foregroundColor(httpStatus == "Running" ? .green : .red)
                }
                Spacer()
            }
            .padding()
            .background(Color.gray.opacity(0.1))
            .cornerRadius(8)

            // XPC Server
            HStack {
                VStack(alignment: .leading) {
                    Text("XPC (jp.ourin.sstp)").font(.subheadline)
                    Text("Status: \(Text(LocalizedStringKey(xpcStatus)))").foregroundColor(xpcStatus == "Running" ? .green : .red)
                }
                Spacer()
            }
            .padding()
            .background(Color.gray.opacity(0.1))
            .cornerRadius(8)

            Text("累計リクエスト（全トランスポート合算）: \(totalRequests)")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
    
    private var utilityTools: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Utility Tools").font(.headline)

            VStack(alignment: .leading, spacing: 10) {
                Text("Sample SSTP Request").font(.subheadline)
                TextEditor(text: $sampleRequest)
                    .frame(height: 100)
                    .border(Color.gray, width: 1)

                HStack {
                    Button("Send to TCP") {
                        sendSampleRequest(via: .tcp)
                    }
                    Button("Send via HTTP") {
                        sendSampleRequest(via: .http)
                    }
                    Button("Send via XPC") {
                        sendSampleRequest(via: .xpc)
                    }
                    Button("Copy curl Command") {
                        copyCurlCommand()
                    }
                    Button("Copy XPC Snippet") {
                        copyXpcSnippet()
                    }
                }

                if !lastResponse.isEmpty {
                    Text("Response").font(.subheadline)
                    ScrollView {
                        Text(lastResponse)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 100)
                    .border(Color.gray.opacity(0.5), width: 1)
                }
            }
        }
    }

    private enum RequestMethod {
        case tcp, http, xpc
    }

    private func loadStatus() {
        // 実サーバ状態を反映する（旧実装は固定値のモックだった）
        tcpStatus = (externalServer?.tcpRunning ?? false) ? "Running" : "Stopped"
        httpStatus = (externalServer?.httpRunning ?? false) ? "Running" : "Stopped"
        xpcStatus = (externalServer?.xpc.isRunning ?? false) ? "Running" : "Stopped"
        totalRequests = ServerMetrics.shared.requestCount
    }

    private func restartAllServers() {
        guard let server = externalServer else { return }
        server.stop()
        server.start()
        logger.info("All external servers restarted")
        loadStatus()
    }

    private func sendSampleRequest(via method: RequestMethod) {
        let payload = sampleRequest
        switch method {
        case .tcp:
            // 127.0.0.1:9801 へ生 SSTP を実送信し、応答を表示する
            logger.info("Sending sample request via TCP (127.0.0.1:9801)")
            let conn = NWConnection(host: "127.0.0.1", port: 9801, using: .tcp)
            conn.stateUpdateHandler = { state in
                if case .failed(let err) = state {
                    DispatchQueue.main.async { self.lastResponse = "TCP connection failed: \(err)" }
                    conn.cancel()
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            conn.send(content: Data(payload.utf8), completion: .contentProcessed { err in
                if let err = err {
                    DispatchQueue.main.async { self.lastResponse = "TCP send failed: \(err)" }
                    conn.cancel()
                    return
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, recvErr in
                    DispatchQueue.main.async {
                        if let data = data, !data.isEmpty {
                            self.lastResponse = String(data: data, encoding: .utf8) ?? "(non-UTF8 response, \(data.count) bytes)"
                        } else if let recvErr = recvErr {
                            self.lastResponse = "TCP receive failed: \(recvErr)"
                        } else {
                            self.lastResponse = "(empty response)"
                        }
                        self.loadStatus()
                    }
                    conn.cancel()
                }
            })
        case .http:
            // http://127.0.0.1:9801/api/sstp/v1 へ POST し、応答ボディを表示する
            logger.info("Sending sample request via HTTP (/api/sstp/v1)")
            guard let url = URL(string: "http://127.0.0.1:9801/api/sstp/v1") else { return }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "POST"
            req.setValue("text/plain", forHTTPHeaderField: "Content-Type")
            req.setValue("null", forHTTPHeaderField: "Origin")
            req.httpBody = Data(payload.utf8)
            URLSession.shared.dataTask(with: req) { data, response, error in
                DispatchQueue.main.async {
                    if let error = error {
                        self.lastResponse = "HTTP request failed: \(error.localizedDescription)"
                    } else {
                        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                        let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        self.lastResponse = "HTTP \(code)\n\(body)"
                    }
                    self.loadStatus()
                }
            }.resume()
        case .xpc:
            // 稼働中の OurinExternalServer が登録した mach service へ実送信する。
            logger.info("Sending sample request via XPC (jp.ourin.sstp)")
            let connection = NSXPCConnection(machServiceName: "jp.ourin.sstp")
            connection.remoteObjectInterface = NSXPCInterface(with: OurinSSTPXPC.self)
            connection.interruptionHandler = {
                DispatchQueue.main.async {
                    self.lastResponse = "XPC connection interrupted"
                    self.loadStatus()
                }
            }
            connection.invalidationHandler = {
                DispatchQueue.main.async {
                    self.loadStatus()
                }
            }
            connection.resume()

            let errorHandler: (Error) -> Void = { error in
                DispatchQueue.main.async {
                    self.lastResponse = "XPC request failed: \(error.localizedDescription)"
                    self.loadStatus()
                }
                connection.invalidate()
            }
            guard let service = connection.remoteObjectProxyWithErrorHandler(errorHandler) as? OurinSSTPXPC else {
                lastResponse = "XPC service proxy could not be created"
                connection.invalidate()
                return
            }
            service.executeSSTP(Data(payload.utf8)) { response in
                let text = String(data: response, encoding: .utf8)
                    ?? "(non-UTF8 response, \(response.count) bytes)"
                DispatchQueue.main.async {
                    self.lastResponse = text
                    self.loadStatus()
                }
                connection.invalidate()
            }
        }
    }
    
    private func copyCurlCommand() {
        let curlCommand = """
        curl -X POST http://localhost:9801/api/sstp/v1 \\
        -H "Content-Type: text/plain" \\
        -d "\(sampleRequest)"
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(curlCommand, forType: .string)
        logger.info("Curl command copied to clipboard")
    }
    
    private func copyXpcSnippet() {
        let xpcSnippet = """
        // Swift XPC Client Code
        let connection = NSXPCConnection(machServiceName: "jp.ourin.sstp")
        connection.remoteObjectInterface = NSXPCInterface(with: OurinSSTPXPC.self)
        connection.resume()

        let service = connection.remoteObjectProxy as? OurinSSTPXPC
        service?.executeSSTP("\(sampleRequest)".data(using: .utf8)!) { response in
            print("Response: \\(response)")
        }
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(xpcSnippet, forType: .string)
        logger.info("XPC snippet copied to clipboard")
    }
}

// MARK: - Logging & Diagnostics View

fileprivate struct LoggingDiagnosticsView: View {
    @State private var selectedSubsystem = "jp.ourin.*"
    @State private var selectedCategory = ""
    @State private var selectedLevel = "all"
    @State private var sincePeriod = "1h"
    @State private var logEntries: [LogEntry] = []
    @State private var selection: Set<LogEntry.ID> = []
    @State private var isLoading = false

    @State private var logStore = LogStore()

    private let subsystems = ["jp.ourin.*", "jp.ourin.devtools", "Ourin", "jp.ourin.plugin"]
    private let categories = ["", "ui", "plugin", "resource", "external", "settings"]
    private let levels = ["all", "debug", "info", "notice", "error", "fault"]
    private let periods = ["1h", "6h", "1d", "3d", "1w"]
    
    var body: some View {
        VStack(spacing: 0) {
            // クエリバー
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Subsystem:")
                        .font(.caption)
                    Picker("Subsystem", selection: $selectedSubsystem) {
                        ForEach(subsystems, id: \.self) { system in
                            Text(system).tag(system)
                        }
                    }
                    .pickerStyle(MenuPickerStyle())
                    .frame(width: 120)
                }
                
                VStack(alignment: .leading, spacing: 5) {
                    Text("Category:")
                        .font(.caption)
                    Picker("Category", selection: $selectedCategory) {
                        ForEach(categories, id: \.self) { category in
                            Text(category.isEmpty ? NSLocalizedString("All", comment: "Log filter") : category).tag(category)
                        }
                    }
                    .pickerStyle(MenuPickerStyle())
                    .frame(width: 100)
                }
                
                VStack(alignment: .leading, spacing: 5) {
                    Text("Level:")
                        .font(.caption)
                    Picker("Level", selection: $selectedLevel) {
                        ForEach(levels, id: \.self) { level in
                            Text(level == "all" ? NSLocalizedString("All", comment: "Log filter") : level.capitalized).tag(level)
                        }
                    }
                    .pickerStyle(MenuPickerStyle())
                    .frame(width: 80)
                }
                
                VStack(alignment: .leading, spacing: 5) {
                    Text("Since:")
                        .font(.caption)
                    Picker("Since", selection: $sincePeriod) {
                        ForEach(periods, id: \.self) { period in
                            Text(period).tag(period)
                        }
                    }
                    .pickerStyle(MenuPickerStyle())
                    .frame(width: 60)
                }
                
                Spacer()
                
                Button("更新") {
                    loadLogs()
                }
                
                Button("クリア") {
                    logEntries.removeAll()
                }

                Button("コピー") {
                    copySelectedLogs()
                }
                .disabled(selection.isEmpty)
            }
            .padding()
            .background(Color.gray.opacity(0.1))
            
            // ログテーブル
            VStack(alignment: .leading) {
                HStack(spacing: 8) {
                    Text("Log Entries (\(logEntries.count) entries)")
                        .font(.headline)
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                        Text("読み込み中…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal)
                
                if #available(macOS 12.0, *) {
                    Table(logEntries, selection: $selection) {
                        TableColumn("Time") { entry in
                            Text(entry.timestamp, style: .time)
                                .textSelection(.enabled)
                        }.width(min: 80, ideal: 100)

                        TableColumn("Level") { entry in
                            HStack {
                                Circle()
                                    .fill(colorForLevel(entry.level))
                                    .frame(width: 8, height: 8)
                                Text(entry.level.capitalized)
                                    .textSelection(.enabled)
                            }
                        }.width(min: 60, ideal: 80)

                        TableColumn("Category") { entry in
                            Text(entry.category)
                                .textSelection(.enabled)
                        }.width(min: 80, ideal: 120)

                        TableColumn("Message") { entry in
                            Text(entry.message)
                                .textSelection(.enabled)
                        }.width(min: 200)

                        TableColumn("Metadata") { entry in
                            if !entry.metadata.isEmpty {
                                Text(entry.metadata)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .textSelection(.enabled)
                            }
                        }.width(min: 100, ideal: 150)
                    }
                    .contextMenu {
                        contextMenuContent
                    }
                } else {
                    List(logEntries, selection: $selection) { entry in
                        HStack {
                            Text(entry.timestamp, style: .time)
                                .frame(width: 80)
                            Circle()
                                .fill(colorForLevel(entry.level))
                                .frame(width: 8, height: 8)
                            Text(entry.level)
                                .frame(width: 60)
                            Text(entry.category)
                                .frame(width: 100)
                            Text(entry.message)
                            Spacer()
                        }
                    }
                    .contextMenu {
                        contextMenuContent
                    }
                }
            }
        }
        .onAppear(perform: loadLogs)
    }
    
    private func colorForLevel(_ level: String) -> Color {
        switch level.lowercased() {
        case "debug": return .gray
        case "info": return .blue
        case "notice": return .green
        case "error": return .orange
        case "fault": return .red
        default: return .primary
        }
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        Button("選択したログをコピー") {
            copySelectedLogs()
        }
        .disabled(selection.isEmpty)

        Button("すべてコピー") {
            copyAllLogs()
        }
        .disabled(logEntries.isEmpty)

        Divider()

        Button("選択をクリア") {
            selection.removeAll()
        }
        .disabled(selection.isEmpty)
    }

    private func copySelectedLogs() {
        let selectedEntries = logEntries.filter { selection.contains($0.id) }
        guard !selectedEntries.isEmpty else { return }

        let text = selectedEntries.map { entry in
            formatLogEntry(entry)
        }.joined(separator: "\n")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copyAllLogs() {
        let text = logEntries.map { entry in
            formatLogEntry(entry)
        }.joined(separator: "\n")

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func formatLogEntry(_ entry: LogEntry) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let timeString = formatter.string(from: entry.timestamp)

        var parts = [timeString, entry.level.uppercased(), entry.category, entry.message]
        if !entry.metadata.isEmpty {
            parts.append("[\(entry.metadata)]")
        }
        return parts.joined(separator: " | ")
    }

    private func loadLogs() {
        guard #available(macOS 11.0, *) else { return }
        // 二重実行防止（onAppear と「更新」ボタンが重なってもよいように）
        guard !isLoading else { return }

        let sinceDate: Date
        switch sincePeriod {
        case "1h": sinceDate = Calendar.current.date(byAdding: .hour, value: -1, to: Date())!
        case "6h": sinceDate = Calendar.current.date(byAdding: .hour, value: -6, to: Date())!
        case "1d": sinceDate = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        case "3d": sinceDate = Calendar.current.date(byAdding: .day, value: -3, to: Date())!
        case "1w": sinceDate = Calendar.current.date(byAdding: .weekOfYear, value: -1, to: Date())!
        default: sinceDate = Date().addingTimeInterval(-3600)
        }

        let level = OSLogEntryLog.Level.fromString(selectedLevel)
        let subsystem = selectedSubsystem
        let category = selectedCategory
        let store = logStore

        // OSLogStore.getEntries は重く、メインで呼ぶと UI がハングするためバックグラウンドで取得する。
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let fetched = store.fetchLogEntries(
                subsystem: subsystem,
                category: category,
                level: level,
                since: sinceDate
            ).sorted(by: { $0.timestamp > $1.timestamp })
            DispatchQueue.main.async {
                self.logEntries = fetched
                self.isLoading = false
            }
        }
    }
}


// MARK: - Network Status View

fileprivate struct NetworkStatusView: View {
    @State private var tcpRunning = false
    @State private var httpRunning = false
    @State private var xpcRunning = false
    @State private var averageLatency: Double = 0
    @State private var errorRate: Double = 0
    @State private var updateTimer: Timer?

    private let externalServer = AppDelegate.resolve()?.externalServer
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Network & Listener Status")
                    .font(.largeTitle)
                    .padding(.bottom)
                
                // SSTP (TCP/9801) Status
                VStack(alignment: .leading) {
                    Text("SSTP (TCP/9801)").font(.headline)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            statusIndicator(color: tcpRunning ? .green : .gray)
                            Text(tcpRunning ? "状態: 稼働中" : "状態: 停止中")
                            Spacer()
                        }

                        if tcpRunning {
                            HStack {
                                Text("平均レイテンシ:")
                                Text("\(String(format: "%.1f", averageLatency * 1000))ms")
                                    .foregroundColor(averageLatency > 0.1 ? .orange : .green)
                                Spacer()
                            }

                            HStack {
                                Text("エラー率:")
                                Text("\(String(format: "%.2f", errorRate * 100))%")
                                    .foregroundColor(errorRate > 0.05 ? .red : .green)
                                Spacer()
                            }
                        }

                        Text("Network.framework の NWListener を使用")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                }
                .background(Color.gray.opacity(0.1))
                .cornerRadius(8)
                
                // HTTP (9801, 多重化) Status
                VStack(alignment: .leading) {
                    Text("HTTP (9801)").font(.headline)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            statusIndicator(color: httpRunning ? .green : .gray)
                            Text(httpRunning ? "状態: 稼働中" : "状態: 停止中")
                            Spacer()
                        }

                        if httpRunning {
                            HStack {
                                Text("平均レイテンシ:")
                                Text("\(String(format: "%.1f", averageLatency * 1000))ms")
                                    .foregroundColor(averageLatency > 0.1 ? .orange : .green)
                                Spacer()
                            }

                            HStack {
                                Text("エラー率:")
                                Text("\(String(format: "%.2f", errorRate * 100))%")
                                    .foregroundColor(errorRate > 0.05 ? .red : .green)
                                Spacer()
                            }
                        }

                        Text("POST /api/sstp/v1 エンドポイントを提供")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                }
                .background(Color.gray.opacity(0.1))
                .cornerRadius(8)
                
                // XPC Status
                VStack(alignment: .leading) {
                    Text("XPC (jp.ourin.sstp)").font(.headline)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            statusIndicator(color: xpcRunning ? .green : .gray)
                            Text(xpcRunning ? "状態: 稼働中" : "状態: 停止中")
                            Spacer()
                        }

                        if xpcRunning {
                            HStack {
                                Text("平均レイテンシ:")
                                Text("\(String(format: "%.1f", averageLatency * 1000))ms")
                                    .foregroundColor(averageLatency > 0.1 ? .orange : .green)
                                Spacer()
                            }

                            HStack {
                                Text("エラー率:")
                                Text("\(String(format: "%.2f", errorRate * 100))%")
                                    .foregroundColor(errorRate > 0.05 ? .red : .green)
                                Spacer()
                            }
                        }

                        Text("machService 経由の直接通信")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                }
                .background(Color.gray.opacity(0.1))
                .cornerRadius(8)
                
                // Technical Notes
                VStack(alignment: .leading) {
                    Text("技術仕様").font(.headline)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("• Network.framework を使用（Apple推奨、ソケット代替）")
                        Text("• 技術選定ノート TN3151 準拠")
                        Text("• ローカルネットワーク権限が必要")
                        Text("• TeamID/コード署名によるXPC権限制御")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding()
                }
                .background(Color.gray.opacity(0.1))
                .cornerRadius(8)
                
                Spacer()
            }
            .padding()
        }
        .onAppear {
            startUpdating()
        }
        .onDisappear {
            updateTimer?.invalidate()
        }
    }
    
    @ViewBuilder
    private func statusIndicator(color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .overlay(
                Circle()
                    .stroke(color.opacity(0.3), lineWidth: 2)
                    .scaleEffect(1.5)
                    .opacity(color == .green ? 1 : 0)
                    .animation(.easeInOut(duration: 1).repeatForever(), value: color == .green)
            )
    }
    
    private func startUpdating() {
        // 初回の状態取得
        updateStatus()

        // 定期的に状態を更新
        updateTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            self.updateStatus()
        }
    }

    private func updateStatus() {
        guard let server = externalServer else { return }

        // サーバーの稼働状態を取得（TCP/HTTP は 9801 単一ポートで多重化）
        tcpRunning = server.tcpRunning
        httpRunning = server.httpRunning
        xpcRunning = server.xpc.isRunning

        // メトリクスを取得
        averageLatency = ServerMetrics.shared.averageLatency
        errorRate = ServerMetrics.shared.errorRate
    }
}
