import Foundation
import Testing
@testable import Ourin

@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct UkagakaPackageIdentityTests {
    @Test func uuidUsesRawDescriptorInSpecificationOrder() throws {
        // Published UKADOC reference and independent MD5/Base64 test vectors.
        var fields = [
            "metainfo": "https://raw.githubusercontent.com/Taromati2/Taromati2/master/.ukagaka/",
            "githubrepo": "https://github.com/another/project",
            "homeurl": "https://example.org/content/?v=1",
            "name": "あおい"
        ]
        func id() -> String? { UkagakaPackageIdentity(descriptor: fields).uuid }
        #expect(id() == "R5dVNluBvKjtQqjP0dAuoA==")
        fields["metainfo"]?.removeLast()
        #expect(id() == "pDeIM37TpgTWX0eJ4bxQpQ==")
        fields["metainfo"] = nil
        fields["githubrepo"] = "https://github.com/Taromati2/Taromati2"
        #expect(id() == "R5dVNluBvKjtQqjP0dAuoA==")
        fields["githubrepo"] = "https://github.com.invalid/Taromati2/Taromati2"
        #expect(id() == "6UAO/zljYuA8BXzVCXDd2g==")
        fields["homeurl"] = nil
        fields["metainfo.uuid_base"] = "ignored"
        #expect(id() == "b2BOr41P8IF/ATKRQuSXTQ==")
        fields["uuid_base"] = "試験"
        #expect(id() == "lMyy62hGD06WnXgikTOgUQ==")
        fields["name"] = ""
        #expect(id() == nil)
        #expect(UkagakaPackageIdentity(descriptor: fields).uuidBase == "試験")
        let remote = try #require(URL(string: "https://example.invalid/fake"))
        #expect(UkagakaPackageIdentity(directory: remote).uuid == nil)
    }

    @Test func uuidKeepsBase64CaseAndPaddingInTimersAndStartupOptions() {
        let id = "/4OuH75vcSP4tbb+s+D8SQ=="
        #expect(UkagakaPackageIdentity.isUUID(id))
        for invalid in [String(id.dropLast()), id + "=", id + "\n", id.replacingOccurrences(of: "+", with: "-"),
                        "01234567-1234-1234-1234-1234567890ab", "123"] {
            #expect(!UkagakaPackageIdentity.isUUID(invalid))
        }
        #expect(GhostManager.timerTargetKey("  Alpha\u{1}\(id)\u{1}BETA ") == "alpha\u{1}\(id)\u{1}beta")
        #expect(GhostManager.timerTargetKey(id) != GhostManager.timerTargetKey(id.lowercased()))
        #expect(AppDelegate.requestedStartupGhost(in: ["Ourin", "--ghost=\(id)"]) == id)
        #expect(AppDelegate.requestedStartupGhost(in: ["Ourin", "--ghost", "あおい"]) == "あおい")
        #expect(AppDelegate.requestedStartupGhost(in: ["Ourin", "--ghost", "--help"]) == nil)
        #expect(AppDelegate.requestedStartupGhost(in: ["Ourin", "--", "--ghost", "ignored"]) == nil)
    }

    @Test func lookupPrefersNamesAndUsesOnlyThisSessionsInstalledDestination() throws {
        let base = try TestGhostFixture.makeRoot("ourin-uuid")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        func add(_ folder: String, name: String, sakura: String) throws -> URL {
            let root = base.appendingPathComponent("ghost/\(folder)", isDirectory: true)
            let master = root.appendingPathComponent("ghost/master", isDirectory: true)
            try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
            let text = "charset,Shift_JIS\r\nname,\(name)\r\nsakura.name,\(sakura)\r\n"
            try text.write(to: master.appendingPathComponent("descript.txt"), atomically: true, encoding: .ourinShiftJIS)
            return root
        }
        let registry = NarRegistry()
        let id = "b2BOr41P8IF/ATKRQuSXTQ=="
        let root = try add("blue", name: "あおい", sakura: "テスト")
        #expect(registry.ghost(matching: "あおい")?.name == "blue")
        #expect(registry.ghost(matching: "テスト")?.name == "blue")
        #expect(registry.ghost(matching: id)?.name == "blue")
        #expect(registry.ghost(matching: id.lowercased()) == nil)
        #expect(registry.ghost(matching: "../blue") == nil)
        #expect(registry.ghost(matching: "lastinstalled") == nil)
        registry.recordInstallation([.init(identifier: "ghost", name: "あおい", path: root.path)])
        #expect(registry.ghost(matching: "lastinstalled")?.name == "blue")
        #expect(NarRegistry().ghost(matching: "lastinstalled") == nil)
        _ = try add("named", name: id, sakura: "別の人")
        #expect(registry.ghost(matching: id)?.name == "named")
    }
}
