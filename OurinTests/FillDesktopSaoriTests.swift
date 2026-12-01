import AppKit
import Foundation
import Testing
@testable import Ourin

struct FillDesktopSaoriTests {
    @MainActor
    @Test(arguments: [[255, 0, 0], [0, 0, 255], [255, 255, 0]] as [[UInt8]])
    func desktopContentRendersSolidColorOffscreen(_ rgb: [UInt8]) throws {
        let action = try #require(FillDesktopAction(wireValue: rgb))
        let color = try #require(action.displayColor)
        let view = FillDesktopColorView(frame: NSRect(x: 0, y: 0, width: 8, height: 8), color: color)
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        for (x, y) in [(0, 0), (3, 3), (7, 7)] {
            let pixel = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let actual = [pixel.redComponent, pixel.greenComponent, pixel.blueComponent, pixel.alphaComponent]
            #expect(actual.map { Int(($0 * 255).rounded()) } == rgb.map(Int.init) + [255])
        }
    }

    @Test
    func wireProtocolClampsColorsResetsAndRejectsExternalExecution() throws {
        var actions: [FillDesktopAction] = []
        func execute(_ method: String, level: String = "local", arguments: [String] = []) throws -> SaoriResponse {
            let headers = ["SecurityLevel: \(level)"] + arguments.enumerated().map { "Argument\($0.offset): \($0.element)" }
            let wire = ([method] + headers + ["", ""]).joined(separator: "\r\n")
            return try SaoriProtocol.parseResponse(FillDesktopSaori.handle(wire) { actions.append($0) })
        }
        #expect(try execute("GET Version SAORI/1.0").statusCode == 200)
        #expect(actions.isEmpty)
        let fill = try execute("EXECUTE SAORI/1.0", arguments: ["-1", " 9999999999999999999999", "25tail"])
        #expect(fill.statusCode == 200)
        #expect(fill.headerValue("Result") == "")
        #expect(try execute("EXECUTE SAORI/1.0", level: "external", arguments: ["255", "0", "0"]).statusCode == 311)
        #expect(try execute("EXECUTE SAORI/1.0").statusCode == 200)
        #expect(actions == [.color(red: 0, green: 255, blue: 25), .reset])
    }

    @MainActor
    @Test
    func productionSatoriHelperExecutesAliasesAndSyncWithoutDrawing() async throws {
        let helper = try #require(Bundle.main.url(forAuxiliaryExecutable: "satori_core"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Ourin-fill-desktop-\(UUID().uuidString)")
        let master = root.appendingPathComponent("ghost/master")
        let saori = master.appendingPathComponent("saori")
        try FileManager.default.createDirectory(at: saori, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try MinimalPE.build(exports: ["load", "request", "unload"], imports: ["USER32.dll"])
            .write(to: saori.appendingPathComponent("fill_desktop.dll"))
        try """
        ＠SAORI
        fill_desktop,saori/fill_desktop.dll
        fill_red,saori/fill_desktop.dll,255,0,0
        """.write(to: master.appendingPathComponent("satori_conf.txt"), atomically: true, encoding: .shiftJIS)
        try """
        ＊OnFill
        （fill_red）：red

        ＊OnSync
        ：yellow（sync,fill_desktop,255,255,0）

        """.write(to: master.appendingPathComponent("dic00-fill.txt"), atomically: true, encoding: .shiftJIS)

        var actions: [FillDesktopAction] = []
        let runtime = try #require(SatoriAdapter(executableURL: helper, fillDesktopEffect: { actions.append($0) }))
        defer { runtime.unload() }
        try #require(runtime.load(context: .init(ghostURL: root, ghostRoot: master, moduleName: "satori.dll")))
        let headers = ["SecurityLevel": "local"]
        #expect(runtime.request(method: "GET", id: "OnFill", headers: headers,
                                refs: [], timeout: 3)?.status == 200)
        #expect(runtime.request(method: "GET", id: "OnFill", headers: ["SecurityLevel": "external"],
                                refs: [], timeout: 3)?.status == 200)
        #expect(actions == [.color(red: 255, green: 0, blue: 0)])

        let sync = runtime.request(method: "GET", id: "OnSync", headers: headers, refs: [], timeout: 3)
        #expect(sync?.value?.contains("\\![raise,OnDirectSaoriCall,fill_desktop,255,255,0]") == true)
        #expect(actions.count == 1)
        #expect(runtime.request(method: "GET", id: "OnDirectSaoriCall", headers: headers,
                                refs: ["fill_desktop", "255", "255", "0"], timeout: 3)?.status == 204)
        #expect(runtime.request(method: "GET", id: "OnDirectSaoriCall", headers: headers,
                                refs: ["fill_desktop"], timeout: 3)?.status == 204)
        #expect(actions == [.color(red: 255, green: 0, blue: 0), .color(red: 255, green: 255, blue: 0), .reset])

        let manager = GhostManager(ghostURL: root)
        manager.shioriRuntime = runtime
        defer {
            manager.shioriRuntime = nil
            manager.shutdown()
        }
        manager.runTranslatedNotifyScript("\\![raise,OnDirectSaoriCall,fill_desktop,0,0,255]",
                                          security: .external(origin: "https://example.invalid"))
        manager.runTranslatedNotifyScript("\\![raise,OnDirectSaoriCall,fill_desktop,0,255,0]")
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while actions.count < 4, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(actions == [.color(red: 255, green: 0, blue: 0), .color(red: 255, green: 255, blue: 0),
                            .reset, .color(red: 0, green: 255, blue: 0)])
    }
}
