import AppKit
import CoreGraphics
import XCTest
@testable import Ourin

final class RealGhostDisplayTests: XCTestCase {
    private struct DisplayCase: Decodable {
        let ghostRoot: String
        let scriptPath: String
        let outputDirectory: String
        let eventID: String
        let hiddenScopes: [Int]?
        let balloonExpected: Bool?
        let boardMove: BoardMove?
        let minimumBalloonTextHeight: Double?
        let expectedBalloonDirectory: String?
    }

    private struct BoardMove: Decodable {
        let scriptPath: String
        let scope: Int
        let category: String
        let part: String
    }

    private struct Replay {
        let script: String
        let excludedTokens: Int
        let rewrittenChoices: Int
    }

    @MainActor
    func testIsolatedBootResponseDisplaysRealGhost() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let manifest = environment["OURIN_REAL_GHOST_DISPLAY_CASE"] else {
            throw XCTSkip("Set OURIN_REAL_GHOST_DISPLAY_CASE to a scratch display manifest.")
        }
        let base = try scratchURL(XCTUnwrap(environment["OURIN_TEST_BASE_DIR"]))
        let manifestData = try Data(contentsOf: scratchURL(manifest))
        let decoder = JSONDecoder()
        let cases = if let batch = try? decoder.decode([DisplayCase].self, from: manifestData) {
            batch
        } else {
            [try decoder.decode(DisplayCase.self, from: manifestData)]
        }
        XCTAssertFalse(cases.isEmpty)
        _ = try XCTUnwrap(NSScreen.main, "A WindowServer session is required.")
        XCTAssertEqual(try UkagakaModuleABI.physicalPath(for: OurinPaths.baseDirectory()), base.path)

        let defaults = UserDefaults.standard
        let argumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var settings = argumentDomain
        settings["OurinResource.__claimedBy"] = "RealGhostDisplayTests"
        settings["OurinEnableFileLogging"] = false
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(argumentDomain, forName: UserDefaults.argumentDomain) }

        if let archivePath = environment["OURIN_REAL_GHOST_BALLOON_NAR"] {
            let archive = try scratchURL(archivePath)
            let installer = NarInstaller()
            let manifest = try installer.inspectManifest(fromNar: archive)
            guard manifest.type.caseInsensitiveCompare("balloon") == .orderedSame,
                  manifest.attachedComponents.isEmpty else {
                XCTFail("Expected a standalone balloon archive.")
                return
            }
            let installed = try installer.installWithResult(fromNar: archive)
            let expected = base.appendingPathComponent("balloon").appendingPathComponent(manifest.directory)
            XCTAssertEqual(try XCTUnwrap(UkagakaModuleABI.physicalPath(for: installed.target)),
                           try XCTUnwrap(UkagakaModuleABI.physicalPath(for: expected)))
        }

        for displayCase in cases {
            do {
                try await verifyDisplay(displayCase)
            } catch {
                XCTFail("Display replay failed for \(displayCase.ghostRoot): \(error)")
            }
        }
    }

    @MainActor
    private func verifyDisplay(_ displayCase: DisplayCase) async throws {
        let ghost = try scratchURL(displayCase.ghostRoot)
        let output = try scratchURL(displayCase.outputDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let descriptor = try XCTUnwrap(GhostConfiguration.load(from: ghost.appendingPathComponent("ghost/master")))
        let script = try String(contentsOf: scratchURL(displayCase.scriptPath), encoding: .utf8)
        let expectsBalloon = displayCase.balloonExpected ?? true
        let hiddenScopes = Set(displayCase.hiddenScopes ?? [])
        let replay = try Self.safeReplay(of: script, expectsBalloon: expectsBalloon)

        let manager = GhostManager(ghostURL: ghost)
        defer { manager.shutdown() }
        manager.ghostConfig = descriptor
        manager.activeShellName = descriptor.defaultShellDirectory.isEmpty ? "master" : descriptor.defaultShellDirectory
        let shell = try XCTUnwrap(manager.loadShellPath())
        let shellRoot = ghost.appendingPathComponent("shell").resolvingSymlinksInPath().path
        XCTAssertTrue(shell.resolvingSymlinksInPath().path.hasPrefix(shellRoot + "/"))
        _ = try scratchURL(shell.path)
        manager.applyGhostConfiguration(descriptor, ghostRoot: ghost.appendingPathComponent("ghost/master"))
        manager.loadDressupConfiguration()
        let configuredBalloon = manager.loadStartupBalloon()
        if let expected = displayCase.expectedBalloonDirectory {
            XCTAssertEqual(manager.activeBalloonDirectoryURL?.lastPathComponent, expected)
        }
        manager.setupWindows()
        manager.updateSurface(id: 0)
        // The SHIORI process already ran under isolation. Only the checked visual script reaches AppKit.
        manager.runTranslatedScript(replay.script)

        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if !manager.isPlaying,
               hiddenScopes.allSatisfy({ manager.characterWindows[$0]?.isVisible != true }),
               (manager.balloonWindows.values.contains(where: \.isVisible) == expectsBalloon),
               (manager.characterWindows.values.contains(where: \.isVisible) || hiddenScopes == [0, 1]) {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(manager.isPlaying, "The replay should finish before capture.")

        var characters: [[String: Any]] = []
        var visibleCharacters = 0
        for scope in hiddenScopes {
            XCTAssertEqual(manager.characterViewModels[scope]?.currentSurfaceID, -1)
            XCTAssertFalse(manager.characterWindows[scope]?.isVisible == true)
        }
        for (scope, window) in manager.characterWindows.sorted(by: { $0.key < $1.key }) where window.isVisible {
            let vm = try XCTUnwrap(manager.characterViewModels[scope])
            let sourceImage = try XCTUnwrap(vm.image, "Scope \(scope) should have a decoded shell surface.")
            XCTAssertGreaterThan(sourceImage.size.width, 0)
            XCTAssertGreaterThan(sourceImage.size.height, 0)
            try await verifyOnScreen(window, label: "Character \(scope)")
            var image = try capture(window)
            var hasPixels = try hasVisiblePixels(try XCTUnwrap(image.cgImage))
            if !hasPixels {
                let source = try XCTUnwrap(sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
                if try hasVisiblePixels(source) {
                    let deadline = ContinuousClock.now + .seconds(1)
                    while !hasPixels, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(50))
                        image = try capture(window)
                        hasPixels = try hasVisiblePixels(try XCTUnwrap(image.cgImage))
                    }
                    XCTAssertTrue(hasPixels, "Character \(scope) rendered no pixels from a nontransparent surface.")
                }
            }
            if hasPixels { visibleCharacters += 1 }
            try png(image).write(to: output.appendingPathComponent("character-\(scope).png"), options: .atomic)
            characters.append(["scope": scope, "surface": vm.currentSurfaceID,
                               "visiblePixels": hasPixels,
                               "width": image.pixelsWide, "height": image.pixelsHigh])
        }

        var balloons: [[String: Any]] = []
        for (scope, window) in manager.balloonWindows.sorted(by: { $0.key < $1.key }) where window.isVisible {
            let vm = try XCTUnwrap(manager.balloonViewModels[scope])
            let text = vm.text
            XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if displayCase.expectedBalloonDirectory != nil {
                let config = try XCTUnwrap(manager.balloonConfig)
                XCTAssertEqual(vm.fontColor, config.fontColor)
                XCTAssertEqual(vm.fontSize, CGFloat(config.fontHeight))
            }
            try await verifyOnScreen(window, label: "Balloon \(scope)")
            let image = try capture(window, at: output.appendingPathComponent("balloon-\(scope).png"))
            // Keep the same window and layout visible while making its glyphs transparent.
            let fontColor = vm.fontColor
            let shadowColor = vm.shadowColor
            let anchorColors = (vm.anchorFontColor, vm.anchorNotSelectFontColor, vm.anchorVisitedFontColor)
            vm.fontColor = .clear
            vm.shadowColor = .clear
            (vm.anchorFontColor, vm.anchorNotSelectFontColor, vm.anchorVisitedFontColor) = (.clear, .clear, .clear)
            defer {
                vm.fontColor = fontColor
                vm.shadowColor = shadowColor
                (vm.anchorFontColor, vm.anchorNotSelectFontColor, vm.anchorVisitedFontColor) = anchorColors
            }
            try await Task.sleep(for: .milliseconds(100))
            let blank = try capture(window)
            XCTAssertEqual(image.pixelsWide, blank.pixelsWide)
            XCTAssertEqual(image.pixelsHigh, blank.pixelsHigh)
            XCTAssertNotEqual(try pixelData(image), try pixelData(blank),
                              "Balloon \(scope) pixels should change when its glyphs are hidden.")
            var balloon: [String: Any] = ["scope": scope, "text": text, "width": image.pixelsWide,
                                          "height": image.pixelsHigh]
            if scope == 0, let expected = displayCase.minimumBalloonTextHeight {
                let rows = try changedRowSpan(between: image, and: blank)
                let height = CGFloat(rows) / CGFloat(image.pixelsHigh) * (window.contentView?.bounds.height ?? 0)
                XCTAssertGreaterThanOrEqual(height, CGFloat(expected), "The dialogue should span multiple positioned rows.")
                balloon["textHeight"] = height
            }
            balloons.append(balloon)
        }

        var summary: [String: Any] = [
            "ghost": descriptor.name, "shell": manager.activeShellName, "sourceEvent": displayCase.eventID,
            "excludedTokens": replay.excludedTokens, "rewrittenChoices": replay.rewrittenChoices,
            "configuredBalloon": configuredBalloon,
            "hiddenScopes": hiddenScopes.sorted(), "balloonExpected": expectsBalloon,
            "characters": characters, "balloons": balloons,
        ]
        if let move = displayCase.boardMove {
            summary["boardMove"] = try await verifyBoardMove(move, manager: manager, output: output)
        }
        let report = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        try report.write(to: output.appendingPathComponent("display.json"), options: .atomic)
        if hiddenScopes == [0, 1] {
            XCTAssertEqual(visibleCharacters, 0, "The script explicitly hid both characters.")
        } else {
            XCTAssertGreaterThan(visibleCharacters, 0, "No character window rendered visible pixels.")
        }
        XCTAssertEqual(!balloons.isEmpty, expectsBalloon)
    }

    @MainActor
    private func verifyOnScreen(_ window: NSWindow, label: String) async throws {
        guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) else {
            XCTFail("\(label) has no screen intersection at \(window.frame).")
            return
        }
        // WindowServer may publish a newly composited surface after AppKit orders its window front.
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            if windows.contains(where: { $0[kCGWindowNumber as String] as? Int == window.windowNumber }) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("\(label) was absent from WindowServer's on-screen list at \(window.frame).")
    }

    @MainActor
    private func verifyBoardMove(_ move: BoardMove, manager: GhostManager, output: URL) async throws -> [String: Any] {
        let moveScript = try String(contentsOf: scratchURL(move.scriptPath), encoding: .utf8)
        let replay = try Self.safeReplay(of: moveScript, expectsBalloon: false)
        let window = try XCTUnwrap(manager.characterWindows[move.scope])
        let character = try XCTUnwrap(manager.characterViewModels[move.scope])
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(character.dressupBindings[move.category]?[move.part])
        let before = try capture(window, at: output.appendingPathComponent("board-before.png"))
        manager.runTranslatedScript(replay.script)

        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if !manager.isPlaying, character.dressupBindings[move.category]?[move.part] != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(manager.isPlaying)
        XCTAssertNotNil(character.dressupBindings[move.category]?[move.part])
        let after = try capture(window, at: output.appendingPathComponent("board-after.png"))
        XCTAssertEqual(before.pixelsWide, after.pixelsWide)
        XCTAssertEqual(before.pixelsHigh, after.pixelsHigh)
        let changed = try pixelData(before) != pixelData(after)
        XCTAssertTrue(changed, "The piece should change the rendered board pixels.")
        return ["scope": move.scope, "category": move.category, "part": move.part, "changedPixels": changed]
    }

    private func scratchURL(_ path: String) throws -> URL {
        let input = URL(fileURLWithPath: path).standardizedFileURL
        let physical = UkagakaModuleABI.physicalPath(for: input)
        // The manifest may name a not-yet-created leaf, whose parent is prepared by the harness.
        let parent = UkagakaModuleABI.physicalPath(for: input.deletingLastPathComponent())
        let output = physical ?? parent.map { $0 + "/" + input.lastPathComponent }
        let resolved = try XCTUnwrap(output, "Prepare the display artifact's parent directory: \(path)")
        let temporaryRoots = [URL(fileURLWithPath: "/private/tmp"), FileManager.default.temporaryDirectory]
            .compactMap { UkagakaModuleABI.physicalPath(for: $0) }
        return try XCTUnwrap(path.hasPrefix("/") && temporaryRoots.contains {
            resolved.hasPrefix($0 + "/")
        } ? URL(fileURLWithPath: resolved) : nil, "Display path must be under a scratch directory: \(path)")
    }

    @MainActor
    private func capture(_ window: NSWindow, at destination: URL? = nil) throws -> NSBitmapImageRep {
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bounds = view.bounds
        let image = try XCTUnwrap(bounds.width > 0 && bounds.height > 0
            ? view.bitmapImageRepForCachingDisplay(in: bounds) : nil,
            "Unable to capture \(window.identifier?.rawValue ?? "window") at \(bounds), visible=\(window.isVisible).")
        view.cacheDisplay(in: bounds, to: image)
        if let destination { try png(image).write(to: destination, options: .atomic) }
        return image
    }

    private func png(_ image: NSBitmapImageRep) throws -> Data {
        try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    private func pixelData(_ image: NSBitmapImageRep) throws -> Data {
        try XCTUnwrap(image.cgImage?.dataProvider?.data) as Data
    }

    private func changedRowSpan(between image: NSBitmapImageRep, and blank: NSBitmapImageRep) throws -> Int {
        let width = try XCTUnwrap(image.cgImage?.bytesPerRow)
        XCTAssertEqual(blank.cgImage?.bytesPerRow, width)
        let visible = try pixelData(image)
        let hidden = try pixelData(blank)
        XCTAssertEqual(visible.count, hidden.count)
        let rows = (0..<image.pixelsHigh).filter { row in
            let range = (row * width)..<((row + 1) * width)
            return range.upperBound <= min(visible.count, hidden.count) && visible[range] != hidden[range]
        }
        guard let top = rows.first, let bottom = rows.last else { return 0 }
        return bottom - top + 1
    }

    private func hasVisiblePixels(_ image: CGImage) throws -> Bool {
        if [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) { return true }
        let bytesPerRow = image.width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] != 0 }
    }

    private static let replayTiming = SakuraScriptEngine.Token.command(name: "!", args: ["set", "timerinterval", "0"])
    private static let replayChoiceID = "OnOurinDisplayReplaySelection"

    private static func safeReplay(of script: String, expectsBalloon: Bool = true) throws -> Replay {
        let engine = SakuraScriptEngine()
        let tokens = engine.parse(script: script, expandEnvironment: false)
        let visual = tokens.compactMap(visualTag)
        let checked = #"\![set,timerinterval,0]"# + visual.joined()
        let reparsed = engine.parse(script: checked, expandEnvironment: false)
        let body = reparsed.dropFirst()
        let rewrittenChoices = body.filter(isReplayChoice).count
        let hasDialogue = rewrittenChoices > 0 || SakuraScriptEngine.containsText(in: Array(body))
        guard reparsed.first == replayTiming,
              body.compactMap(visualTag).joined() == visual.joined(),
              body.allSatisfy(isReplayToken),
              !body.isEmpty, hasDialogue == expectsBalloon else {
            throw NSError(domain: "RealGhostDisplayTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The isolated response did not match the expected visual script."])
        }
        return Replay(script: checked, excludedTokens: tokens.count - visual.count, rewrittenChoices: rewrittenChoices)
    }

    private static func isReplayToken(_ token: SakuraScriptEngine.Token) -> Bool {
        switch token {
        case .command("q", _), .choiceQueueContent: return isReplayChoice(token)
        case .choiceLegacy: return false
        default: return visualTag(token) != nil
        }
    }

    private static func isReplayChoice(_ token: SakuraScriptEngine.Token) -> Bool {
        switch token {
        case .command("q", let args): return args.count == 2 && args[1] == replayChoiceID
        case .choiceQueueContent(_, let id, let refs, let body):
            return id == replayChoiceID && refs.isEmpty && body.allSatisfy(isReplayToken)
        default: return false
        }
    }

    private static func choiceTag(title: String) -> String? {
        guard !title.isEmpty, !title.contains(where: { "[]\\".contains($0) }) else { return nil }
        let quotedTitle = title.replacingOccurrences(of: "\"", with: "\"\"")
        return "\\q[\"\(quotedTitle)\",\(replayChoiceID)]"
    }

    private static func visualTag(_ token: SakuraScriptEngine.Token) -> String? {
        switch token {
        case .text(let value):
            return value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
        case .scope(let scope) where (0...16).contains(scope):
            return "\\p[\(scope)]"
        case .surface(let id) where (-1...999_999).contains(id):
            return "\\s[\(id)]"
        case .surfaceNamed(let name) where name.count <= 64 && !name.contains(where: { "[]\\%".contains($0) }):
            return "\\s[\(name)]"
        case .balloon(let id) where (-1...999_999).contains(id):
            return "\\b[\(id)]"
        case .newline: return #"\n[100]"#
        case .newlineVariation(let spacing):
            if spacing == "half" { return #"\n[half]"# }
            if let percent = Int(spacing), (0...1_000).contains(percent) { return "\\n[\(percent)]" }
            return nil
        case .command("c", let args) where args.isEmpty: return #"\c[]"#
        case .command("_l", let args) where args.count == 2 && args.allSatisfy({
            $0.isEmpty || $0.wholeMatch(of: #/-?[0-9]{1,4}(?:\.[0-9]{1,3})?(?:em|px)?/#) != nil
        }): return "\\_l[\(args[0]),\(args[1])]"
        case .command("!", let args): return boardBindTag(args)
        case .command("q", let args) where args.count >= 2: return choiceTag(title: args[0])
        case .choiceLegacy(let title, _, _): return choiceTag(title: title)
        case .choiceQueueContent(let title, _, _, let body):
            let parts = body.compactMap(visualTag)
            guard parts.contains(where: { $0.hasPrefix(#"\_l["#) }) else { return choiceTag(title: title) }
            return "\\__q[\(replayChoiceID)]" + parts.joined() + #"\__q"#
        case .choiceQueue(let title, _, _): return choiceTag(title: title)
        case .end: return #"\e"#
        default: return nil
        }
    }

    private static func boardBindTag(_ args: [String]) -> String? {
        guard args.count == 4, args[0] == "bind" || args[0] == "bind-noevent",
              args[1].wholeMatch(of: #/(?:DUMMY_|HIGHLIGHT_)?CONNECT6(?:0[1-9]|1[0-5]){2}/#) != nil,
              ["", "BLACK", "WHITE", "HIGHLIGHT", "DUMMY"].contains(args[2]),
              args[3] == "0" || args[3] == "1" else { return nil }
        return "\\![bind-noevent,\(args[1]),\(args[2]),\(args[3])]"
    }

    func testReplayKeepsVisibleContentAndDropsSideEffects() throws {
        let replay = try Self.safeReplay(of: #"\0\s[21]\![open,browser,https://example.invalid]始まり\n続き\_![discard]\_!\e"#)
        let tokens = SakuraScriptEngine().parse(script: replay.script, expandEnvironment: false)
        XCTAssertEqual(tokens, [Self.replayTiming, .scope(0), .surface(21), .text("始まり"),
                                .newlineVariation("100"), .text("続き[discard]"), .end])
        XCTAssertEqual(replay.excludedTokens, 3)
    }

    func testChoiceOnlyReplayKeepsLabelsWithoutTargetsOrReferences() throws {
        let script = #"\0\q["耳をすます, もう一度",script:\![open,browser,https://example.invalid],private]\n\q[OnMenuClose][閉じる]"#
        let replay = try Self.safeReplay(of: script)
        let tokens = SakuraScriptEngine().parse(script: replay.script, expandEnvironment: false)
        XCTAssertEqual(tokens, [Self.replayTiming, .scope(0),
                                .command(name: "q", args: ["耳をすます, もう一度", Self.replayChoiceID]),
                                .newlineVariation("100"),
                                .command(name: "q", args: ["閉じる", Self.replayChoiceID])])
        XCTAssertEqual(replay.rewrittenChoices, 2)
    }

    func testBoardReplayKeepsBindingsWithoutGhostEvents() throws {
        let script = #"\p[8]\s[20000]\![bind,CONNECT60606,WHITE,1]\![bind,OTHER,PIECE,1]\![raise,OnExternal]\e"#
        let replay = try Self.safeReplay(of: script, expectsBalloon: false)
        let tokens = SakuraScriptEngine().parse(script: replay.script, expandEnvironment: false)
        XCTAssertEqual(tokens, [Self.replayTiming, .scope(8), .surface(20000),
                                .command(name: "!", args: ["bind-noevent", "CONNECT60606", "WHITE", "1"]), .end])
        XCTAssertEqual(replay.excludedTokens, 2)
    }
}
