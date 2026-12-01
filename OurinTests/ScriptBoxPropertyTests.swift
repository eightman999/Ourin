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

    @Test func textareaUsesInputArtworkOrTheSpeakingBalloonAndItsTextRectangle() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try TestGhostFixture.writeSolidPNG(to: root.appendingPathComponent("balloons2.png"), width: 230, height: 130)
        try TestGhostFixture.writeSolidPNG(to: root.appendingPathComponent("balloonk2.png"), width: 210, height: 120,
                                          color: .init(r: 10, g: 40, b: 230))
        try TestGhostFixture.writeSolidPNG(to: root.appendingPathComponent("balloonc5.png"), width: 160, height: 120,
                                          color: .init(r: 240, g: 30, b: 10))
        let descript = root.appendingPathComponent("descript.txt")
        try """
        charset,UTF-8
        font.name,Menlo-Regular
        font.height,17
        font.color.r,42
        validrect.left,8
        validrect.top,12
        validrect.right,-17
        validrect.bottom,-11
        communicatebox.x,3
        communicatebox.y,7
        communicatebox.width,105
        communicatebox.height,85
        """.write(to: descript, atomically: true, encoding: .utf8)
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        let config = try #require(BalloonConfig.load(from: descript.path))
        manager.balloonConfig = config
        manager.balloonImageLoader = BalloonImageLoader(balloonPath: root.path)
        let balloon = manager.getBalloonVM(for: 1)
        balloon.balloonID = 2
        #expect(balloon.fontName == "Menlo-Regular")

        for (options, size, inputRect, usesInputArtwork) in [
            ("", CGSize(width: 160, height: 120), CGRect(x: 3, y: 28, width: 105, height: 85), true),
            (",--balloon=22", CGSize(width: 210, height: 120), CGRect(x: 8, y: 11, width: 185, height: 97), false),
        ] {
            play("\\1\\![open,textareabox,entry,0,Draft\u{1}入力\(options)]", on: manager)
            let dialog = try #require(manager.scriptTextDialogs.first)
            let panel = try #require(dialog.alert.accessoryView)
            let picture = try #require(panel.subviews.compactMap { $0 as? NSImageView }.first)
            let scroll = try #require(panel.subviews.compactMap { $0 as? NSScrollView }.first)
            let text = try #require(scroll.documentView as? TextAreaInputView)
            #expect(dialog.alert.window.isVisible)
            #expect(panel.bounds.size == size && picture.image?.size == size)
            #expect(scroll.frame == inputRect && !scroll.drawsBackground)
            #expect(text.string == "Draft\n入力")
            let font = text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            #expect(font?.fontName == "Menlo-Regular" && font?.pointSize == 17)
            #expect(text.textColor == config.fontColor && !text.drawsBackground)
            panel.layoutSubtreeIfNeeded()
            let bitmap = try #require(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
            panel.cacheDisplay(in: panel.bounds, to: bitmap)
            let pixel = try #require(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
            let dominantChannel = usesInputArtwork ? pixel.redComponent : pixel.blueComponent
            let otherChannel = usesInputArtwork ? pixel.blueComponent : pixel.redComponent
            #expect(dominantChannel > 0.7 && otherChannel < 0.25 && pixel.greenComponent < dominantChannel)
            play(#"\![close,textareabox,entry]"#, on: manager)
        }
    }
}
