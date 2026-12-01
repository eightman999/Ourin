import Foundation
import Testing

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
}
