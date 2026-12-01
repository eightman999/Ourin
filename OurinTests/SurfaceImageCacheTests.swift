import AppKit
import Foundation
import Testing
@testable import Ourin

@MainActor
struct SurfaceImageCacheTests {
    @Test func surfaceDefinitionsAreScopedToTheShellAndRefreshWhenTextChanges() throws {
        let root = try TestGhostFixture.makeRoot("ourin-shell-definition-cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        let firstShell = root.appendingPathComponent("shell/master")
        let secondShell = root.appendingPathComponent("shell/second")

        for number in 0..<4 {
            let content = "surface\(number)\n{\nelement0,base,part.png,0,0\n}\n"
            manager.cacheSurfaceDefinitions(shell: firstShell, content: content, table: nil)
            #expect(Set(manager.surfaceDefinitionSnapshot(for: firstShell).definitions.keys) == [number])
            #expect(manager.surfaceDefinitionSnapshot(for: secondShell).definitions.isEmpty)
            manager.cacheSurfaceDefinitions(shell: secondShell, content: content, table: nil)
            #expect(manager.surfaceDefinitionSnapshot(for: firstShell).definitions.isEmpty)
            #expect(Set(manager.surfaceDefinitionSnapshot(for: secondShell).definitions.keys) == [number])
        }
    }

    @Test func repeatedFramesReusePixelsAndSourceChangesInvalidateThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Ourin-SurfaceCache-\(UUID().uuidString)")
        let shell = root.appendingPathComponent("shell/master")
        try FileManager.default.createDirectory(at: shell, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = shell.appendingPathComponent("part.png")
        func write(_ color: NSColor, revision: TimeInterval) throws {
            let image = NSImage(size: NSSize(width: 64, height: 64))
            image.lockFocus(); color.setFill(); NSRect(x: 0, y: 0, width: 64, height: 64).fill(); image.unlockFocus()
            let tiff = try #require(image.tiffRepresentation)
            let data = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try data.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: revision)], ofItemAtPath: file.path)
        }
        try write(.red, revision: 100)
        let manager = GhostManager(ghostURL: root)
        defer { _ = manager.shutdown() }
        manager.parsedSurfaceDefs = SerikoParser.parseSurfaces("surface0\n{\nelement0,base,part.png,0,0\n}\n")
        let coldStart = ProcessInfo.processInfo.systemUptime
        let first = try #require(manager.loadImage(surfaceId: 0, scope: 0))
        let cold = ProcessInfo.processInfo.systemUptime - coldStart
        let warmStart = ProcessInfo.processInfo.systemUptime
        for _ in 0..<20 { #expect(manager.loadImage(surfaceId: 0, scope: 0) === first) }
        print("Surface cache: cold=\(cold * 1000)ms, warm-average=\((ProcessInfo.processInfo.systemUptime - warmStart) * 50)ms")
        #expect(manager.loadImage(surfaceId: 0, scope: 0, applyTransparency: false) !== first)
        try write(.blue, revision: 200)
        let revised = try #require(manager.loadImage(surfaceId: 0, scope: 0))
        #expect(revised !== first)
        let revisedTIFF = try #require(revised.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: revisedTIFF))
        let color = try #require(bitmap.colorAt(x: 32, y: 32)?.usingColorSpace(.deviceRGB))
        #expect(color.blueComponent > 0.9 && color.redComponent < 0.1)
        manager.parsedSurfaceDefs = SerikoParser.parseSurfaces("surface0\n{\nelement0,base,part.png,8,0\n}\n")
        #expect(manager.loadImage(surfaceId: 0, scope: 0) !== revised)
    }

    @Test func extensionlessElementsUsePNGAndInvalidateTheComposedSurfaceWhenItChanges() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = try TestGhostFixture.makeShell(in: root)
        let png = shell.appendingPathComponent("pieces/checker.png")
        try TestGhostFixture.writeSolidPNG(to: png, width: 17, height: 9)
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        let filenames = ["pieces/checker", #"pieces\checker"#, "pieces/checker.png"]
        manager.parsedSurfaceDefs = SerikoParser.parseSurfaces(filenames.enumerated().map { index, name in
            "surface\(index)\n{\nelement0,base,\(name),0,0\n}"
        }.joined(separator: "\n"))

        for id in filenames.indices {
            let image = try #require(manager.loadImage(surfaceId: id, scope: 0))
            #expect(image.size == CGSize(width: 17, height: 9))
            #expect(manager.loadImage(surfaceId: id, scope: 0) === image)
        }
        try TestGhostFixture.writeSolidPNG(to: png, width: 32, height: 11)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: png.path)
        for id in filenames.indices {
            #expect(manager.loadImage(surfaceId: id, scope: 0)?.size == CGSize(width: 32, height: 11))
        }
        let exact = png.deletingPathExtension()
        try TestGhostFixture.writeSolidPNG(to: exact, width: 12, height: 7)
        #expect(manager.loadImage(surfaceId: 0, scope: 0)?.size == CGSize(width: 12, height: 7))
        #expect(manager.loadImage(surfaceId: 2, scope: 0)?.size == CGSize(width: 32, height: 11))
    }
}
