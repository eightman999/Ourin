import Foundation
import Testing
@testable import Ourin

struct SakuraScriptScalarTests {
    @Test func scalarLiteralUsesDecimalWithoutHexPrefix() {
        #expect(GhostManager.parseScalarLiteral("8942") == 8942)
        #expect(GhostManager.parseScalarLiteral("0x22EE") == 0x22EE)
    }

    @Test func scalarLiteralRejectsInvalidInput() {
        #expect(GhostManager.parseScalarLiteral("0x") == nil)
        #expect(GhostManager.parseScalarLiteral("not-a-number") == nil)
    }
}

extension SakuraScriptScalarTests {
    @MainActor
    @Test func inlineIconChoiceUsesItsScalarAndRejectsExecutableBodyTags() async throws {
        let manager = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-scalar-choice"))
        defer { _ = manager.shutdown() }
        let script = #"\0\q[one,OnOne]\__q[script:\e]\f[height,14]\_u[0xE903]\![raise,OnHidden]\f[height,default]\__q"#
        let tokens = manager.sakuraEngine.parse(script: script)
        guard case .choiceQueueContent(let title, _, _, let body) = tokens.last else {
            Issue.record("Missing icon choice")
            return
        }
        #expect(title == "\u{E903}")
        #expect(!body.contains(.command(name: "!", args: ["raise", "OnHidden"])))
        manager.runTranslatedScript(script)
        try await waitUntil { !manager.hasPendingScriptPlayback && manager.inlineChoiceIndices.count == 2 }
        #expect(manager.getBalloonVM(for: 0).anchors.map(\.text) == ["one", "\u{E903}"])
        #expect(manager.inlineChoiceIndices == [0, 1])
    }
}
