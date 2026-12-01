import AppKit
import Testing
@testable import Ourin

// Regression #118, recorded on the compatibility branch at 99c6b89.
@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct ScriptBoxPropertyTests {
    private final class Recorder: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var events: [(String, [String])] = []
        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() {}
        func request(method: String, id: String, headers: [String: String], refs: [String], timeout: TimeInterval) -> ShioriRuntimeResponse? {
            events.append((id, refs))
            return .init(ok: true, status: 204)
        }
    }

    private func play(_ script: String, on manager: GhostManager) {
        manager.sakuraEngine.run(script: script)
        manager.processNextUnit()
    }

    @Test func openAndCloseAreOrderedAndRespectDialogTypeAndID() throws {
        let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { _ = manager.shutdown() }
        let runtime = Recorder()
        manager.shioriRuntime = runtime
        for kind in ["scriptbox", "textareabox"] {
            for id in ["dialog", "桜鈴"] {
                let other = kind == "scriptbox" ? "textareabox" : "scriptbox"
                play("\\![close,\(kind),\(id)]\\![open,\(kind),--id=\(id),--text=seed]", on: manager)
                let dialog = try #require(manager.scriptTextDialogs.first)
                #expect(dialog.id == id && dialog.alert.window.isVisible)
                #expect(dialog.multiline == (kind == "textareabox"))
                play("\\![close,\(other),\(id)]\\![close,\(kind),missing]", on: manager)
                #expect(dialog.alert.window.isVisible)
                play("\\![close,\(kind),\(id.uppercased())]", on: manager)
                #expect(manager.scriptTextDialogs.isEmpty && !dialog.alert.window.isVisible)
                play("\\![open,\(kind)]\\![close,\(kind)]", on: manager)
                #expect(manager.scriptTextDialogs.isEmpty)
            }
        }
        #expect(!runtime.events.contains { $0.0.contains("Cancel") })
    }

    @Test func controlsSendInputOrCancellationWithTheirWireReferences() throws {
        let manager = GhostManager(ghostURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { _ = manager.shutdown() }
        let runtime = Recorder()
        manager.shioriRuntime = runtime
        for kind in ["scriptbox", "textareabox"] {
            for id in ["entry", "OnEntry"] {
                for submit in [true, false] {
                    let multiline = kind == "textareabox"
                    let text = multiline ? "一\u{1}二" : "一二"
                    play("\\![open,\(kind),\(id),0,\(text),--placeholder=案内,--reference=追加]", on: manager)
                    let alert = try #require(manager.scriptTextDialogs.first?.alert)
                    if multiline {
                        let view = try #require((alert.accessoryView as? NSScrollView)?.documentView as? TextAreaInputView)
                        #expect(view.string == "一\n二" && view.placeholder == "案内")
                    } else {
                        #expect((alert.accessoryView as? NSTextField)?.stringValue == text)
                    }
                    alert.buttons[submit ? 0 : 1].performClick(nil)
                    let event = try #require(runtime.events.last)
                    if submit {
                        let expected = id == "OnEntry" ? id : (multiline ? "OnTextAreaInput" : "OnUserInput")
                        #expect(event.0 == expected)
                        #expect(event.1 == (id == "OnEntry" ? [text, "", "追加"] : [id, text, "", "追加"]))
                    } else {
                        #expect(event.0 == (multiline ? "OnTextAreaInputCancel" : "OnUserInputCancel"))
                        #expect(event.1 == [id, "close", multiline ? text : "", "追加"])
                    }
                    #expect(manager.scriptTextDialogs.isEmpty)
                }
            }
        }
    }
}
