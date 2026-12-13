import Foundation
import Testing
@testable import Ourin

@MainActor
struct PropertyUUIDTests {
    private let sharedID = "pYbu9A2/usq79fuZSgGQHQ=="
    private let shellID = "ahcJFsvp/vac7/7XXhVhXA=="

    private func descriptor(_ directory: URL, name: String, suffix: String? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let text = "charset,UTF-8\nname,\(name)\n" + (suffix.map { "uuid_base,\($0)\n" } ?? "")
        try text.write(to: directory.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
    }

    private func fixture(_ body: (URL, [Ghost]) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ghosts = try ["first", "second"].map { folder in
            let url = root.appendingPathComponent(folder)
            try descriptor(url.appendingPathComponent("ghost/master"), name: "Shared", suffix: "Identity")
            return Ghost(name: folder, path: url.path, homeurl: "https://ignored.invalid/")
        }
        try body(root, ghosts)
    }

    @Test func ghostSelectorsRespectListOrderAndLiteralNames() throws {
        try fixture { root, ghosts in
            let manager = PropertyManager()
            let shell = root.appendingPathComponent("shell/master")
            try descriptor(shell, name: "Blue", suffix: "Shell")
            manager.register("currentghost", provider: GhostPropertyProvider(
                mode: .currentghost, ghosts: ghosts, activeIndices: [1],
                shells: [Shell(name: "Blue", path: shell.path)]))
            manager.register("ghostlist", provider: GhostPropertyProvider(
                mode: .ghostlist, ghosts: ghosts, activeIndices: [1]))
            manager.register("activeghostlist", provider: GhostPropertyProvider(
                mode: .activeghostlist, ghosts: ghosts, activeIndices: [1, 0]))
            #expect(manager.get("ghost.uuid") == sharedID)
            #expect(manager.get("currentghost.uuid_base") == "Identity")
            #expect(manager.get("ghostlist.current.uuid") == sharedID)
            #expect(manager.get("ghostlist.index(1).uuid_base") == "Identity")
            #expect(manager.get("GHOSTLIST(\(sharedID)).NAME") == "first")
            #expect(manager.get("ghostlist(\(sharedID.lowercased())).name") == nil)
            #expect(manager.get("activeghostlist(\(sharedID)).name") == "second")
            #expect(manager.get("activeghostlist.current.uuid") == sharedID)
            #expect(manager.get("activeghostlist.index(0).uuid_base") == "Identity")
            #expect(manager.get("shell.uuid") == shellID)
            #expect(manager.get("currentghost.shelllist(Blue).uuid_base") == "Shell")
            #expect(manager.get("currentghost.shelllist.index(0).uuid") == shellID)
            #expect(manager.get("currentghost.shelllist(\(shellID)).name") == nil)

            let literal = Ghost(name: sharedID, path: root.appendingPathComponent("absent").path)
            let list = GhostPropertyProvider(mode: .ghostlist, ghosts: ghosts + [literal], activeIndices: [])
            #expect(list.get(key: "(\(sharedID)).index") == "2")
            #expect(list.get(key: "(\(sharedID)).uuid") == nil)
        }
    }

    @Test func activeInventoryFollowsAdditionPromotionAndRemoval() throws {
        try fixture { _, ghosts in
            let manager = PropertyManager()
            let first = ghosts[0].path
            let second = ghosts[1].path
            manager.updateRunningGhosts(paths: [first], installed: [ghosts[0]])
            #expect(manager.get("ghostlist.count") == "1")
            #expect(manager.get("activeghostlist.index(1).uuid") == nil)
            manager.updateRunningGhosts(paths: [first, second, first], installed: ghosts)
            #expect(manager.get("ghostlist.count") == "2")
            #expect(manager.get("activeghostlist.count") == "2")
            #expect(manager.get("activeghostlist.index(1).uuid") == sharedID)
            #expect(manager.get("activeghostlist(\(sharedID)).name") == "first")
            manager.updateRunningGhosts(paths: [second])
            #expect(manager.get("activeghostlist.count") == "1")
            #expect(manager.get("activeghostlist(\(sharedID)).name") == "second")
            #expect(manager.get("currentghost.name") == "second")
            manager.updateRunningGhosts(paths: [])
            #expect(manager.get("activeghostlist.count") == "0")
            #expect(manager.get("activeghostlist(\(sharedID)).name") == nil)
            #expect(manager.get("ghostlist(\(sharedID)).name") == "first")
        }
    }

    @Test func propertiesReturnTheDescriptorURLsExactlyAsWritten() throws {
        try fixture { root, ghosts in
            let folder = root.appendingPathComponent("first/ghost/master")
            let repo = "https://github.com/Taromati2/Taromati2"
            let info = "https://raw.githubusercontent.com/Taromati2/Taromati2/master/.ukagaka/"
            let url = folder.appendingPathComponent("descript.txt")
            try "name,A\ngithubrepo,\(repo)\n".write(to: url, atomically: true, encoding: .utf8)
            let manager = PropertyManager()
            manager.updateRunningGhosts(paths: [ghosts[0].path], installed: ghosts)
            #expect(manager.get("ghost.uuid") == "R5dVNluBvKjtQqjP0dAuoA==")
            #expect(manager.get("ghost.metainfo") == nil)
            #expect(manager.get("ghost.githubrepo") == repo)
            let raw = String(info.dropLast())
            try "name,A\ngithubrepo,\(repo)\nmetainfo,\(raw)\n".write(to: url, atomically: true, encoding: .utf8)
            #expect(manager.get("ghostlist.index(0).metainfo") == raw)
            #expect(manager.get("activeghostlist.current.uuid") == "pDeIM37TpgTWX0eJ4bxQpQ==")
        }
    }

    @Test func invalidationDropsAProviderBuiltDuringReload() {
        var attempts = 0
        weak var pending: LazyPropertyProvider?
        let provider = LazyPropertyProvider {
            attempts += 1
            if attempts == 1 { pending?.invalidate() }
            return GhostPropertyProvider(mode: .ghostlist, ghosts: [
                Ghost(name: attempts == 1 ? "original" : "replacement", path: "example")
            ], activeIndices: [0])
        }
        pending = provider
        #expect(provider.get(key: "index(0).name") == "replacement")
        #expect(provider.get(key: "count") == "1")
        #expect(attempts == 2)
    }

    @Test func sessionHistoryResolvesLocalRecordsWithoutStoringUUIDs() throws {
        try fixture { root, ghosts in
            let balloon = root.appendingPathComponent("balloon")
            try descriptor(balloon, name: "Blue", suffix: "Shell")
            let skin = Balloon(directory: balloon)
            let manager = PropertyManager()
            manager.register("balloonlist", provider: BalloonPropertyProvider(mode: .balloonlist, balloons: [skin]))
            manager.register("currentghost.balloon", provider: BalloonPropertyProvider(mode: .currentBalloon, balloons: [skin]))
            #expect(manager.get("balloonlist(\(shellID)).name") == "Blue")
            #expect(manager.get("balloonlist.index(0).uuid_base") == "Shell")
            #expect(manager.get("currentghost.balloon.uuid") == shellID)
            #expect(manager.get("history.balloon.count") == "0")
            manager.recordBalloonUse(directory: balloon)
            manager.recordBalloonUse(directory: balloon)
            #expect(manager.get("history.balloon.count") == "1")
            #expect(manager.get("history.balloon(\(shellID)).name") == "Blue")
            try descriptor(balloon, name: "Balloon")
            #expect(manager.get("history.balloon(\(shellID)).name") == nil)
            #expect(manager.get("history.balloon.index(0).uuid_base") == nil)

            let history = HistoryPropertyProvider()
            history.record(ghosts[1])
            history.record(ghosts[0])
            history.record(ghosts[1])
            #expect(history.get(key: "ghost.count") == "2")
            #expect(history.get(key: "ghost(\(sharedID)).name") == "second")
            #expect(history.get(key: "ghost.index(1).uuid_base") == "Identity")
            let plugin = PropertyPlugin(name: "Plugin", path: "/fixture/plugin.dll", id: "guid", uuid: sharedID)
            history.record(plugin)
            history.installedPlugins = { [plugin] }
            #expect(history.get(key: "plugin(\(sharedID)).id") == "guid")
            #expect(history.get(key: "plugin(guid).uuid") == sharedID)
            history.installedPlugins = { [] }
            #expect(history.get(key: "plugin(\(sharedID)).name") == nil)
            #expect(history.get(key: "plugin(guid).name") == "Plugin")
        }
    }

    @Test func rateSelectionSkipsUnrecordedDuplicatesAndPreservesNamePriority() throws {
        try fixture { _, ghosts in
            var entry = RateOfUseEntry(name: "previous name", boottime: 5)
            entry.ghostPath = URL(fileURLWithPath: ghosts[1].path).standardizedFileURL.path
            let rates = RateOfUsePropertyProvider(entries: [entry], installedGhosts: { ghosts })
            #expect(rates.get(key: "(\(sharedID)).boottime") == "5")
            let literal = RateOfUseEntry(name: sharedID, boottime: 2)
            let duplicate = RateOfUsePropertyProvider(entries: [entry, literal], installedGhosts: { ghosts })
            #expect(duplicate.get(key: "(\(sharedID)).boottime") == "2")
            let removed = RateOfUsePropertyProvider(entries: [entry], installedGhosts: { [ghosts[0]] })
            #expect(removed.get(key: "(\(sharedID)).boottime") == nil)
        }
    }
}
