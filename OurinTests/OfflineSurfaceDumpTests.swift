import Foundation
import CoreGraphics
import ImageIO
import Testing
@testable import Ourin

struct OfflineSurfaceDumpTests {
    private func fixture(_ body: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let shell = root.appendingPathComponent("sample/shell/small", isDirectory: true)
        let master = root.appendingPathComponent("sample/ghost/master", isDirectory: true)
        try fm.createDirectory(at: shell, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: master, withIntermediateDirectories: true)
        try Data("name,a\"b\nseriko.defaultsurfacedirectoryname,small\nshiori,not-loaded.dll".utf8)
            .write(to: master.appendingPathComponent("descript.txt"))
        try Data("name,Mini\nseriko.use_self_alpha,full\nsakura.bindgroup5.name,Hat,Blue".utf8)
            .write(to: shell.appendingPathComponent("descript.txt"))
        let text = """
        surface0
        {
        element0,overlay,surface1.png,0,0
        element1,overlay,surface2.png,-2,1
        animation3.name,wave
        animation3.interval,never
        animation3.pattern0,overlay,2,10,5,4
        animation3.pattern1,overlay,-1,10,0,0
        animation5.interval,bind
        animation5.pattern0,overlay,2,0,7,0
        }
        kero.surface.alias
        {
        9,[2]
        }
        """
        try Data(text.utf8).write(to: shell.appendingPathComponent("surfaces2.txt"))
        for (id, w, h) in [(1, 4, 3), (2, 2, 4), (10, 99, 88)] {
            let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                                 bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let data = try OfflineSurfaceDumpRenderer.png(#require(context.makeImage()))
            try data.write(to: shell.appendingPathComponent("surface\(id).png"))
        }
        try body(root, shell)
    }

    private func size(_ root: URL, _ name: String) throws -> [Int] {
        let source = try #require(CGImageSourceCreateWithURL(root.appendingPathComponent(name) as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return [image.width, image.height]
    }

    @Test func individualBoundsAndAnimationFrames() throws {
        try fixture { root, _ in
            let tool = try #require(OurinToolCommand(rawValue: "--offline-dump"))
            let args = [root.appendingPathComponent("sample").path, "--dump-surface-list", "surface0",
                        "--dump-shell", "Mini", "--dump-animation", "wave", "--dump-output-prefix", "x_",
                        "--dump-output-dir", root.appendingPathComponent("out").path]
            #expect(tool.run(arguments: args) == 0)
            #expect(try size(root, "out/x_0.png") == [6, 5])
            #expect(try size(root, "out/x_0_0000.png") == [9, 8])
            #expect(try size(root, "out/x_0_0001.png") == [6, 5])
            let pinned = try Data(contentsOf: root.appendingPathComponent("out/x_0.png"))
            #expect(tool.run(arguments: args) == 2)
            #expect(try Data(contentsOf: root.appendingPathComponent("out/x_0.png")) == pinned)
        }
    }

    @Test func scopeAliasesRangesAndBinding() throws {
        try fixture { root, _ in
            let first = try OfflineSurfaceDump(arguments: ["sample", "--dump-surface-list=1,surface2-9,!2",
                "--dump-scope", "1", "--dump-error-log", "empty.csv"], cwd: root)
            #expect(first.run() == 0)
            #expect(try size(root, "surface1.png") == [4, 3])
            #expect(try size(root, "surface9.png") == [2, 4])
            for name in ["empty.csv", "surface2.png", "surface10.png"] {
                #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
            }
            let bind = try OfflineSurfaceDump(arguments: ["sample", "--dump-surface-list", "0", "--dump-bind", "Hat,Blue"], cwd: root)
            #expect(bind.run() == 0)
            #expect(try size(root, "surface0.png") == [11, 5])
        }
    }

    @Test func diagnosticsUseQuotedBOMCSVAndSeverity() throws {
        try fixture { root, shell in
            let missing = try OfflineSurfaceDump(arguments: ["sample", "--dump-surface-list", "7,20-22",
                "--dump-error-log", "missing.csv"], cwd: root)
            #expect(missing.run() == 1)
            let csv = try Data(contentsOf: root.appendingPathComponent("missing.csv"))
            #expect(csv.starts(with: [0xef, 0xbb, 0xbf]))
            #expect(String(decoding: csv, as: UTF8.self).hasSuffix(",\"a\"\"b\",\"Warning\",\"Missing surface 7\"\r\n"))
            let invalid = try OfflineSurfaceDump(arguments: ["sample", "--dump-shell", "missing",
                "--dump-surface-list", "1", "--dump-error-log", "shell.csv"], cwd: root)
            #expect(invalid.run() == 2)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("surface1.png").path))
            try Data("surface1\n{\n".utf8).write(to: shell.appendingPathComponent("surfaces3.txt"))
            let check = try OfflineSurfaceDump(arguments: ["sample", "--dump-error-log", "syntax.csv"], cwd: root)
            #expect(check.run() == 2)
            let error = try String(contentsOf: root.appendingPathComponent("syntax.csv"), encoding: .utf8)
            #expect(error.contains("surfaces3.txt:Line=2"))
        }
    }

    @Test func rejectsEscapesHugeListsAndUnsafeInputs() throws {
        for option in [["--dump-output-prefix", "../x"], ["--dump-output-prefix", "z\\x"],
                       ["--dump-surface-list", "0-2000000000"], ["--dump-surface-list", "1,,2"],
                       ["--dump-surface-option", "collision,unknown"], ["--dump-scope", "-1"]] {
            #expect(throws: OfflineSurfaceDump.Failure.self) { try OfflineSurfaceDump(arguments: ["sample"] + option) }
        }
        try fixture { root, shell in
            let fm = FileManager.default
            try fm.createSymbolicLink(at: shell.appendingPathComponent("link.png"),
                                      withDestinationURL: shell.appendingPathComponent("surface1.png"))
            for name in ["link.png", "../escape.png", "/outside.png"] {
                try Data("surface4\n{\nelement0,overlay,\(name),0,0\n}".utf8).write(to: shell.appendingPathComponent("surfaces.txt"))
                let dump = try OfflineSurfaceDump(arguments: ["sample", "--dump-surface-list", "4"], cwd: root)
                #expect(dump.run() == 2)
            }
            #expect(!fm.fileExists(atPath: root.appendingPathComponent("surface4.png").path))
        }
    }

    /// Use a top-to-bottom RGBA buffer to check geometry independently of AppKit backing scale.
    private func pixels(_ root: URL, _ filename: String) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithURL(root.appendingPathComponent(filename) as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                             bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try #require(context.data)
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: image.width * image.height * 4))
    }

    @Test func moveFramesKeepTheSameOriginAndIgnoreDummySurface() throws {
        try fixture { root, shell in
            let source = """
            surface1
            {
            animation1.interval,always
            animation1.pattern0,move,0,300,0,0
            animation1.pattern1,move,999,600,2,1
            animation1.pattern2,move,,300,-1,-1
            animation1.pattern3,move,0,300,0,0
            }
            """
            try Data(source.utf8).write(to: shell.appendingPathComponent("surfaces.txt"))
            let dump = try OfflineSurfaceDump(arguments: ["sample", "--dump-surface-list", "1",
                "--dump-animation", "1", "--dump-error-log", "move.csv"], cwd: root)
            #expect(dump.run() == 0)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("move.csv").path))
            #expect(try size(root, "surface1.png") == [4, 3])
            for (frame, origin) in [(1, 1), (3, 2), (0, 0), (1, 1)].enumerated() {
                let filename = "surface1_000\(frame).png"
                #expect(try size(root, filename) == [7, 5])
                let data = try pixels(root, filename)
                let opaque = stride(from: 3, to: data.count, by: 4).filter { data[$0] > 0 }.map { $0 / 4 }
                #expect(opaque.count == 12)
                #expect(opaque.first == origin.1 * 7 + origin.0)
            }
        }
    }

    @Test func excessiveMoveIsRejectedBeforeAllocatingACanvas() throws {
        try fixture { root, shell in
            let source = "surface1\n{\nanimation2.interval,always\nanimation2.pattern0,move,0,10,-2147483648,0\n}"
            try Data(source.utf8).write(to: shell.appendingPathComponent("surfaces.txt"))
            let dump = try OfflineSurfaceDump(arguments: ["sample", "--dump-surface-list", "1"], cwd: root)
            #expect(dump.run() == 2)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("surface1.png").path))
        }
    }

    @Test func collisionLabelsAndExplicitBacklogSquare() throws {
        try fixture { root, shell in
            let source = """
            surface10
            {
            icon.rect,10,20,70,60
            collision0,20,22,58,50,Head
            collisionex1,Eye,ellipse,20,55,40,65
            collisionex2,小,circle,80,20,8
            collisionex3,Tri,polygon,75,50,85,50,80,75
            }
            """
            try Data(source.utf8).write(to: shell.appendingPathComponent("surfaces.txt"))
            for option in ["collision", "backlog", "backlog,collision"] {
                let args = ["sample", "--dump-surface-list", "10", "--dump-surface-option", option, "--dump-output-prefix", option]
                let dump = try OfflineSurfaceDump(arguments: args, cwd: root)
                #expect(dump.run() == 0)
            }
            #expect(try size(root, "collision10.png") == [99, 88])
            #expect(try size(root, "backlog10.png") == [60, 60])
            #expect(try size(root, "backlog,collision10.png") == [60, 60])
            let overlay = try pixels(root, "collision10.png")
            let cropped = try pixels(root, "backlog,collision10.png")
            let original = try pixels(root, "backlog10.png")
            #expect(overlay[1] == 0) // no surface outline
            #expect(overlay[4 * (49 * 99 + 36) + 1] > 0)
            #expect(cropped[4 * (39 * 60 + 26) + 1] > 0)
            #expect(original[4 * (39 * 60 + 26) + 1] == 0)
            // At least one white text pixel inside the first label, away from the cyan outline.
            let text = (23..<35).contains { y in
                (21..<54).contains { x in
                    let i = 4 * (y * 99 + x)
                    return overlay[i] > 120 && overlay[i + 1] > 120 && overlay[i + 2] > 120
                }
            }
            #expect(text)
        }
    }

    @Test func automaticFaceFallbackAndBaseRelease() throws {
        try fixture { root, shell in
            let source = """
            surface10
            {
            collision0,10,10,40,50,顔
            animation1.interval,never
            animation1.pattern0,base,2,10
            animation1.pattern1,base,-1,10
            }
            surface2
            {
            icon.rect,0,0,2,2
            }
            """
            try Data(source.utf8).write(to: shell.appendingPathComponent("surfaces.txt"))
            let args = ["sample", "--dump-surface-list", "10", "--dump-animation", "1",
                        "--dump-surface-option", "backlog", "--dump-error-log", "margin.csv"]
            let dump = try OfflineSurfaceDump(arguments: args, cwd: root)
            #expect(dump.run() == 1)
            #expect(try size(root, "surface10.png") == [40, 40])
            #expect(try size(root, "surface10_0000.png") == [2, 2])
            #expect(try size(root, "surface10_0001.png") == [40, 40])
            let log = try String(contentsOf: root.appendingPathComponent("margin.csv"), encoding: .utf8)
            #expect(log.contains("without an automatic margin"))
        }
    }
}
