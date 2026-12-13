import AppKit
import CoreGraphics
import XCTest
@testable import Ourin

final class RealGhostDisplayTests: XCTestCase {
    private struct DisplayCase: Decodable {
        let ghostRoot: String
        let ghostArchive: String?
        let scriptPath: String
        let outputDirectory: String
        let eventID: String
        let hiddenScopes: [Int]?
        let balloonExpected: Bool?
        let boardMove: BoardMove?
        let minimumBalloonTextHeight: Double?
        let expectedBalloonDirectory: String?
        let expectedBalloonTextPattern: String?
        let expandCalendarVariables: Bool?
        let expectedGlyphColors: [String]?
        let emptyBalloonScopes: [Int]?
        let expectedInlineImages: [String]?
        let expectedScrollableChoices: Int?
    }

    private struct BoardMove: Decodable {
        let scriptPath: String
        let scope: Int
        let category: String
        let part: String
        let hit: BoardHit?
    }

    private struct BoardHit: Decodable {
        let x: Double
        let y: Double
        let region: String
    }

    private struct Replay {
        let script: String
        let excludedTokens: Int
        let rewrittenChoices: Int
    }

    private enum ReplaySource: String {
        case onScreenScript
        case windowsDLLAppKit
    }

    /// A raw reply captured from an isolated DLL. Decode the original bytes and exercise
    /// AppKit's backing views without claiming a visible WindowServer capture.
    @MainActor
    func testIsolatedWindowsDLLResponsesRenderInAppKit() async throws {
        guard let manifest = ProcessInfo.processInfo.environment["OURIN_WINDOWS_DLL_REPLAYS"] else {
            throw XCTSkip("Set OURIN_WINDOWS_DLL_REPLAYS to a temporary manifest of captured wire replies.")
        }
        let base = try scratchURL(XCTUnwrap(ProcessInfo.processInfo.environment["OURIN_TEST_BASE_DIR"]))
        XCTAssertEqual(try UkagakaModuleABI.physicalPath(for: OurinPaths.baseDirectory()), base.path)
        let cases = try JSONDecoder().decode([DisplayCase].self, from: Data(contentsOf: scratchURL(manifest)))
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            try await verifyDisplay(item, ghost: scratchURL(item.ghostRoot), source: .windowsDLLAppKit)
        }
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

        var installedGhosts: [URL: URL] = [:]
        for displayCase in cases {
            do {
                let ghost: URL
                if let archivePath = displayCase.ghostArchive {
                    let archive = try scratchURL(archivePath)
                    if let installed = installedGhosts[archive] {
                        ghost = installed
                    } else {
                        let installer = NarInstaller()
                        let manifest = try installer.inspectManifest(fromNar: archive)
                        guard manifest.type.caseInsensitiveCompare("ghost") == .orderedSame,
                              manifest.attachedComponents.allSatisfy({ $0.type.caseInsensitiveCompare("balloon") == .orderedSame }) else {
                            XCTFail("Expected a ghost archive with optional bundled balloons.")
                            continue
                        }
                        let installed = try installer.installWithResult(fromNar: archive)
                        let expected = base.appendingPathComponent("ghost").appendingPathComponent(manifest.directory)
                        XCTAssertEqual(UkagakaModuleABI.physicalPath(for: installed.target),
                                       UkagakaModuleABI.physicalPath(for: expected))
                        ghost = try scratchURL(installed.target.path)
                        installedGhosts[archive] = ghost
                    }
                } else {
                    ghost = try scratchURL(displayCase.ghostRoot)
                }
                try await verifyDisplay(displayCase, ghost: ghost, source: .onScreenScript)
            } catch {
                XCTFail("Display replay failed for \(displayCase.ghostRoot): \(error)")
            }
        }
    }

    @MainActor
    private func verifyDisplay(_ displayCase: DisplayCase, ghost: URL, source: ReplaySource) async throws {
        let output = try scratchURL(displayCase.outputDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let descriptor = try XCTUnwrap(GhostConfiguration.load(from: ghost.appendingPathComponent("ghost/master")))
        let input = try scratchURL(displayCase.scriptPath)
        let script: String
        switch source {
        case .onScreenScript:
            script = try String(contentsOf: input, encoding: .utf8)
        case .windowsDLLAppKit:
            let data = try Data(contentsOf: input)
            let charset = EncodingAdapter.detectCharset(in: data, default: "UTF-8")
            let wire = try XCTUnwrap(EncodingAdapter.decode(data, charset: charset))
            let response = try XCTUnwrap(ShioriWireCodec.parseResponse(wire))
            XCTAssertEqual(response.status, 200)
            script = try XCTUnwrap(response.value)
        }
        let expectsBalloon = displayCase.balloonExpected ?? true
        let hiddenScopes = Set(displayCase.hiddenScopes ?? [])
        let emptyBalloonScopes = Set(displayCase.emptyBalloonScopes ?? [])
        let inlinePaths = displayCase.expectedInlineImages ?? []
        let inlineSizes = try validateInlineImages(inlinePaths, ghost: ghost)
        let replay = try Self.safeReplay(of: script, expectsBalloon: expectsBalloon, inlineImagePaths: Set(inlinePaths),
                                         expandCalendarVariables: displayCase.expandCalendarVariables == true)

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
        if source == .onScreenScript, spaceTransitionBudget > .zero {
            // Wait for the desktop before playback. Balloons expire normally
            // after the script, so delaying their capture would lose output.
            await withCheckedContinuation { done in
                manager.updateSurface(id: 0) { done.resume() }
            }
            if let initial = manager.characterWindows[0], initial.isVisible {
                try await waitForDesktop(initial, limit: spaceTransitionBudget)
            }
        } else {
            manager.updateSurface(id: 0)
        }
        // The SHIORI process already ran under isolation. Only the checked visual script reaches AppKit.
        manager.runTranslatedScript(replay.script)

        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if !manager.isPlaying,
               hiddenScopes.allSatisfy({ manager.characterWindows[$0]?.isVisible != true }),
               emptyBalloonScopes.allSatisfy({ manager.balloonWindows[$0]?.isVisible == true }),
               (manager.balloonWindows.values.contains(where: \.isVisible) == expectsBalloon),
               (manager.characterWindows.values.contains(where: \.isVisible) || hiddenScopes == [0, 1]) {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(100))
        guard !manager.isPlaying else {
            XCTFail("The replay should finish before capture.")
            return
        }

        // Keep the whole observation below the ordinary 60-second balloon timeout.
        let observationDeadline = ContinuousClock.now + .seconds(45)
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
            if source == .onScreenScript {
                try await verifyOnScreen(window, label: "Character \(scope)", until: observationDeadline)
            }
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
        var blankScopes: Set<Int> = []
        if let expected = displayCase.expectedBalloonTextPattern {
            let primaryBalloon = try XCTUnwrap(manager.balloonViewModels[0])
            XCTAssertNotNil(primaryBalloon.text.range(of: expected, options: .regularExpression),
                            "The primary balloon did not contain the expected formatted text.")
        }
        if let choices = displayCase.expectedScrollableChoices {
            XCTAssertEqual(replay.rewrittenChoices, choices)
            XCTAssertEqual(manager.pendingChoices.count, choices)
        }
        for (scope, window) in manager.balloonWindows.sorted(by: { $0.key < $1.key }) where window.isVisible {
            let vm = try XCTUnwrap(manager.balloonViewModels[scope])
            let text = vm.text
            let expectsEmpty = emptyBalloonScopes.contains(scope)
            let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            XCTAssertEqual(isEmpty, expectsEmpty, "Unexpected dialogue content in balloon \(scope).")
            if isEmpty { blankScopes.insert(scope) }
            if expectsEmpty { XCTAssertTrue(vm.balloonImages.isEmpty) }
            if displayCase.expectedBalloonDirectory != nil {
                let config = try XCTUnwrap(manager.balloonConfig)
                XCTAssertEqual(vm.fontColor, config.fontColor)
                XCTAssertEqual(vm.fontSize, CGFloat(config.fontHeight))
            }
            if source == .onScreenScript {
                try await verifyOnScreen(window, label: "Balloon \(scope)", until: observationDeadline)
            }
            let scroll = scope == 0 && displayCase.expectedScrollableChoices != nil
                ? try verifyScrollableMenu(window, output: output) : nil
            let image = try capture(window, at: output.appendingPathComponent("balloon-\(scope).png"))
            let blank = try await captureWithoutDialogue(window, model: vm)
            XCTAssertEqual(image.pixelsWide, blank.pixelsWide)
            XCTAssertEqual(image.pixelsHigh, blank.pixelsHigh)
            let matchesBlank = try pixelData(image) == pixelData(blank)
            XCTAssertEqual(matchesBlank, expectsEmpty, "Unexpected difference from the blank capture in balloon \(scope).")
            var balloon: [String: Any] = ["scope": scope, "text": text, "width": image.pixelsWide,
                                          "height": image.pixelsHigh, "empty": isEmpty]
            if let scroll { balloon["scroll"] = scroll }
            if scope == 0, let expected = displayCase.minimumBalloonTextHeight {
                let rows = try changedRowSpan(between: image, and: blank)
                let height = CGFloat(rows) / CGFloat(image.pixelsHigh) * (window.contentView?.bounds.height ?? 0)
                XCTAssertGreaterThanOrEqual(height, CGFloat(expected), "The dialogue should span multiple positioned rows.")
                balloon["textHeight"] = height
            }
            if scope == 0, let colors = displayCase.expectedGlyphColors {
                balloon["glyphColors"] = try verifyGlyphColors(colors, image: image, blank: blank)
            }
            if scope == 0, !inlinePaths.isEmpty {
                balloon["inlineImages"] = try await verifyInlineImages(inlinePaths, sizes: inlineSizes,
                                                                       model: vm, window: window)
            }
            balloons.append(balloon)
        }
        XCTAssertEqual(blankScopes, emptyBalloonScopes, "Every declared blank balloon should be visible and empty.")
        if displayCase.expectedGlyphColors != nil {
            XCTAssertTrue(balloons.contains { $0["glyphColors"] != nil }, "Expected a rendered scope 0 balloon.")
        }
        if !inlinePaths.isEmpty {
            XCTAssertTrue(balloons.contains { $0["inlineImages"] != nil }, "Expected inline images in the scope 0 balloon.")
        }
        if displayCase.expectedScrollableChoices != nil {
            XCTAssertTrue(balloons.contains { $0["scroll"] != nil }, "Expected a scrollable scope 0 menu.")
        }

        var summary: [String: Any] = [
            "verification": source.rawValue,
            "ghost": descriptor.name, "shell": manager.activeShellName, "sourceEvent": displayCase.eventID,
            "excludedTokens": replay.excludedTokens, "rewrittenChoices": replay.rewrittenChoices,
            "configuredBalloon": configuredBalloon,
            "hiddenScopes": hiddenScopes.sorted(), "balloonExpected": expectsBalloon,
            "emptyBalloonScopes": emptyBalloonScopes.sorted(),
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

    // When the Mac switches Spaces the same window may disappear from
    // WindowServer, then reappear at an offset before the animation finishes.
    // Allow one optional, bounded waiting budget shared by the whole batch.
    private var spaceTransitionBudget: Duration = {
        let value = ProcessInfo.processInfo.environment["OURIN_DISPLAY_TRANSITION_SECONDS"]
        return .seconds(min(120, max(0, value.flatMap(Int.init) ?? 0)))
    }()

    @MainActor
    private func waitForDesktop(_ window: NSWindow, limit: Duration) async throws {
        let start = ContinuousClock.now
        defer {
            spaceTransitionBudget = max(.zero, spaceTransitionBudget - start.duration(to: ContinuousClock.now))
        }
        while ContinuousClock.now < start + limit && !hasVisibleFrame(window) {
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    @MainActor
    private func hasVisibleFrame(_ window: NSWindow) -> Bool {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        guard let row = windows.first(where: { $0[kCGWindowNumber as String] as? Int == window.windowNumber }),
              let box = row[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: box as CFDictionary) else { return false }
        return NSScreen.screens.contains { screen in
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let number = screen.deviceDescription[key] as? NSNumber else { return false }
            return CGDisplayBounds(number.uint32Value).intersects(bounds)
        }
    }

    @MainActor
    private func verifyOnScreen(_ window: NSWindow, label: String, until expiration: ContinuousClock.Instant) async throws {
        guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) else {
            XCTFail("\(label) has no screen intersection at \(window.frame).")
            return
        }
        // WindowServer may publish a newly composited surface after AppKit orders its window front.
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if hasVisibleFrame(window) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        let remaining = min(ContinuousClock.now.duration(to: expiration), spaceTransitionBudget)
        if remaining > .zero {
            try await waitForDesktop(window, limit: remaining)
            if hasVisibleFrame(window) { return }
        }
        XCTFail("\(label) lacked an on-screen WindowServer frame intersecting an active display at \(window.frame).")
    }

    @MainActor
    private func verifyBoardMove(_ move: BoardMove, manager: GhostManager, output: URL) async throws -> [String: Any] {
        let moveScript = try String(contentsOf: scratchURL(move.scriptPath), encoding: .utf8)
        let replay = try Self.safeReplay(of: moveScript, expectsBalloon: false)
        let window = try XCTUnwrap(manager.characterWindows[move.scope])
        let character = try XCTUnwrap(manager.characterViewModels[move.scope])
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(character.dressupBindings[move.category]?[move.part])
        var evidence: [String: Any] = ["scope": move.scope, "category": move.category, "part": move.part]
        if let hit = move.hit {
            let point = CGPoint(x: hit.x, y: hit.y)
            let deadline = ContinuousClock.now + .seconds(3)
            var region = manager.collisionRegionName(at: point, scope: move.scope)
            while region != hit.region, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
                region = manager.collisionRegionName(at: point, scope: move.scope)
            }
            XCTAssertEqual(region, hit.region, "The initial board should accept this move.")
            evidence["initialHitRegion"] = region
        }
        let before = try capture(window, at: output.appendingPathComponent("board-before.png"))
        manager.runTranslatedScript(replay.script)

        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if !manager.isPlaying, character.dressupBindings[move.category]?[move.part] != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(manager.isPlaying)
        XCTAssertNotNil(character.dressupBindings[move.category]?[move.part])
        if let hit = move.hit {
            let region = manager.collisionRegionName(at: CGPoint(x: hit.x, y: hit.y), scope: move.scope)
            XCTAssertNotEqual(region, hit.region, "The occupied square should no longer accept the same move.")
            evidence["occupiedHitRegion"] = region as Any? ?? NSNull()
        }
        let after = try capture(window, at: output.appendingPathComponent("board-after.png"))
        XCTAssertEqual(before.pixelsWide, after.pixelsWide)
        XCTAssertEqual(before.pixelsHigh, after.pixelsHigh)
        let changed = try pixelData(before) != pixelData(after)
        XCTAssertTrue(changed, "The piece should change the rendered board pixels.")
        evidence["changedPixels"] = changed
        return evidence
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

    private static let fixtureInlineImageSizes: [String: CGSize] = [
        "ui/jewel.png": CGSize(width: 16, height: 16),
        "ui/fan.png": CGSize(width: 16, height: 16),
        "ui/heart.png": CGSize(width: 16, height: 16),
        "ui/hiro.png": CGSize(width: 16, height: 16),
        "img/check.png": CGSize(width: 13, height: 11),
        "img/close.png": CGSize(width: 13, height: 11),
    ]

    @MainActor
    private func validateInlineImages(_ paths: [String], ghost: URL) throws -> [String: CGSize] {
        var sizes: [String: CGSize] = [:]
        for path in Set(paths) {
            let expected = try XCTUnwrap(Self.fixtureInlineImageSizes[path], "Unexpected inline PNG: \(path)")
            let asset = ghost.appendingPathComponent("ghost/master").appendingPathComponent(path)
            _ = try XCTUnwrap(UkagakaModuleABI.physicalPath(for: asset) == asset.path ? asset : nil,
                              "Inline PNG must be physically inside ghost/master with no symlinks: \(path)")
            let properties = try asset.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            _ = try XCTUnwrap(properties.isRegularFile == true && (8...32_768).contains(properties.fileSize ?? 0) ? asset : nil)
            let bytes = try Data(contentsOf: asset)
            let header: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                                   0, 0, 0, UInt8(expected.width), 0, 0, 0, UInt8(expected.height)]
            _ = try XCTUnwrap(bytes.starts(with: header) ? asset : nil, "Unexpected PNG size at \(path).")
            let decoded = try XCTUnwrap(NSBitmapImageRep(data: bytes))
            XCTAssertEqual(CGSize(width: decoded.pixelsWide, height: decoded.pixelsHigh), expected)
            sizes[path] = expected
        }
        return sizes
    }

    @MainActor
    private func menuScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = menuScrollView(in: child) { return scroll }
        }
        return nil
    }

    @MainActor
    private func scrollMenu(_ scroll: NSScrollView, to y: CGFloat) {
        scroll.contentView.scroll(to: CGPoint(x: scroll.contentView.bounds.minX, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @MainActor
    private func verifyScrollableMenu(_ window: NSWindow, output: URL) throws -> [String: Any] {
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(menuScrollView(in: view), "The choices need a vertical scroll viewport.")
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertTrue(document.isFlipped)
        let bottomY = max(0, document.frame.height - scroll.contentView.bounds.height)
        XCTAssertGreaterThan(bottomY, 0)
        let initialOffset = scroll.contentView.bounds.minY
        scrollMenu(scroll, to: bottomY)
        let bottom = try capture(window, at: output.appendingPathComponent("balloon-0-bottom.png"))
        XCTAssertEqual(scroll.contentView.bounds.minY, bottomY, accuracy: 2)
        scrollMenu(scroll, to: 0)
        let top = try capture(window)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 2)
        let changed = try pixelData(top) != pixelData(bottom)
        XCTAssertTrue(changed, "The bottom of the menu should reveal different content.")
        return ["initialOffset": initialOffset, "bottomOffset": bottomY, "changedPixels": changed]
    }

    @MainActor
    private func verifyInlineImages(_ paths: [String], sizes: [String: CGSize], model: BalloonViewModel,
                                    window: NSWindow) async throws -> [[String: Any]] {
        let images = model.balloonImages
        XCTAssertEqual(images.map { $0.filepath.replacingOccurrences(of: "\\", with: "/") }, paths)
        guard images.count == paths.count else { return [] }
        let sourceText = model.text as NSString
        let autoscroll = model.autoscrollEnabled
        model.autoscrollEnabled = false
        defer {
            model.balloonImages = images
            model.autoscrollEnabled = autoscroll
        }
        let view = try XCTUnwrap(window.contentView)
        func capture(at offset: CGFloat) throws -> NSBitmapImageRep {
            view.layoutSubtreeIfNeeded()
            if let scroll = menuScrollView(in: view) {
                scrollMenu(scroll, to: offset)
                XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1)
            }
            return try self.capture(window)
        }
        // Wait for the dialogue to be restored after the blank capture.
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        var offsets: [CGFloat] = [0]
        if let scroll = menuScrollView(in: view), let document = scroll.documentView {
            let height = scroll.contentView.bounds.height
            let bottom = max(0, document.frame.height - height)
            if height > 0, bottom > 0 {
                offsets += stride(from: max(1, height / 2), to: bottom, by: max(1, height / 2))
                offsets.append(bottom)
            }
        }
        let originals = try offsets.map { try capture(at: $0) }
        let originalPixels = try originals.map(pixelData)
        var evidence: [[String: Any]] = []
        for (index, path) in paths.enumerated() {
            let entry = images[index]
            XCTAssertTrue(entry.isInline)
            let offset = try XCTUnwrap(entry.inlineTextOffset)
            let marker = try XCTUnwrap(offset >= 0 && offset < sourceText.length
                ? sourceText.substring(with: NSRange(location: offset, length: 1)) : nil)
            XCTAssertEqual(marker, BalloonViewModel.inlineImagePlaceholder)
            let image = try XCTUnwrap(entry.image, "Runtime failed to load \(path).")
            let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(CGSize(width: cgImage.width, height: cgImage.height), sizes[path])
            XCTAssertTrue(try hasVisiblePixels(cgImage))
            var withoutImage = images
            let transparent = NSImage(size: image.size, flipped: false) { _ in true }
            withoutImage[index] = BalloonViewModel.BalloonImage(filepath: entry.filepath, x: entry.x, y: entry.y,
                isInline: entry.isInline, isOpaque: entry.isOpaque, useSelfAlpha: entry.useSelfAlpha,
                clipping: entry.clipping, isForeground: entry.isForeground, isFixed: entry.isFixed,
                inlineTextOffset: offset, image: transparent)
            model.balloonImages = withoutImage
            try await Task.sleep(for: .milliseconds(100))
            let rendered = try offsets.enumerated().contains { index, scrollOffset in
                let without = try capture(at: scrollOffset)
                XCTAssertEqual(without.pixelsWide, originals[index].pixelsWide)
                XCTAssertEqual(without.pixelsHigh, originals[index].pixelsHigh)
                return try pixelData(without) != originalPixels[index]
            }
            XCTAssertTrue(rendered, "Balloon pixels should show the inline image \(path).")
            evidence.append(["path": path, "offset": offset, "width": cgImage.width, "height": cgImage.height,
                             "rendered": rendered])
        }
        return evidence
    }

    @MainActor
    private func captureWithoutDialogue(_ window: NSWindow, model: BalloonViewModel) async throws -> NSBitmapImageRep {
        let text = model.text
        let marker = model.balloonMarkerText
        // A whitespace marker keeps the background in the same visible window.
        if marker.isEmpty { model.balloonMarkerText = " " }
        model.text = ""
        defer {
            model.balloonMarkerText = marker
            model.text = text
        }
        try await Task.sleep(for: .milliseconds(100))
        return try capture(window)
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
        let pixels = try rgbaBytes(image)
        return stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] != 0 }
    }

    private func verifyGlyphColors(_ colors: [String], image: NSBitmapImageRep, blank: NSBitmapImageRep) throws -> [String: Int] {
        let visible = try rgbaBytes(XCTUnwrap(image.cgImage))
        let background = try rgbaBytes(XCTUnwrap(blank.cgImage))
        guard visible.count == background.count else {
            throw NSError(domain: "RealGhostDisplayTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Balloon capture dimensions changed."])
        }
        var result: [String: Int] = [:]
        for color in colors {
            _ = try XCTUnwrap(color.wholeMatch(of: #/#[0-9a-fA-F]{6}/#))
            let value = try XCTUnwrap(UInt32(color.dropFirst(), radix: 16))
            let red = Int((value >> 16) & 255)
            let green = Int((value >> 8) & 255)
            let blue = Int(value & 255)
            func matches(_ pixels: [UInt8], at offset: Int) -> Bool {
                pixels[offset + 3] > 240
                    && abs(Int(pixels[offset]) - red) <= 18
                    && abs(Int(pixels[offset + 1]) - green) <= 18
                    && abs(Int(pixels[offset + 2]) - blue) <= 18
            }
            let count = stride(from: 0, to: visible.count, by: 4).reduce(into: 0) { total, offset in
                if matches(visible, at: offset), !matches(background, at: offset) { total += 1 }
            }
            XCTAssertGreaterThanOrEqual(count, 3, "No matching glyph pixels for \(color)")
            result[color] = count
        }
        return result
    }

    private func rgbaBytes(_ image: CGImage) throws -> [UInt8] {
        let bytesPerRow = image.width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }

    private static let replayTiming = SakuraScriptEngine.Token.command(name: "!", args: ["set", "timerinterval", "0"])
    private static let replayChoiceID = "OnOurinDisplayReplaySelection"

    private static func safeReplay(of script: String, expectsBalloon: Bool = true,
                                   inlineImagePaths: Set<String> = [], expandCalendarVariables: Bool = false) throws -> Replay {
        let engine = SakuraScriptEngine()
        var input = script
        if expandCalendarVariables {
            let remaining = script.replacing(#/%(?:month|day|hour|minute|second)\b/#, with: "")
            guard !remaining.contains("%") else {
                throw NSError(domain: "RealGhostDisplayTests", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Expected only calendar variables in this fixture."])
            }
            input = engine.expandEnvironment(in: script)
        }
        let tokens = engine.parse(script: input, expandEnvironment: false)
        let images = inlineImagePaths.intersection(fixtureInlineImageSizes.keys)
        func replayTag(_ token: SakuraScriptEngine.Token) -> String? {
            inlineImageTag(token, paths: images) ?? visualTag(token)
        }
        let visual = tokens.compactMap(replayTag)
        let checked = #"\![set,timerinterval,0]"# + visual.joined()
        let reparsed = engine.parse(script: checked, expandEnvironment: false)
        let body = reparsed.dropFirst()
        let rewrittenChoices = body.filter(isReplayChoice).count
        let hasDialogue = rewrittenChoices > 0 || SakuraScriptEngine.containsText(in: Array(body))
        guard reparsed.first == replayTiming,
              body.compactMap(replayTag).joined() == visual.joined(),
              body.allSatisfy({ isReplayToken($0) || inlineImageTag($0, paths: images) != nil }),
              !body.isEmpty, hasDialogue == expectsBalloon else {
            throw NSError(domain: "RealGhostDisplayTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The isolated response did not match the expected visual script."])
        }
        return Replay(script: checked, excludedTokens: tokens.count - visual.count, rewrittenChoices: rewrittenChoices)
    }

    private static func inlineImageTag(_ token: SakuraScriptEngine.Token, paths: Set<String>) -> String? {
        guard case .command("_b", let args) = token, args.count == 2, args[1] == "inline",
              paths.contains(args[0].replacingOccurrences(of: "\\", with: "/")) else { return nil }
        return "\\_b[\"\(args[0])\",inline]"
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
        case .command("f", let args): return visualFontTag(args)
        case .command("!", let args): return boardBindTag(args)
        case .command("q", let args) where args.count >= 2: return choiceTag(title: args[0])
        case .choiceLegacy(let title, _, _): return choiceTag(title: title)
        case .choiceQueueContent(let title, _, _, let body):
            let parts = body.compactMap(visualTag)
            guard parts.contains(where: { $0.hasPrefix(#"\_l["#) || $0.hasPrefix(#"\f["#) }) else {
                return choiceTag(title: title)
            }
            return "\\__q[\(replayChoiceID)]" + parts.joined() + #"\__q"#
        case .choiceQueue(let title, _, _): return choiceTag(title: title)
        case .end: return #"\e"#
        default: return nil
        }
    }

    private static func visualFontTag(_ args: [String]) -> String? {
        let values = args.map { $0.lowercased() }
        guard let name = values.first else { return nil }
        switch name {
        case "default", "disable":
            guard values.count == 1 else { return nil }
        case "color", "shadowcolor":
            if values.count == 2 {
                let color = values[1]
                guard color.wholeMatch(of: #/#[0-9a-f]{6}(?:[0-9a-f]{2})?/#) != nil ||
                    ["default", "none", "red", "green", "blue", "yellow", "cyan", "magenta", "black", "white",
                     "gray", "darkgray"].contains(color) else { return nil }
            } else {
                guard values.count == 4, values.dropFirst().allSatisfy({ UInt8($0) != nil }) else { return nil }
            }
        case "bold", "italic", "strike", "underline", "sub", "sup":
            guard values.count == 2,
                  ["0", "1", "true", "false", "default", "disable"].contains(values[1]) else { return nil }
        case "height":
            guard values.count == 2,
                  values[1] == "default" || Int(values[1]).map({ (1...128).contains($0) }) == true else { return nil }
        case "shadowstyle":
            guard values.count == 2,
                  ["offset", "outline", "none", "default"].contains(values[1]) else { return nil }
        default:
            return nil
        }
        return "\\f[\(values.joined(separator: ","))]"
    }

    private static func boardBindTag(_ args: [String]) -> String? {
        guard args.count == 4, args[0] == "bind" || args[0] == "bind-noevent",
              args[3] == "0" || args[3] == "1" else { return nil }
        let fifteenByFifteen = args[1].wholeMatch(of: #/(?:DUMMY_|HIGHLIGHT_)?(?:CONNECT6|GOMOKU)(?:0[1-9]|1[0-5]){2}/#) != nil
            && ["", "BLACK", "WHITE", "HIGHLIGHT", "DUMMY"].contains(args[2])
        let othello = args[1].wholeMatch(of: #/(?:DUMMY_)?OTHELLO[1-8]{2}/#) != nil
            && ["", "BLACK", "WHITE", "DUMMY"].contains(args[2])
        let quoridorPawn = args[1].wholeMatch(of: #/(?:QUORIDOR(?:_HIGHLIGHT)?|DUMMY_QUORIDOR)[1-9]{2}/#) != nil
            && ["", "P1", "P2", "P3", "P4", "DUMMY", "HIGHLIGHT"].contains(args[2])
        let quoridorWall = args[1].wholeMatch(of: #/(?:DUMMY_)?QUORIDOR_BAR_[HV]_[1-8]{2}/#) != nil
            && ["", "DUMMY", "BAR"].contains(args[2])
        let backgammonPoint = args[1].wholeMatch(of: #/POINT(?:[0-9]|1[0-9]|2[0-5])/#) != nil
            && (args[2].isEmpty || args[2].wholeMatch(of: #/[WB](?:[1-9]|1[0-5])/#) != nil)
        let backgammonDice = args[1].wholeMatch(of: #/DICE[12]/#) != nil
            && (args[2].isEmpty || args[2].wholeMatch(of: #/[WB][1-6]/#) != nil)
        let backgammonHit = args[1].wholeMatch(of: #/(?:POINT(?:[0-9]|1[0-9]|2[0-5])|DICE[12])_DUMMY/#) != nil
            && ["", "DUMMY"].contains(args[2])
        guard fifteenByFifteen || othello || quoridorPawn || quoridorWall
                || backgammonPoint || backgammonDice || backgammonHit else { return nil }
        return "\\![bind-noevent,\(args[1]),\(args[2]),\(args[3])]"
    }

    func testReplayKeepsVisibleContentAndDropsSideEffects() throws {
        let replay = try Self.safeReplay(of: #"\0\s[21]\![open,browser,https://example.invalid]始まり\n続き\_![discard]\_!\e"#)
        let tokens = SakuraScriptEngine().parse(script: replay.script, expandEnvironment: false)
        XCTAssertEqual(tokens, [Self.replayTiming, .scope(0), .surface(21), .text("始まり"),
                                .newlineVariation("100"), .text("続き[discard]"), .end])
        XCTAssertEqual(replay.excludedTokens, 3)
    }

    func testReplayKeepsFontSpansWithoutExpandingFontArguments() throws {
        let script = #"\f[color,#ff7f00]♦2\f[color,default]\f[bold,true]勝ち\f[height,50000]\f[name,%username]\e"#
        let replay = try Self.safeReplay(of: script)
        let tokens = SakuraScriptEngine().parse(script: replay.script, expandEnvironment: false)
        XCTAssertEqual(tokens, [Self.replayTiming, .command(name: "f", args: ["color", "#ff7f00"]), .text("♦2"),
                                .command(name: "f", args: ["color", "default"]),
                                .command(name: "f", args: ["bold", "true"]), .text("勝ち"), .end])
        XCTAssertEqual(replay.excludedTokens, 2)
    }

    func testCalendarReplayExpandsTheDateAndRejectsOtherVariables() throws {
        let replay = try Self.safeReplay(of: #"%month/%day\e"#, expandCalendarVariables: true)
        XCTAssertNotNil(replay.script.range(of: #"[0-9]{1,2}/[0-9]{1,2}"#, options: .regularExpression))
        XCTAssertThrowsError(try Self.safeReplay(of: #"%month %property[system.year]"#, expandCalendarVariables: true))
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

    func testInlineImageReplayRequiresAnApprovedFixturePathAndInlineMode() throws {
        let script = #"\_b["ui\jewel.png",inline]\_b[/tmp/ui/jewel.png,inline]\_b[https://example.invalid/jewel.png,inline]\_b[../ui/jewel.png,inline]\_b[ui/jewel.png,inline,opaque]\_b[ui/jewel.png,0,0]\_b[ui/money.png,inline]メニュー"#
        let replay = try Self.safeReplay(of: script, inlineImagePaths: ["ui/jewel.png", "ui/money.png"])
        let tokens = SakuraScriptEngine().parse(script: replay.script, expandEnvironment: false)
        XCTAssertEqual(tokens, [Self.replayTiming, .command(name: "_b", args: [#"ui\jewel.png"#, "inline"]), .text("メニュー")])
        XCTAssertEqual(replay.excludedTokens, 6)
        XCTAssertFalse(try Self.safeReplay(of: script).script.contains(#"\_b["#))
    }

    func testBoardReplayKeepsBindingsWithoutGhostEvents() throws {
        let script = #"\p[8]\s[20000]\![bind,CONNECT60606,WHITE,1]\p[5]\s[17000]\![bind,OTHELLO34,BLACK,1]\![bind,DUMMY_OTHELLO35,DUMMY,1]\![bind,OTHELLO09,BLACK,1]\![bind,OTHER,PIECE,1]\![raise,OnExternal]\e"#
        let replay = try Self.safeReplay(of: script, expectsBalloon: false)
        let tokens = SakuraScriptEngine().parse(script: replay.script, expandEnvironment: false)
        XCTAssertEqual(tokens, [Self.replayTiming, .scope(8), .surface(20000),
                                .command(name: "!", args: ["bind-noevent", "CONNECT60606", "WHITE", "1"]),
                                .scope(5), .surface(17000),
                                .command(name: "!", args: ["bind-noevent", "OTHELLO34", "BLACK", "1"]),
                                .command(name: "!", args: ["bind-noevent", "DUMMY_OTHELLO35", "DUMMY", "1"]), .end])
        XCTAssertEqual(replay.excludedTokens, 3)
    }
}
