import AppKit
import Testing
@testable import Ourin

struct GhostExplorerTests {
    @MainActor
    @Test func openCommandShowsReusableExplorerWindow() async throws {
        let root = try TestGhostFixture.makeRoot("ourin-explorer")
        defer { try? FileManager.default.removeItem(at: root) }
        let ghost = GhostManager(ghostURL: root)
        defer { _ = ghost.shutdown() }
        func visibleExplorer() -> NSWindow? {
            NSApp.windows.first { $0.identifier?.rawValue == "GhostExplorerWindow" && $0.isVisible }
        }
        ghost.runScript(#"\![open,ghostexplorer]\e"#)
        try await waitUntil(timeoutNanoseconds: 3_000_000_000) { visibleExplorer() != nil }
        let window = try #require(visibleExplorer())
        defer { window.close() }
        #expect(window.contentViewController != nil)
        window.close()
        #expect(visibleExplorer() == nil)
        GhostExplorerWindow.show()
        #expect(visibleExplorer() === window)
    }

    @Test
    func favoritesFollowFoldersAcrossRescanAndFilteredRemoval() throws {
        let suite = "GhostExplorerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }

        func item(_ folder: String) -> NarPackageItem {
            NarPackageItem(type: "ghost", name: folder, path: root.appendingPathComponent(folder))
        }
        for folder in ["alpha", "beta"] {
            let master = item(folder).path.appendingPathComponent("ghost/master")
            try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
            try "charset,UTF-8\nname,同名\n".write(
                to: master.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8
            )
        }

        var catalog = GhostExplorerCatalog(defaults: defaults)
        catalog.reload([item("beta"), item("alpha")])
        #expect(catalog.visible.map(\.name) == ["同名", "同名"])
        let beta = try #require(catalog.visible.last)
        #expect(beta.path.lastPathComponent == "beta")
        catalog.toggle(beta)
        catalog.favoritesOnly = true
        #expect(catalog.visible.map(\.id) == [beta.id])

        var reopened = GhostExplorerCatalog(defaults: defaults)
        reopened.favoritesOnly = true
        reopened.reload([item("alpha")])
        #expect(reopened.visible.isEmpty)
        reopened.reload([item("alpha"), item("beta")])
        #expect(reopened.visible.map(\.id) == [beta.id])
        let favorite = try #require(reopened.visible.first)
        reopened.toggle(favorite)
        #expect(reopened.visible.isEmpty)
        #expect(GhostExplorerCatalog(defaults: defaults).favorites.isEmpty)
        reopened.favoritesOnly = false
        #expect(reopened.visible.count == 2)
    }

    @Test
    func missingDescriptorFallsBackToFolderAndOtherPackageTypesAreExcluded() throws {
        let suite = "GhostExplorerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        var catalog = GhostExplorerCatalog(defaults: defaults)
        catalog.reload([
            NarPackageItem(type: "ghost", name: suite, path: url),
            NarPackageItem(type: "plugin", name: "plugin", path: url.appendingPathComponent("plugin"))
        ])
        #expect(catalog.visible.map(\.name) == [suite])
        #expect(catalog.favorites.isEmpty)
    }
}
