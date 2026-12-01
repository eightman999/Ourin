import AppKit
import CryptoKit
import Darwin
import XCTest
@testable import Ourin

final class FillDesktopRealWindowTests: XCTestCase {
    private struct Fixture: Decodable {
        let ghostRoot: String
        let isolatedHelper: String
        let helperSHA256: String
        let results: String
    }

    @MainActor
    func testRealNineOneChangesAndRestoresTheDesktopWindow() async throws {
        guard let manifest = ProcessInfo.processInfo.environment["OURIN_REAL_FILL_DESKTOP_CASE"] else {
            throw XCTSkip("Set OURIN_REAL_FILL_DESKTOP_CASE to the verified Seatbelt fixture.")
        }
        let config = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: scratchURL(manifest)))
        let ghost = try scratchURL(config.ghostRoot)
        let master = ghost.appendingPathComponent("ghost/master")
        let output = try scratchURL(config.results)
        let helper = try scratchURL(config.isolatedHelper)
        let digest = try SHA256.hash(data: Data(contentsOf: helper, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
        _ = try XCTUnwrap(digest == config.helperSHA256 ? true : nil, "Use the audited isolated launcher.")
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let runtime = try XCTUnwrap(SatoriAdapter(executableURL: helper))
        let manager = GhostManager(ghostURL: ghost)
        defer {
            manager.shioriRuntime = nil
            manager.shutdown()
            runtime.unload()
        }
        try XCTSkipIf(NSApp.windows.contains { $0.identifier == FillDesktopPresentation.windowIdentifier && $0.isVisible },
                      "The test app already has an active desktop effect.")
        let context = ShioriRuntimeLoadContext(ghostURL: ghost, ghostRoot: master, moduleName: "satori.dll")
        _ = try XCTUnwrap(runtime.load(context: context) ? true : nil)
        manager.shioriRuntime = runtime

        func choice(_ title: String, security: ShioriSecurityContext = .local) throws -> String {
            let response = try XCTUnwrap(runtime.request(method: "GET", id: "OnChoiceSelect", headers: security.shioriHeaders(),
                                                        refs: [title], timeout: 4))
            XCTAssertEqual(response.status, 200)
            return response.value ?? ""
        }
        func requireSync(_ response: String, arguments: [String]) throws {
            let expected = ["raise", "OnDirectSaoriCall", "fill_desktop"] + arguments
            let tokens = SakuraScriptEngine().parse(script: response, expandEnvironment: false)
            _ = try XCTUnwrap(tokens.contains(.command(name: "!", args: expected)) ? true : nil)
            manager.runTranslatedNotifyScript("\\![\(expected.joined(separator: ","))]")
        }
        func window() -> NSWindow? {
            NSApp.windows.first { $0.identifier == FillDesktopPresentation.windowIdentifier && $0.isVisible }
        }
        func verify(_ label: String, rgb: [Int]) async throws -> Int {
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(20))
                guard let window = window(), let view = window.contentView as? FillDesktopColorView,
                      let color = view.color.usingColorSpace(.sRGB) else { continue }
                let components = [color.redComponent, color.greenComponent, color.blueComponent]
                guard components.map({ Int(($0 * 255).rounded()) }) == rgb else { continue }
                XCTAssertEqual(window.frame, screen.frame)
                XCTAssertTrue(window.ignoresMouseEvents)
                XCTAssertGreaterThan(window.level.rawValue, Int(CGWindowLevelForKey(.desktopWindow)))
                XCTAssertLessThan(window.level.rawValue, Int(CGWindowLevelForKey(.desktopIconWindow)))
                let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
                guard windows.contains(where: { $0[kCGWindowNumber as String] as? Int == window.windowNumber }) else { continue }
                let center = NSRect(x: view.bounds.midX - 4, y: view.bounds.midY - 4, width: 8, height: 8)
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: center))
                view.cacheDisplay(in: center, to: bitmap)
                let pixel = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
                let rendered = [pixel.redComponent, pixel.greenComponent, pixel.blueComponent, pixel.alphaComponent]
                // WindowServer and AppKit apply the active display profile to the cached pixels.
                XCTAssertEqual(rendered.map { $0 >= 0.5 }, (rgb + [255]).map { $0 == 255 })
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: output.appendingPathComponent("\(label).png"), options: .atomic)
                return window.level.rawValue
            }
            return try XCTUnwrap(nil as Int?, "No live \(label) desktop overlay reached the primary screen.")
        }

        _ = try choice("あか")
        let level = try await verify("red", rgb: [255, 0, 0])
        _ = try choice("あお", security: .external(origin: "https://example.invalid"))
        _ = try await verify("red-after-external-request", rgb: [255, 0, 0])
        _ = try choice("あお")
        _ = try await verify("blue", rgb: [0, 0, 255])
        try requireSync(choice("きいろ"), arguments: ["255", "255", "0"])
        _ = try await verify("yellow", rgb: [255, 255, 0])
        try requireSync(choice("もどす"), arguments: [])
        for _ in 0..<50 where window() != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(window())
        let report: [String: Any] = ["colors": ["red", "blue", "yellow"], "windowLevel": level,
                                     "externalRequestChangedColor": false, "restored": window() == nil]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("desktop-effect.json"), options: .atomic)
    }

    private func scratchURL(_ path: String) throws -> URL {
        let physical = try XCTUnwrap(realpath(path, nil), "Use an existing isolated test path.")
        defer { free(physical) }
        let resolved = String(cString: physical)
        _ = try XCTUnwrap(resolved.hasPrefix("/private/tmp/") ? true : nil)
        return URL(fileURLWithPath: resolved)
    }
}
