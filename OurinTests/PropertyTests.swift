import Foundation
import Testing
@testable import Ourin

struct PropertyTests {
    @Test func selectorSyntaxPreservesProviderSuffixRules() {
        for name in ["", "MyShell", "ルビ.猫", "/shell/master"] {
            for suffix in ["", "ignored", ".", ".name", "..ext"] {
                let key = "(\(name))\(suffix)"
                let property = suffix.first == "." ? String(suffix.dropFirst()) : ""
                let legacy = PropertyAccess.named(key)
                #expect(legacy?.0 == name && legacy?.1 == property)
                let history = PropertyAccess.named("ghost" + key, prefix: "ghost", requiresDot: true)
                #expect(history?.0 == (suffix.first == "." ? name : nil))
                #expect(history?.1 == (suffix.first == "." ? property : nil))
            }
        }
        for raw in ["0", "+1", "-1", "01", " 1", "", "1.5", "9223372036854775808"] {
            #expect(PropertyAccess.indexed("scope(\(raw)).path", prefix: "scope")?.0 == Int(raw))
            #expect(PropertyAccess.indexed("scope(\(raw))", prefix: "scope") == nil)
        }
    }

    @Test
    func basewareName() async throws {
        let mgr = PropertyManager()
        #expect(mgr.get("baseware.name") == "Ourin")
    }

    @Test
    func ghostlistCount() async throws {
        let mgr = PropertyManager()
        #expect(mgr.get("ghostlist.count") == "1")
    }

    @Test
    func nameParametersPreserveOriginalCase() async throws {
        // 構造部分は小文字化されるが、括弧内の名前パラメータ（shelllist(MyShell) 等）は
        // 原文のままプロバイダへ渡されることを検証する（GhostPropertyProvider の
        // case-sensitive name 照合を破壊しないため）。
        let mgr = PropertyManager()
        final class EchoProvider: PropertyProvider {
            var lastKey = ""
            func get(key: String) -> String? { lastKey = key; return "[\(key)]" }
            func set(key: String, value: String) -> Bool { lastKey = key; return true }
        }
        let provider = EchoProvider()
        mgr.register("testns", provider: provider)
        // 名前パラメータ "MyShell" が小文字化されず届く
        _ = mgr.get("TestNS.ShellList(MyShell).menu")
        #expect(provider.lastKey == "shelllist(MyShell).menu")
    }

    @Test
    func initializationFromBackgroundThreadKeepsAppKitAccessOnMain() async {
        let headlineCount = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let manager = PropertyManager()
                continuation.resume(returning: manager.get("headlinelist.count"))
            }
        }

        #expect(headlineCount == "0")
    }
}
