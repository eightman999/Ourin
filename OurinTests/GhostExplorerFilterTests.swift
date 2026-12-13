import AppKit
import SwiftUI
import Testing
@testable import Ourin

struct GhostExplorerFilterTests {
    private func fixture(_ body: (UserDefaults, [NarPackageItem]) throws -> Void) throws {
        let suite = "GhostExplorerFilter.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try TestGhostFixture.makeRoot("ourin-explorer-filter")
        defer { try? FileManager.default.removeItem(at: root) }
        try body(defaults, makeItems(in: root))
    }

    private func makeItems(in root: URL) throws -> [NarPackageItem] {
        try ["alpha", "beta", "gamma"].map { folder in
            let url = root.appendingPathComponent(folder, isDirectory: true)
            let master = url.appendingPathComponent("ghost/master", isDirectory: true)
            try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
            let text = """
            charset,UTF-8
            name,同名
            sakura.name,さくら
            kero.name,\(folder == "beta" ? "うにゅう" : "けろ")
            craftman,\(folder == "beta" ? "AuthorABC" : "other")
            craftmanw,\(folder == "beta" ? "ガラス" : "別作者")
            homeurl,https://notsearchable.invalid/
            """
            try text.write(to: master.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
            return NarPackageItem(type: "ghost", name: folder, path: url)
        }
    }

    @Test func searchAcrossColumnsFoldsWidthsKanaAndCase() throws {
        try fixture { defaults, items in
            var catalog = GhostExplorerCatalog(defaults: defaults)
            catalog.reload(items)
            for query in ["同名　ＡＵＴＨＯＲabc ＢＥＴＡ",
                          "さく  ｳﾆｭｳ", "ｻｸﾗ　がらす", "ｶﾞﾗｽ", "BETA　ウニュウ"] {
                catalog.query = query
                #expect(catalog.visible.map(\.path) == [items[1].path])
            }
            for query in ["notsearchable", "beta ケロ", "alpha authorabc"] {
                catalog.query = query
                #expect(catalog.visible.isEmpty)
            }
            catalog.query = " 　 "
            #expect(catalog.visible.count == 3)
        }
    }

    @Test func startupRestoresPreviousAndRevealsOtherMatchesWithoutLaunchingHiddenRows() throws {
        try fixture { defaults, items in
            var regular = GhostExplorerCatalog(defaults: defaults)
            regular.reload(items)
            regular.toggle(regular.entries[0])
            regular.favoritesOnly = true
            GhostExplorerCatalog.rememberRunning([items[1].path, items[0].path], defaults: defaults)
            var startup = GhostExplorerCatalog(defaults: defaults, startup: true)
            startup.reload(Array(items.reversed()))
            #expect(startup.favoritesOnly)
            #expect(startup.groups.map(\.title) == ["", "前回起動"])
            let selection = startup.initialSelection
            #expect(selection == [items[0].path.path, items[1].path.path])
            #expect(startup.launchPaths(selection: selection, installed: items) == [items[1].path, items[0].path])
            #expect(startup.launchPaths(selection: selection, installed: [items[0]]) == [items[0].path])
            startup.query = "gamma"
            #expect(startup.groups.map(\.title) == ["ハート以外"])
            #expect(startup.launchPaths(selection: selection, installed: items).isEmpty)
            #expect(startup.launchPaths(selection: [items[2].path.path], installed: items) == [items[2].path])
            regular.query = "gamma"
            #expect(regular.visible.isEmpty)
            startup.query = "beta"
            #expect(startup.groups.map(\.title) == ["前回起動"])
            startup.query = "notsearchable"
            #expect(startup.groups.isEmpty)
            startup.query = ""
            #expect(startup.initialSelection == selection)
            #expect(startup.favorites == [items[0].path.path])
        }
    }

    @Test func noFavoritesDoesNotStrandStartupSelection() throws {
        try fixture { defaults, items in
            GhostExplorerCatalog.rememberRunning([items[2].path], defaults: defaults)
            var startup = GhostExplorerCatalog(defaults: defaults, startup: true)
            startup.reload(items)
            startup.favoritesOnly = true
            #expect(startup.groups.map(\.title) == ["前回起動", "ハート以外"])
            #expect(startup.visible.map(\.path) == [items[2].path, items[0].path, items[1].path])
            startup.reload([items[0], items[1]])
            #expect(startup.groups.map(\.title) == ["ハート以外"])
            #expect(startup.initialSelection == [items[0].path.path])
            startup.favoritesOnly = false
            #expect(startup.groups.map(\.title) == [""])
        }
    }

    @MainActor
    @Test func startupPanelRestoresSelectionAndFiltersThroughSearchField() async throws {
        let suite = "GhostExplorerStartup.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try TestGhostFixture.makeRoot("ourin-explorer-startup")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try makeItems(in: root)
        var catalog = GhostExplorerCatalog(defaults: defaults)
        catalog.reload(items)
        catalog.toggle(catalog.entries[0])
        catalog.favoritesOnly = true
        GhostExplorerCatalog.rememberRunning([items[1].path, items[0].path], defaults: defaults)

        var launches: [[URL]] = []
        var cancellations = 0
        @MainActor func openPanel() -> GhostExplorerPanel {
            let panel = GhostExplorerWindow.makePanel(startup: true, defaults: defaults,
                installedItems: { items }, start: { launches.append($0) })
            panel.cancelStartup = { cancellations += 1 }
            panel.identifier = .init(suite)
            panel.isExcludedFromWindowsMenu = true
            panel.alphaValue = 0
            panel.orderBack(nil)
            return panel
        }
        @MainActor func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
            if let match = view as? T { return match }
            for child in view?.subviews ?? [] {
                if let match = find(type, in: child) { return match }
            }
            return nil
        }
        @MainActor func waitForLayout(_ panel: GhostExplorerPanel, until ready: () -> Bool) async throws {
            for _ in 0..<100 {
                panel.contentView?.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try #require(ready())
        }
        @MainActor func focusSearch(_ panel: GhostExplorerPanel, _ field: NSSearchField) throws -> NSTextView {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control,
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{06}",
                charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
            #expect(panel.performKeyEquivalent(with: event))
            let editor = try #require(field.currentEditor() as? NSTextView)
            #expect(panel.firstResponder === editor)
            return editor
        }

        let panel = openPanel()
        defer { panel.close() }
        try await waitForLayout(panel) {
            find(NSTableView.self, in: panel.contentView)?.numberOfSelectedRows == 2
        }
        let table = try #require(find(NSTableView.self, in: panel.contentView))
        let field = try #require(find(NSSearchField.self, in: panel.contentView))
        let delegate = try #require(field.delegate as? GhostSearchField.Coordinator)
        // alpha is a favorite, beta follows the previous-session section header. gamma is hidden.
        let rows = table.numberOfRows
        #expect(rows == 3)
        #expect(table.selectedRowIndexes == IndexSet([0, 2]))
        let editor = try focusSearch(panel, field)
        field.stringValue = "gamma"
        #expect(delegate.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await waitForLayout(panel) {
            panel.firstResponder === table && table.numberOfRows == 2 && table.numberOfSelectedRows == 0
        }
        #expect(field.stringValue == "gamma")
        let activeEditor = try focusSearch(panel, field)
        #expect(delegate.control(field, textView: activeEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        try await waitForLayout(panel) { table.numberOfRows == rows }
        #expect(field.stringValue.isEmpty && cancellations == 0)
        #expect(delegate.control(field, textView: activeEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(cancellations == 1)

        // A new hosting controller must restore persisted choices, not the last search.
        let reopened = openPanel()
        defer { reopened.close() }
        try await waitForLayout(reopened) {
            find(NSTableView.self, in: reopened.contentView)?.numberOfSelectedRows == 2
        }
        let restored = try #require(find(NSTableView.self, in: reopened.contentView))
        #expect(restored.numberOfRows == rows)
        #expect(restored.selectedRowIndexes == IndexSet([0, 2]))
        #expect(find(NSSearchField.self, in: reopened.contentView)?.stringValue == "")
        #expect(launches.isEmpty)
    }

    @MainActor
    @Test func searchCommandsClearReturnToListAndCloseWithoutLaunching() async throws {
        let panel = GhostExplorerPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 320),
                                       styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let field = NSSearchField(frame: NSRect(x: 10, y: 8, width: 270, height: 24))
        let table = NSTableView(frame: NSRect(x: 0, y: 40, width: 500, height: 280))
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        panel.contentView?.addSubview(field)
        panel.contentView?.addSubview(table)
        var query = "test"
        let coordinator = GhostSearchField.Coordinator(Binding(get: { query }, set: { query = $0 }))
        let editor = NSTextView()
        var cancelled = 0
        panel.cancelStartup = { cancelled += 1 }
        field.stringValue = query
        let clear = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        #expect(clear)
        #expect(query.isEmpty && field.stringValue.isEmpty && cancelled == 0)
        field.stringValue = "another"
        let enter = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(enter)
        #expect(query == "another")
        #expect(panel.firstResponder === table)
        #expect(cancelled == 0)
        field.stringValue = ""
        _ = coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        #expect(cancelled == 1)
    }
}
