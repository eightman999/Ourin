import Foundation
import Testing
@testable import Ourin

struct YayaDictionaryCompatibilityTests {
    @Test(arguments: ["/", "\\"])
    func splitPathReassemblesTheInputAndCopiesToADirectory(separator: String) throws {
        let core = try YayaCoreLineHarness(name: "FilePaths", dictionary: #"""
        Reassemble {
            _parts = SPLITPATH(_argv[0])
            _parts[0] + _parts[1] + _parts[2] + _parts[3]
        }
        Copy {
            _success = FCOPY(_argv[0], _argv[1])
            TOSTR(_success)
        }
        """#)
        defer { core.close() }
        let fm = FileManager.default
        for directory in ["saori", "profile"] {
            try fm.createDirectory(at: core.ghostRoot.appendingPathComponent(directory), withIntermediateDirectories: false)
        }
        try Data([1, 0, 255]).write(to: core.ghostRoot.appendingPathComponent("saori/db.base"))
        #expect(try core.load()["ok"] as? Bool == true)
        for path in ["C:\(separator)deep\(separator)name.ext", ".\(separator)saori\(separator)db.base", "extensionless", "root\(separator)"] {
            let response = try core.request(id: "Reassemble", refs: [path])
            #expect(response["value"] as? String == path)
        }
        let copy = try core.request(id: "Copy", refs: ["saori\(separator)db.base", "profile\(separator)"])
        #expect(copy["value"] as? String == "1")
        #expect(try Data(contentsOf: core.ghostRoot.appendingPathComponent("profile/db.base")) == Data([1, 0, 255]))
    }

    @Test
    func depthFailureKeepsSubsequentDictionaryRequestsUsable() throws {
        let core = try YayaCoreLineHarness(name: "Depth", dictionary: #"""
        Recursive {
            Recursive()
        }
        AfterRecursion {
            'present'
        }
        """#)
        defer { core.close() }
        #expect(try core.load()["ok"] as? Bool == true)
        for _ in 0..<3 {
            #expect(try core.request(id: "Recursive")["ok"] as? Bool == true)
            #expect(try core.request(id: "AfterRecursion")["value"] as? String == "present")
        }
    }

    @Test(arguments: [false, true])
    func renamedYayaUsesTheModuleConfigurationAndKeepsBasepathFileOperations(hasOfficialSave: Bool) throws {
        let fm = FileManager.default
        let package = fm.temporaryDirectory.appendingPathComponent("Ourin-YayaConfig-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: package) }
        let master = package.appendingPathComponent("ghost/master")
        let module = master.appendingPathComponent("Engine")
        let base = master.appendingPathComponent("Runtime")
        try fm.createDirectory(at: module, withIntermediateDirectories: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try """
        basepath, ../Runtime
        dic, t.dic
        include, settings.txt
        """.write(to: module.appendingPathComponent("rEnAmEd.TxT"), atomically: true, encoding: .utf8)
        try """
        save.auto, on
        charset.save, UTF-8
        """.write(to: module.appendingPathComponent("settings.txt"), atomically: true, encoding: .utf8)
        try "save.auto, off\ncharset.save, CP932\n"
            .write(to: base.appendingPathComponent("yaya.txt"), atomically: true, encoding: .utf8)
        try """
        ConfigurationProbe {
            GETSETTING("save.auto") + "/" + GETSETTING("charset.save") + "/" + saved_value
        }
        UpdateState {
            saved_value = "updated"
            saved_value
        }
        CopyBasepathFile {
            TOSTR(FCOPY("input.txt", "output.txt"))
        }
        """.write(to: base.appendingPathComponent("t.dic"), atomically: true, encoding: .utf8)
        let input = Data([1, 0, 255])
        try input.write(to: base.appendingPathComponent("input.txt"))

        let previous = base.appendingPathComponent("yaya_variable.cfg")
        let previousBytes = Data(#"{"saved_value":{"t":"s","v":"legacy"}}"#.utf8)
        try previousBytes.write(to: previous)
        let official = module.appendingPathComponent("Renamed_variable.cfg")
        let originalOfficialBytes = Data("//savefile_charset,UTF-8\nsaved_value,\"official\",\",\",\n".utf8)
        if hasOfficialSave {
            try originalOfficialBytes.write(to: official)
        }

        let context = prepareYayaDictionaries(
            .init(ghostURL: package, ghostRoot: master, moduleName: "engine\\Renamed.dll")
        )
        #expect(context.yayaRoot.standardizedFileURL.path == base.standardizedFileURL.path)
        #expect(context.dictionaryConfig?.file.lastPathComponent.lowercased() == "renamed.txt")
        #expect(context.dictionaryConfig?.moduleBasename == "Renamed")
        #expect(context.dictionaryEntries.map(\.path) == ["t.dic"])

        let adapter = try makeAdapter()
        defer { adapter.unload() }
        try #require(adapter.load(context: context))
        let originalValue = hasOfficialSave ? "official" : "legacy"
        #expect(adapter.request(method: "GET", id: "ConfigurationProbe")?.value == "on/UTF-8/\(originalValue)")
        #expect(adapter.request(method: "GET", id: "CopyBasepathFile")?.value == "1")
        #expect(try Data(contentsOf: base.appendingPathComponent("output.txt")) == input)
        #expect(adapter.request(method: "GET", id: "UpdateState")?.value == "updated")
        adapter.unload()

        #expect(fm.fileExists(atPath: official.path))
        #expect(try Data(contentsOf: previous) == previousBytes)
        if hasOfficialSave {
            let archived = module.appendingPathComponent("Renamed_variable.cfg.ourin-original")
            #expect(try Data(contentsOf: archived) == originalOfficialBytes)
        }
        let reopened = try makeAdapter()
        defer { reopened.unload() }
        try #require(reopened.load(context: context))
        #expect(reopened.request(method: "GET", id: "ConfigurationProbe")?.value == "on/UTF-8/updated")
    }

    @Test
    func invalidExplicitYayaConfigurationDoesNotActivateOtherSaveFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Ourin-YayaBoundary-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let ghost = root.appendingPathComponent("ghost")
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: ghost, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let external = outside.appendingPathComponent("Renamed.txt")
        let configuration = "save.auto, on\n"
        try configuration.write(to: external, atomically: true, encoding: .utf8)
        try configuration.write(to: ghost.appendingPathComponent("yaya.txt"), atomically: true, encoding: .utf8)
        let link = ghost.appendingPathComponent("Renamed.txt")
        try fm.createSymbolicLink(at: link, withDestinationURL: external)
        try """
        StoreState {
            saved_value = "stored"
            saved_value
        }
        """.write(to: ghost.appendingPathComponent("t.dic"), atomically: true, encoding: .utf8)

        let adapter = try makeAdapter()
        defer { adapter.unload() }
        try #require(adapter.load(ghostRoot: ghost,
                                  dicEntries: [.init(path: "t.dic", encoding: nil, sourceConfig: "", sourceLine: 0)],
                                  shioriHandshake: false,
                                  persistenceConfig: .init(file: link, ghost: ghost, moduleBasename: "Renamed")))
        #expect(adapter.request(method: "GET", id: "StoreState")?.value == "stored")
        adapter.unload()
        #expect(!fm.fileExists(atPath: ghost.appendingPathComponent("yaya_variable.cfg").path))
        #expect(!fm.fileExists(atPath: ghost.appendingPathComponent("Renamed_variable.cfg").path))
        #expect(!fm.fileExists(atPath: outside.appendingPathComponent("Renamed_variable.cfg").path))
        #expect(try String(contentsOf: external, encoding: .utf8) == configuration)
    }

    private func makeAdapter() throws -> YayaAdapter {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let executable = root.appendingPathComponent("yaya_core/build/yaya_core")
        try #require(FileManager.default.isExecutableFile(atPath: executable.path))
        return try #require(YayaAdapter(executableURL: executable))
    }
}
