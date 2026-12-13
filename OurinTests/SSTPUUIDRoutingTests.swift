import AppKit
import Foundation
import Testing
@testable import Ourin

private let packageA = "R5dVNluBvKjtQqjP0dAuoA=="
private let packageB = "AAAAAAAAAAAAAAAAAAAAAA=="

private struct UUIDRegistry: SstpRoutingRegistry {
    let targets: [SstpGhostTarget]

    init(_ targets: [SstpGhostTarget] = [target("a", packageA, 1), target("b", packageB, 2)]) {
        self.targets = targets
    }

    static func target(_ id: String, _ uuid: String, _ window: UInt, visible: Bool = true,
                       sakura: String = "Same") -> SstpGhostTarget {
        .init(sessionID: id, fmoID: "fmo-" + id, sakura: sakura, kero: "Kero-" + id,
              name: "Title-" + id, folder: "Folder-" + id, uuid: uuid, visible: visible, hwnd: window)
    }

    func runningTargets(includeUUID: Bool, includeWindow: Bool) -> [SstpGhostTarget] { targets }
    func matches(id: String?, receiverGhostName: String?) -> Bool { id == "a" }
    func hasGhosts() -> Bool { !targets.isEmpty }
    func contains(ghostName: String) -> Bool { targets.contains { $0.name == ghostName } }
    func allGhostNames() -> [String] { targets.map(\.name) }
    func packageNames(sessionID: String?) -> SstpPackageNames? {
        guard let selected = targets.first(where: { sessionID == nil || $0.sessionID == sessionID }) else { return nil }
        return SstpPackageNames(sakura: selected.sakura, kero: selected.kero ?? "", ghost: selected.name,
                                shell: "shell-" + selected.sessionID, balloon: "balloon-" + selected.sessionID)
    }
    func packageList(prefix: String, field: String, sessionID: String?) -> [String] {
        switch prefix {
        case "ghostlist": return field == "uuid" ? [packageB, packageA] : ["B", "A"]
        case "balloonlist": return [packageA]
        case "currentghost.shelllist": return sessionID == "b" ? [packageB] : []
        default: return []
        }
    }
}

extension SSTPDispatcherTests {
    @Test @MainActor func uuidPlaybackOnlyReachesSelectedSameNameSession() throws {
        let root = try TestGhostFixture.makeRoot("ourin-sstp-uuid")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = GhostManager(ghostURL: root.appendingPathComponent("one"))
        let second = GhostManager(ghostURL: root.appendingPathComponent("two"))
        first.ghostConfig = GhostConfiguration(name: "Title", sakuraName: "Same", keroName: "Kero")
        second.ghostConfig = first.ghostConfig
        func descriptor(_ base: URL, _ subpath: String, _ content: String) throws {
            let directory = base.appendingPathComponent(subpath, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try ("charset,UTF-8\n" + content + "\n").write(
                to: directory.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        }
        try descriptor(first.ghostURL, "ghost/master", "name,Title\nmetainfo,https://raw.githubusercontent.com/Taromati2/Taromati2/master/.ukagaka/")
        try descriptor(second.ghostURL, "ghost/master", "name,Title\nhomeurl,https://earlduant.web.fc2.com/LostYouSomewhere/")
        try descriptor(first.ghostURL, "shell/master", "name,first only")
        try descriptor(second.ghostURL, "shell/master", "name,white")
        try descriptor(second.ghostURL, "shell/extra", "name,extra")
        let secondID = "m4n64KPs99B4GodmLythlw=="
        let application = NSApplication.shared
        let previousDelegate = application.delegate
        let delegate = (previousDelegate as? AppDelegate) ?? AppDelegate()
        let previousPrimary = delegate.ghostManager
        let previousAdditional = delegate.additionalGhosts
        application.delegate = delegate
        delegate.ghostManager = first
        delegate.additionalGhosts = [second]
        let a = EventBridge.shared.register(runtime: nil, ghostManager: first)
        let b = EventBridge.shared.register(runtime: nil, ghostManager: second)
        defer {
            EventBridge.shared.unregister(a)
            EventBridge.shared.unregister(b)
            delegate.ghostManager = previousPrimary
            delegate.additionalGhosts = previousAdditional
            application.delegate = previousDelegate
            _ = first.shutdown()
            _ = second.shutdown()
        }
        let registry = LiveSstpRoutingRegistry.live
        func execute(_ command: String) -> String {
            let raw = ["EXECUTE SSTP/1.4", "Sender: OurinExample", "Charset: UTF-8",
                       "ReceiverGhostUUID: \(secondID)", "Command: \(command)", "", ""].joined(separator: "\r\n")
            let request = SSTPParser.parseRequest(text: raw)
            return SSTPDispatcher.dispatchExternal(request: request, bridge: bridge, routingRegistry: registry)
        }
        #expect(execute("GetShellName").hasSuffix("\r\n\r\nwhite\r\n"))
        #expect(execute("GetShellNameList").hasSuffix("\r\n\r\nextra\r\nwhite\r\n"))
        let extra = try #require(UkagakaPackageIdentity(descriptor: ["name": "extra"]).uuid)
        #expect(execute("GetShellUUIDList").hasSuffix("\r\n\r\n\(extra)\r\n1Qj+Rc7K9lOQSg53QIS7XA==\r\n"))
        let req = SSTPParser.parseRequest(text: """
        SEND SSTP/1.4
        Sender: UnitTest
        ReceiverGhostName: \(secondID)
        Option: notranslate
        IfGhost: \(packageA)
        Script: first-only
        IfGhost: \(secondID)
        Script: second-only
        """)
        let result = SSTPDispatcher.dispatchExternal(request: req, bridge: bridge, routingRegistry: registry)
        #expect(result.contains("Script: second-only"))
        #expect(first.backlogEntries.isEmpty)
        #expect(second.backlogEntries.map(\.text) == ["second-only"])
        let broadcast = SSTPRequest(method: "SEND", version: req.version,
                                    headerEntries: req.headerEntries.filter { $0.key != "ReceiverGhostName" })
        _ = SSTPDispatcher.dispatchExternal(request: broadcast, bridge: bridge, routingRegistry: registry)
        #expect(first.backlogEntries.map(\.text) == ["first-only"])
        #expect(second.backlogEntries.map(\.text) == ["second-only", "second-only"])
    }

    @Test func uuidSelectorPinsSessionInPriorityOrder() throws {
        let registry = UUIDRegistry()
        for (headers, selected) in [
            ("receiverghostuuid: \(packageB)\nReceiverGhostName: Title-a", "b"),
            ("ReceiverGhostHWnd: 0x1\nReceiverGhostUUID: \(packageB)", "a"),
            ("ReceiverGhostHWnd: 0\nReceiverGhostUUID: \(packageB)", "b"),
            ("ReceiverGhostUUID: missing\nReceiverGhostName: Folder-b", "b"),
            ("ReceiverGhostName: \(packageB)", "b"),
            ("ReceiverGhostName: Same", "a")
        ] {
            var req = SSTPParser.parseRequest(text: "SEND SSTP/1.4\nSender: Test\n\(headers)\n\n")
            let reqResolved = req.prepareRouting(using: registry)
            #expect(reqResolved)
            #expect(req.route.receiver?.sessionID == selected)
            #expect(req.route.allows(sessionID: selected))
            #expect(!req.route.allows(sessionID: selected == "a" ? "b" : "a"))
        }
        let named = UUIDRegistry.target("literal", packageA, 4, sakura: packageB)
        let overlap = UUIDRegistry(registry.targets + [named])
        var literal = SSTPRequest(headers: ["ReceiverGhostName": packageB])
        let literalResolved = literal.prepareRouting(using: overlap)
        #expect(literalResolved)
        #expect(literal.route.receiver?.sessionID == "literal")
        var dedicated = SSTPRequest(headers: ["ReceiverGhostUUID": packageB])
        let dedicatedResolved = dedicated.prepareRouting(using: overlap)
        #expect(dedicatedResolved)
        #expect(dedicated.route.receiver?.sessionID == "b")
    }

    @Test func uuidMissingDoesNotDispatchOrActivateAnyGhost() {
        let spy = SpySstpDispatcherHost()
        var calls = 0
        bridge.liveGhostResolver = { _, _, _, _ in calls += 1; return nil }
        for registry in [UUIDRegistry(), UUIDRegistry([])] {
            for selector in ["ReceiverGhostUUID:", "ReceiverGhostUUID: Same",
                             "ReceiverGhostUUID: \(packageA.lowercased())",
                             "ReceiverGhostName: \(packageA.lowercased())", "ReceiverGhostHWnd: 888"] {
                let req = SSTPParser.parseRequest(text: "SEND SSTP/1.4\nSender: test\nEvent: OnTest\nX-Force-Activate-Me: 1\n\(selector)\n\n")
                let result = SSTPDispatcher.dispatchExternal(request: req, host: spy, bridge: bridge, routingRegistry: registry)
                #expect(result.hasPrefix("SSTP/1.4 404"))
            }
        }
        #expect(calls == 0)
        #expect(spy.effects.isEmpty)
    }

    @Test func uuidOwnedIdentityAndSessionHeaderCannotBeSpoofed() {
        let spy = SpySstpDispatcherHost()
        var received: [[String: String]] = []
        bridge.liveGhostResolver = { _, _, _, headers in
            received.append(headers)
            return .init(status: 200, headers: ["Surface": "2"], value: "test")
        }
        for (id, origin, level) in [("a", "http://localhost", "external"), ("b", "http://localhost", "local"),
                                    ("fmo-b", "http://localhost", "local"), ("b", "https://example.org", "external"),
                                    (packageB, "http://localhost", "external")] {
            let req = SSTPParser.parseRequest(text: """
            SEND SSTP/1.4
            Sender: test
            Event: OnTest
            Option: nodescript
            ReceiverGhostUUID: \(packageB)
            ReceiverGhostName: Title-a
            ID: \(id)
            Ourin-SSTP-Resolved-Session: a
            OURIN-SSTP-RESOLVED-SESSION: a
            """)
            let result = SSTPDispatcher.dispatchExternal(request: req, origin: origin, host: spy, bridge: bridge,
                                                         routingRegistry: UUIDRegistry())
            #expect(result.hasPrefix("SSTP/1.4 200"))
            #expect(!result.lowercased().contains(SstpGhostTarget.sessionHeader.lowercased()))
            #expect(received.last?["SecurityLevel"] == level)
            #expect(received.last?[SstpGhostTarget.sessionHeader] == "b")
            #expect(spy.effects.last?.requestHeaders[SstpGhostTarget.sessionHeader] == "b")
            #expect(spy.effects.last?.requestHeaders["OURIN-SSTP-RESOLVED-SESSION"] == nil)
        }
        let unpinned = SSTPParser.parseRequest(text: "SEND SSTP/1.4\nSender: test\nEvent: OnTest\nOption: nodescript\nOurin-SSTP-Resolved-Session: b\nourin-sstp-resolved-session: b")
        _ = SSTPDispatcher.dispatch(request: unpinned, host: spy, bridge: bridge, routingRegistry: UUIDRegistry())
        #expect(received.count == 6)
        #expect(received.last?[SstpGhostTarget.sessionHeader] == nil)
        #expect(spy.effects.last?.requestHeaders["ourin-sstp-resolved-session"] == nil)
        #expect(spy.effects.last?.requestHeaders[SstpGhostTarget.sessionHeader] == nil)
    }

    @Test func ifGhostUUIDUsesDisplayedSessionAndRetainsFallbackOrder() {
        let first = UUIDRegistry.target("a", packageA, 1, visible: false)
        for visible in [false, true] {
            let second = UUIDRegistry.target("b", packageA, 2, visible: visible)
            let registry = UUIDRegistry([first, second])
            let req = SSTPParser.parseRequest(text: """
            SEND SSTP/1.4
            Sender: test
            Option: nodescript
            ReceiverGhostUUID: \(packageA)
            Script: default
            IfGhost: \(packageA.lowercased())
            Script: wrong
            IfGhost: Same,Kero-b
            Script: pair
            IfGhost: \(packageA)
            Script: uuid
            """)
            let response = SSTPDispatcher.dispatch(request: req, bridge: bridge, routingRegistry: registry)
            #expect(response.contains(visible ? "Script: pair" : "Script: uuid"))
            var pinned = req
            pinned.appendHeader("ReceiverGhostHWnd", "1")
            let hidden = SSTPDispatcher.dispatch(request: pinned, bridge: bridge, routingRegistry: registry)
            #expect(hidden.contains(visible ? "Script: default" : "Script: uuid"))
        }
    }

    @Test func uuidExecuteNamesUseTheSelectedManager() {
        for (command, expected) in [("GetName", "Same,Kero-b"), ("GetGhostName", "Title-b"),
                                    ("GetShellName", "shell-b"), ("GetBalloonName", "balloon-b")] {
            let request = SSTPRequest(method: "EXECUTE", version: "SSTP/1.4",
                                      headers: ["Command": command, "ReceiverGhostUUID": packageB])
            let wire = SSTPDispatcher.dispatch(request: request, bridge: bridge, routingRegistry: UUIDRegistry())
            #expect(wire.contains("Reference0: " + expected + "\r\n"))
            #expect(wire.hasSuffix("\r\n\r\n" + expected + "\r\n"))
            #expect(!wire.contains(SstpGhostTarget.sessionHeader))
        }
    }

    @Test func uuidListsFollowPackageOrderAndSelectedShell() {
        for (command, expected) in [("GetGhostNameList", "B\r\nA"), ("GetGhostUUIDList", packageB + "\r\n" + packageA),
                                    ("GetBalloonUUIDList", packageA), ("GetShellUUIDList", packageB)] {
            let req = SSTPRequest(method: "EXECUTE", version: "SSTP/1.4",
                                  headers: ["Command": command, "ReceiverGhostUUID": packageB])
            let response = SSTPDispatcher.dispatch(request: req, bridge: bridge, routingRegistry: UUIDRegistry())
            #expect(response.hasSuffix("\r\n\r\n" + expected + "\r\n"))
        }
    }
}
