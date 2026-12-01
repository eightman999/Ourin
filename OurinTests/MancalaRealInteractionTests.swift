import AppKit
import CryptoKit
import Darwin
import XCTest
@testable import Ourin

final class MancalaRealInteractionTests: XCTestCase {
    private struct Manifest: Decodable {
        let ghostRoot: String
        let outputDirectory: String
        let baseDirectory: String
        let archive: String
        let worker: String
        let python: String
    }

    private static let archiveDigest = "f563f30707ddc099e9fa8e734ece3995db69a22768de44aaf1ac729e6455efce"
    private static let workerDigest = "3e33fafd5d97375ffe91cdd42145cb6b963926f23ea4386d5366a638efb8117e"
    private static let menu = [
        ("対局を始める", "OnMancalaStartMenu"),
        ("先手", "OnMancalaUserSelectFirst"),
        ("かんたん", "OnMancalaStartVsAiEasy"),
    ]
    private static let bonusText = "の連続手番です。"
    private static let regions = (0..<6).map { "hole_f\($0)" } + ["store_f"]
        + (0..<6).map { "hole_s\($0)" } + ["store_s"]

    @MainActor
    func testBoardClickMovesRealMancalaStonesAndKeepsTheTurn() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let manifestPath = environment["OURIN_MANCALA_INTERACTION_CASE"] else {
            throw XCTSkip("Set OURIN_MANCALA_INTERACTION_CASE to a dedicated Mancala scratch manifest.")
        }
        let manifestURL = Self.resolved(manifestPath)
        let root = manifestURL.deletingLastPathComponent()
        try require(root.deletingLastPathComponent().path == "/private/tmp"
                    && root.lastPathComponent.hasPrefix("ourin-mancala-interaction."),
                    "Expected a dedicated Mancala directory under /private/tmp.")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        let ghost = try child(manifest.ghostRoot, named: "package", of: root)
        let base = try child(manifest.baseDirectory, named: "data", of: root)
        let output = try child(manifest.outputDirectory, named: "output", of: root)
        let worker = try child(manifest.worker, named: "fixture.py", of: root)
        let archive = Self.resolved(manifest.archive)
        let python = Self.resolved(manifest.python)
        try require(environment["XCTestConfigurationFilePath"] != nil
                    && environment["OURIN_TEST_BASE_DIR"].map(Self.resolved) == base
                    && UkagakaModuleABI.physicalPath(for: OurinPaths.baseDirectory()) == base.path,
                    "The hosted test must use the manifest's isolated Ourin directory.")
        try require(archive.deletingLastPathComponent().path == "/private/tmp"
                    && python.path.hasPrefix("/opt/homebrew/Cellar/python"),
                    "Unexpected archive or interpreter location.")
        try require(digest(archive) == Self.archiveDigest && digest(worker) == Self.workerDigest,
                    "The checked archive or isolation worker changed.")
        _ = try XCTUnwrap(NSScreen.main, "A WindowServer session is required.")
        let app = try XCTUnwrap(NSApp)
        let delegate = try XCTUnwrap(AppDelegate.resolve())

        let defaults = UserDefaults.standard
        let argumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var settings = argumentDomain
        settings["OurinResource.__claimedBy"] = "MancalaRealInteractionTests"
        settings["OurinEnableFileLogging"] = false
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(argumentDomain, forName: UserDefaults.argumentDomain) }

        let runtime = try IsolatedMancalaRuntime(python: python, worker: worker, base: base)
        defer { runtime.unload() }
        let master = ghost.appendingPathComponent("ghost/master", isDirectory: true)
        let copiedProject = master.appendingPathComponent("ghost.asproj")
        let projectDigest = try digest(copiedProject)
        try require(runtime.load(context: .init(ghostURL: ghost, ghostRoot: master, moduleName: "aosora.dll")),
                    runtime.failure ?? "Isolated Aosora did not load Mancala.")
        let manager = GhostManager(ghostURL: ghost)
        let previousManager = delegate.ghostManager
        delegate.ghostManager = manager
        manager.shioriRuntime = runtime
        let bridge = EventBridge.shared
        let session = bridge.register(runtime: runtime, ghostManager: manager)
        defer {
            bridge.unregister(session)
            manager.shioriRuntime = nil
            manager.shutdown()
            delegate.ghostManager = previousManager
        }

        let descriptor = try XCTUnwrap(GhostConfiguration.load(from: master))
        manager.ghostConfig = descriptor
        manager.activeShellName = descriptor.defaultShellDirectory.isEmpty ? "master" : descriptor.defaultShellDirectory
        let shell = try XCTUnwrap(manager.loadShellPath())
        try require(UkagakaModuleABI.physicalPath(for: shell)?.hasPrefix(ghost.path + "/shell/") == true,
                    "Unexpected shell path.")
        manager.applyGhostConfiguration(descriptor, ghostRoot: master)
        manager.loadDressupConfiguration()
        _ = manager.loadStartupBalloon()
        manager.setupWindows()
        manager.updateSurface(id: 0)
        _ = try reply(runtime, id: "OnInitialize", method: "NOTIFY")
        let startup = try reply(runtime, id: "OnBoot")
        manager.runTranslatedScript(try XCTUnwrap(startup.value))
        try await settle(manager)

        let window = try XCTUnwrap(manager.characterWindows[0])
        try require(window.isVisible && window.frame.width >= 699 && window.frame.height >= 315,
                    "Expected a visible board containing the 699 × 315 region map, received \(window.frame).")
        try require(manager.collisionRegionName(at: CGPoint(x: 311, y: 220), scope: 0) == "hole_f2",
                    "The board's real region map did not resolve hole_f2.")

        let input = InputMonitor.shared
        let savedClickHandler = input.ghostClickHandler
        input.ghostClickHandler = nil
        var sendingFixtureEvent = false
        var deliveredClicks: [ShioriEvent] = []
        input.start { event in
            guard sendingFixtureEvent, event.id == .OnMouseClick || event.id == .OnMouseDoubleClick else { return }
            deliveredClicks.append(event)
            bridge.requestScript(event.id, params: event.params, to: manager, security: event.security)
        }
        defer {
            input.stop()
            input.ghostClickHandler = savedClickHandler
        }

        func click(_ point: CGPoint, count: Int) throws {
            sendingFixtureEvent = true
            defer { sendingFixtureEvent = false }
            let appPoint = CGPoint(x: point.x, y: window.frame.height - point.y)
            for clickCount in 1...count {
                for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: appPoint, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        eventNumber: 4000 + clickCount, clickCount: clickCount, pressure: 1
                    ))
                    try require(event.window === window, "The synthetic event did not resolve to the test window.")
                    app.sendEvent(event)
                }
            }
        }

        try click(CGPoint(x: 349, y: 157), count: 2)
        try await settle(manager)
        try require(deliveredClicks.last?.id == .OnMouseDoubleClick, "Missing AppKit double-click event.")
        for (title, eventID) in Self.menu {
            let choice = try XCTUnwrap(manager.pendingChoices.firstIndex { choice in
                guard choice.title.trimmingCharacters(in: .whitespaces) == title,
                      case .event(let id, let refs) = choice.action else { return false }
                return id == eventID && refs.isEmpty
            }, "The real response did not show \(title).")
            manager.selectInlineChoice(index: choice)
            try await settle(manager)
        }
        let before = try board(runtime)
        try require(before == [4, 4, 4, 4, 4, 4, 0, 4, 4, 4, 4, 4, 4, 0], "Unexpected initial board: \(before)")
        let beforeImage = try capture(window, to: output.appendingPathComponent("before.png"))
        let beforeCount = deliveredClicks.count

        try click(CGPoint(x: 311, y: 220), count: 1)
        try await settle(manager)
        let click = try XCTUnwrap(deliveredClicks.last)
        let expectedReferences = ["311", "220", "0", "0", "hole_f2", "0", "mouse"]
        try require(deliveredClicks.count == beforeCount + 1 && click.id == .OnMouseClick
                    && expectedReferences == (0..<7).map { click.params["Reference\($0)"] ?? "" }
                    && runtime.lastBoardClick == expectedReferences,
                    "The exact AppKit hit did not reach the isolated SHIORI.")
        let after = try board(runtime)
        try require(after == [4, 4, 0, 5, 5, 5, 1, 4, 4, 4, 4, 4, 4, 0], "Unexpected board after click: \(after)")
        try require(runtime.boardClickGaveBonus
                    && manager.balloonViewModels[0]?.text.contains(Self.bonusText) == true,
                    "The real bonus must appear in both SHIORI and the rendered balloon.")
        let afterImage = try capture(window, to: output.appendingPathComponent("after.png"))
        try require(beforeImage.pixelsWide == afterImage.pixelsWide && beforeImage.pixelsHigh == afterImage.pixelsHigh,
                    "Board image dimensions changed.")
        try require(pixelData(beforeImage) != pixelData(afterImage), "The stone move did not change board pixels.")
        _ = try capture(try XCTUnwrap(manager.balloonWindows[0]), to: output.appendingPathComponent("bonus.png"))
        _ = try reply(runtime, id: "OnDestroy", method: "NOTIFY")
        try runtime.close()
        try require(digest(archive) == Self.archiveDigest && digest(copiedProject) == projectDigest,
                    "The original archive or copied dictionary project changed.")
        let description: [String: Any] = [
            "archiveSHA256": Self.archiveDigest, "isolation": IsolatedMancalaRuntime.gateProof,
            "event": click.id.rawValue, "references": expectedReferences,
            "before": before, "after": after, "bonus": Self.bonusText, "changedWindowPixels": true,
        ]
        let report = try JSONSerialization.data(withJSONObject: description, options: [.prettyPrinted, .sortedKeys])
        try report.write(to: output.appendingPathComponent("result.json"), options: .atomic)
    }

    private func require(_ condition: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try condition() else { throw MancalaFixtureError(description: description) }
    }

    private static func resolved(_ path: String) -> URL {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return URL(fileURLWithPath: UkagakaModuleABI.physicalPath(for: url) ?? url.path)
    }

    private func child(_ path: String, named name: String, of root: URL) throws -> URL {
        let url = Self.resolved(path)
        try require(url.path == root.path + "/" + name, "Unexpected scratch path for \(name).")
        return url
    }

    private func digest(_ file: URL) throws -> String {
        try SHA256.hash(data: Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    private func settle(_ manager: GhostManager) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        try await Task.sleep(for: .milliseconds(120))
        while manager.isPlaying && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try require(!manager.isPlaying, "Timed out waiting for the board's Sakura Script.")
        try await Task.sleep(for: .milliseconds(120))
    }

    private func reply(_ runtime: IsolatedMancalaRuntime, id: String, method: String = "GET",
                       refs: [String] = []) throws -> ShioriRuntimeResponse {
        let response = try XCTUnwrap(runtime.request(method: method, id: id, refs: refs, timeout: 4),
                                     runtime.failure ?? "No SHIORI reply to \(id).")
        try require(response.ok, "SHIORI rejected \(id) with \(response.status).")
        return response
    }

    private func board(_ runtime: IsolatedMancalaRuntime) throws -> [Int] {
        try Self.regions.map { region in
            let response = try reply(runtime, id: "tooltip", refs: ["", "", "", "", region])
            let count = try XCTUnwrap(response.value)
            return try XCTUnwrap(count.hasSuffix("個") ? Int(count.dropLast()) : nil,
                                 "Missing stone count for \(region).")
        }
    }

    @MainActor
    private func capture(_ window: NSWindow, to file: URL) throws -> NSBitmapImageRep {
        try require(window.isVisible, "Only a visible fixture window can be captured.")
        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try png.write(to: file, options: .atomic)
        return image
    }

    private func pixelData(_ image: NSBitmapImageRep) throws -> Data {
        try XCTUnwrap(image.cgImage?.dataProvider?.data) as Data
    }
}

private struct MancalaFixtureError: Error, CustomStringConvertible {
    let description: String
}

private final class IsolatedMancalaRuntime: GhostShioriRuntime {
    static let gateProof = "kernel-isolation: outside-read=1 outside-write=1 scratch-write=1 loopback=1 child=1"
    var kind: ShioriRuntimeKind { .native }
    var resourceManager: ResourceManager?
    private(set) var isLoaded = false
    private(set) var failure: String?
    private(set) var lastBoardClick: [String]?
    private(set) var boardClickGaveBonus = false

    private struct Message: Encodable {
        let operation: String
        var method: String?
        var id: String?
        var refs: [String]?
    }

    private struct Reply: Decodable {
        let proof: String?
        let ok: Bool?
        let status: Int?
        let value: String?
    }

    private static let supportedEvents: Set<String> = [
        "OnInitialize", "OnDestroy", "OnBoot", "OnMouseClick", "OnMouseDoubleClick",
        "OnMancalaStartMenu", "OnMancalaUserSelectFirst", "OnMancalaStartVsAiEasy", "tooltip",
    ]
    private static let menuEvents: Set<String> = [
        "OnMancalaStartMenu", "OnMancalaUserSelectFirst", "OnMancalaStartVsAiEasy",
    ]

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var pending = Data()

    init(python: URL, worker: URL, base: URL) throws {
        process.executableURL = python
        process.arguments = ["-I", "-B", worker.path, "serve"]
        process.currentDirectoryURL = worker.deletingLastPathComponent()
        process.environment = ["HOME": base.path, "TMPDIR": base.path, "PATH": "/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        do {
            guard try receive(timeout: 5).proof == Self.gateProof else {
                throw MancalaFixtureError(description: "Missing Darwin isolation proof.")
            }
        } catch {
            unload()
            throw error
        }
    }

    func load(context: ShioriRuntimeLoadContext) -> Bool {
        do {
            isLoaded = try exchange(.init(operation: "load"), timeout: 5).ok == true
            return isLoaded
        } catch {
            failure = String(describing: error)
            return false
        }
    }

    func request(method: String, id: String, headers: [String: String],
                 refs: [String], timeout: TimeInterval) -> ShioriRuntimeResponse? {
        guard isLoaded, Self.supportedEvents.contains(id) else { return nil }
        do {
            let response = try exchange(.init(operation: "request", method: method, id: id, refs: refs),
                                        timeout: min(timeout, 5))
            if id == "OnMouseClick", refs.count > 4, refs[4] == "hole_f2" {
                lastBoardClick = refs
                boardClickGaveBonus = response.value?.contains("の連続手番です。") == true
            }
            let value = if id == "tooltip" { response.value } else { response.value.map(Self.visualOnly) }
            return ShioriRuntimeResponse(ok: response.ok == true, status: response.status ?? 0, value: value)
        } catch {
            failure = String(describing: error)
            return nil
        }
    }

    func close() throws {
        guard isLoaded else { return }
        let reply = try exchange(.init(operation: "stop"), timeout: 4)
        isLoaded = false
        guard reply.ok == true else { throw MancalaFixtureError(description: "Aosora unload failed.") }
    }

    func unload() {
        try? close()
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        try? output.fileHandleForReading.close()
    }

    private func exchange(_ message: Message, timeout: TimeInterval) throws -> Reply {
        var data = try JSONEncoder().encode(message)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
        return try receive(timeout: timeout)
    }

    private func receive(timeout: TimeInterval) throws -> Reply {
        let until = ProcessInfo.processInfo.systemUptime + timeout
        let file = output.fileHandleForReading
        var buffer = [UInt8](repeating: 0, count: 4096)
        while pending.count <= 1_048_576 {
            if let newline = pending.firstIndex(of: 10) {
                let data = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                return try JSONDecoder().decode(Reply.self, from: data)
            }
            let remaining = until - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            var descriptor = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, Int32(remaining * 1000)) > 0 else { break }
            let byteCount = buffer.withUnsafeMutableBytes { Darwin.read(file.fileDescriptor, $0.baseAddress, $0.count) }
            guard byteCount > 0 else { break }
            pending.append(contentsOf: buffer.prefix(byteCount))
        }
        throw MancalaFixtureError(description: "Isolated Aosora closed its pipe or exceeded its reply limit.")
    }

    private static func visualOnly(_ script: String) -> String {
        guard !script.isEmpty else { return "" }
        let tokens = SakuraScriptEngine().parse(script: script, expandEnvironment: false)
        let commands = tokens.compactMap { token -> String? in
            switch token {
            case .text(let text):
                return text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            case .scope(0): return #"\0"#
            case .scope(1): return #"\1"#
            case .surface(0): return #"\s[0]"#
            case .surface(-1): return #"\s[-1]"#
            case .newline: return #"\n"#
            case .end: return #"\e"#
            case .command("c", []): return #"\c"#
            case .command("_q", []): return #"\_q"#
            case .command("_?", []): return #"\_?"#
            case .command("!", ["*"]): return #"\![*]"#
            case .command("!", ["set", "balloontimeout", "-1"]): return #"\![set,balloontimeout,-1]"#
            case .command("_w", let args) where args.count == 1:
                guard let milliseconds = Int(args[0]), (0...500).contains(milliseconds) else { return nil }
                return "\\_w[\(milliseconds)]"
            case .command("!", let args)
                where args.count == 5 && args[0] == "anim" && args[1] == "offset" && args[2].hasPrefix("stone"):
                guard let stone = Int(args[2].dropFirst(5)), (0..<48).contains(stone),
                      let x = Int(args[3]), (0...699).contains(x),
                      let y = Int(args[4]), (-315...0).contains(y) else { return nil }
                return "\\![anim,offset,stone\(stone),\(x),\(y)]"
            case .command("q", let args) where args.count == 2 && menuEvents.contains(args[1]):
                let title = args[0]
                guard !title.contains(where: { "[],\"\\%".contains($0) }) else { return nil }
                return "\\q[\(title),\(args[1])]"
            default: return nil
            }
        }
        return #"\![set,timerinterval,0]"# + commands.joined()
    }
}
