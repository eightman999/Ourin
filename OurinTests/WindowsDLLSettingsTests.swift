import CryptoKit
import Foundation
import Testing
@testable import Ourin

struct WindowsDLLSettingsTests {
    private typealias Permissions = WindowsDLLPermissions

    /// Metadata only. MinimalPE provides one .rdata section and no machine code.
    private func metadata(is64: Bool = false, exports: [String] = ["request"]) -> Data {
        var image = MinimalPE.build(exports: exports, imports: ["KERNEL32.dll"])
        let pe = 0x80
        let optional = pe + 24
        image[pe + 23] = 0x20 // IMAGE_FILE_DLL
        image[optional + 58] = 1 // SizeOfImage = 0x10000
        image[optional + 61] = 2 // SizeOfHeaders = 0x200
        image[optional + 30] = 0x10 // ImageBase = 0x100000
        if is64 {
            let start = optional + 96
            let directoryAndSection = Data(image[start..<(optional + 224 + 40)])
            image.replaceSubrange((start + 16)..<(start + 16 + directoryAndSection.count), with: directoryAndSection)
            image.resetBytes(in: start..<(start + 16))
            image[pe + 4] = 0x64
            image[pe + 5] = 0x86
            image[pe + 20] = 240
            image[optional + 1] = 2
            image[optional + 30] = 0
            image[optional + 26] = 0x10
        }
        image[optional + (is64 ? 108 : 92)] = 16
        return image
    }

    /// Use a private domain and synthetic PE data for each test.
    private func withDLL(_ run: (URL, UserDefaults) throws -> Void) throws {
        let suite = "OurinTests.DLLPermissions." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try TestGhostFixture.makeRoot("ourin-dll-settings")
        defer { try? FileManager.default.removeItem(at: directory) }
        let physical = try #require(UkagakaModuleABI.physicalPath(for: directory))
        let target = URL(fileURLWithPath: physical).appendingPathComponent("確認.DLL")
        try metadata().write(to: target)
        try run(target, defaults)
    }

    /// A PE containing a CLI header and stream directory only. No CLR or IL is run.
    private func cliMetadata(is64: Bool) -> Data {
        var image = metadata(is64: is64)
        func put(_ offset: Int, _ number: Int) {
            for i in 0..<4 { image[offset + i] = UInt8(truncatingIfNeeded: number >> (8 * i)) }
        }
        let dirs = 0x80 + 24 + (is64 ? 112 : 96)
        image.resetBytes(in: dirs..<(dirs + 16 * 8))
        image.resetBytes(in: 0x200..<0x400)
        put(dirs + 14 * 8, 0x1000)
        put(dirs + 14 * 8 + 4, 72)
        put(0x200, 72)
        put(0x204, 0x50002)
        put(0x208, 0x1080)
        put(0x20c, 0x180)
        put(0x210, 1)
        let root = 0x280
        put(root, 0x424a5342)
        put(root + 4, 0x10001)
        put(root + 12, 12)
        image.replaceSubrange((root + 16)..<(root + 26), with: "v4.0.30319".utf8)
        put(root + 28, 3 << 16)
        var cursor = root + 32
        for (name, offset, size) in [("#~", 96, 128), ("#Strings", 224, 64), ("#Blob", 288, 32)] {
            put(cursor, offset)
            put(cursor + 4, size)
            image.replaceSubrange((cursor + 8)..<(cursor + 8 + name.utf8.count), with: name.utf8)
            cursor += 8 + ((name.utf8.count + 4) & ~3)
        }
        let tables = root + 96
        put(tables + 4, 0x01000002)
        put(tables + 8, 0x41) // Module and MethodDef
        put(tables + 12, 1) // Assembly
        for i in 0...2 { put(tables + 24 + 4 * i, 1) }
        return image
    }

    @Test func managedDependenciesAreSeparateAndPinnedToBothFiles() throws {
        try withDLL { file, defaults in
            let image = cliMetadata(is64: true)
            let library = file.deletingLastPathComponent().appendingPathComponent("Helper.dll")
            try image.write(to: file)
            try image.write(to: library)
            let entry = try Permissions.inspect(file, role: .shiori, dependencyPaths: ["Helper.dll"])
            #expect(entry.managed == true && entry.allowManagedDependencies == true)
            #expect(entry.validEmulatorOptions && !entry.validWineOptions && !entry.permitsDialog)
            #expect(try Permissions.dependencySnapshots(for: entry).first?.bytes == image)
            try Permissions.approve(entry, in: defaults)
            #expect(Permissions.entries(in: defaults) == [entry])
            var invalid = entry
            invalid.allowManagedDependencies = nil
            #expect(!invalid.validEmulatorOptions)
            invalid = entry
            invalid.managed = nil
            #expect(!invalid.validEmulatorOptions)
            invalid = entry
            invalid.dependencies = nil
            #expect(!invalid.validEmulatorOptions)
            for name in ["System.dll", "system.text.dll", "Microsoft.CSharp.dll", "mscorlib.dll"] {
                #expect(throws: Permissions.Problem.dependencyPath) {
                    _ = try Permissions.inspect(file, role: .shiori, dependencyPaths: [name])
                }
            }
            for wrong in [cliMetadata(is64: false), metadata(is64: true)] {
                try wrong.write(to: library)
                #expect(throws: Permissions.Problem.dependencyImage) {
                    _ = try Permissions.inspect(file, role: .shiori, dependencyPaths: ["Helper.dll"])
                }
            }
            try (image + Data([1])).write(to: library)
            #expect(throws: Permissions.Problem.changed) { try Permissions.approve(entry, in: defaults) }
            #expect(throws: Permissions.Problem.changed) { _ = try Permissions.dependencySnapshots(for: entry) }
            try image.write(to: library)
            try (image + Data([2])).write(to: file)
            #expect(throws: Permissions.Problem.changed) { _ = try Permissions.dependencySnapshots(for: entry) }
            #expect(Permissions.entries(in: defaults) == [entry])
        }
    }

    @Test func managedRequiresExplicitModeAndDisallowsNativeOptions() throws {
        try withDLL { file, defaults in
            for is64 in [false, true] {
                let image = cliMetadata(is64: is64)
                let info = try #require(PEImageInfo.parse(image))
                #expect(info.supportsManagedHost && !info.supportsWindowsHost)
                #expect(info.emulatorLimitation == .clr)
                try image.write(to: file)
                let entry = try Permissions.inspect(file, role: .plugin)
                #expect(entry.managed == true)
                try Permissions.approve(entry, in: defaults)
                #expect(Permissions.entries(in: defaults) == [entry])
                #expect(!entry.permitsDialog)
                var withDialog = entry
                withDialog.allowManagedDialog = true
                try Permissions.approve(withDialog, in: defaults)
                #expect(Permissions.entries(in: defaults) == [withDialog])
                try Permissions.approve(entry, in: defaults)
                #expect(Permissions.entries(in: defaults) == [entry])
                var wrongMode = entry
                wrongMode.managed = nil
                #expect(throws: Permissions.Problem.changed) { try Permissions.approve(wrongMode, in: defaults) }
                for option in 0..<4 {
                    var bad = entry
                    switch option {
                    case 0: bad.dependencies = [.init(path: "foo.dll", sha256: entry.sha256)]
                    case 1: bad.resources = [.init(path: "talk.dic", sha256: entry.sha256)]
                    case 2: bad.privateSaves = true
                    default: bad.allowGUI = true
                    }
                    #expect(throws: Permissions.Problem.managedOptions) { try Permissions.approve(bad, in: defaults) }
                }
                for (offset, value) in [(0x210, 0), (0x210, 17), (0x240, 1), (0x280, 0), (0x2a3, 255),
                                        (0x2a8, 0), (0x2e6, 1)] {
                    var invalid = image
                    invalid[offset] = UInt8(value)
                    #expect(try #require(PEImageInfo.parse(invalid)).supportsManagedHost == false)
                    try invalid.write(to: file)
                    #expect(throws: PEImageInfo.EmulatorLimitation.clr) {
                        _ = try Permissions.inspect(file, role: .plugin)
                    }
                }
            }
        }
    }

    @Test func dependenciesAndDialogsAreOptInAndHashBound() throws {
        try withDLL { file, defaults in
            let dll = file.deletingLastPathComponent().appendingPathComponent("lib_1-v2.DLL")
            var bytes = metadata()
            bytes[0x260] = 65 // no request export
            try bytes.write(to: dll)
            let original = try Permissions.inspect(file, role: .plugin)
            #expect(original.dependencies == nil && original.allowGUI == nil && original.managed == nil)
            let paths = try Permissions.dependencyPaths([dll], for: file)
            var entry = try Permissions.inspect(file, role: .plugin, dependencyPaths: paths)
            entry.allowGUI = true
            try Permissions.approve(entry, in: defaults)
            #expect(Permissions.entries(in: defaults) == [entry])
            let snapshots = try Permissions.dependencySnapshots(for: entry)
            let snap = try #require(snapshots.first)
            #expect(snap.path == dll.lastPathComponent && snap.bytes == bytes)
            #expect(snap.digest == Data(SHA256.hash(data: bytes)))
            try (bytes + Data([42])).write(to: dll)
            #expect(throws: Permissions.Problem.changed) { _ = try Permissions.dependencySnapshots(for: entry) }
            #expect(throws: Permissions.Problem.changed) { try Permissions.approve(entry, in: defaults) }
            try Permissions.approve(original, in: defaults)
            #expect(Permissions.entries(in: defaults) == [original])
        }
    }

    @Test func approvalsKeepTheExactSubfolderAndRejectFileAliases() throws {
        try withDLL { file, defaults in
            let directory = file.deletingLastPathComponent()
            let child = directory.appendingPathComponent("saori")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let library = child.appendingPathComponent("Peer.dll")
            let bytes = metadata()
            try bytes.write(to: library)
            let paths = try Permissions.dependencyPaths([library], for: file)
            try #require(paths == ["saori/Peer.dll"])
            let entry = try Permissions.inspect(file, role: .shiori, dependencyPaths: paths)
            try Permissions.approve(entry, in: defaults)
            #expect(Permissions.entries(in: defaults) == [entry])
            let snapshot = try #require(try Permissions.dependencySnapshots(for: entry).first)
            #expect(snapshot.path == paths[0] && snapshot.bytes == bytes)
            #expect(throws: Permissions.Problem.dependencyPath) {
                _ = try Permissions.inspect(file, role: .shiori, dependencyPaths: paths + ["peer.DLL"])
            }
            try FileManager.default.linkItem(at: file, to: child.appendingPathComponent("alias.dll"))
            #expect(throws: Permissions.Problem.dependencyPath) {
                _ = try Permissions.inspect(file, role: .shiori, dependencyPaths: ["saori/alias.dll"])
            }
            try (bytes + Data([1])).write(to: library)
            #expect(throws: Permissions.Problem.changed) { _ = try Permissions.dependencySnapshots(for: entry) }
            try FileManager.default.moveItem(at: child, to: directory.appendingPathComponent("moved"))
            try FileManager.default.createSymbolicLink(at: child, withDestinationURL: directory.appendingPathComponent("moved"))
            #expect(throws: Permissions.Problem.path) { _ = try Permissions.dependencySnapshots(for: entry) }
        }
    }

    @Test func dependenciesRejectUntrustedNamesAndIncompatiblePEs() throws {
        try withDLL { file, _ in
            let directory = file.deletingLastPathComponent()
            let host = directory.appendingPathComponent("host.dll")
            let library = directory.appendingPathComponent("lib.dll")
            try metadata().write(to: host)
            let invalid = ["HOST.DLL", ".foo.dll", "a..b.dll", "../lib.dll", "/a.dll", "a\\b.dll", "あ.dll",
                           "sub//a.dll", "sub/../a.dll", "./a.dll", ".hidden/a.dll", "dir./a.dll", "sub/.dll",
                           "sub/HOST.dll", "sub/uSeR32.DLL", "sub/api-ms-custom.dll", "sub/dir/../peer.dll",
                           "lib.exe", "kernel32.dll", "uSeR32.DLL", "ext-ms-1.dll", "api-ms-a.dll",
                           "a b.dll", "a\0.dll", String(repeating: "a", count: 125) + ".dll"]
            for name in invalid {
                #expect(throws: Permissions.Problem.dependencyPath) {
                    _ = try Permissions.inspect(host, role: .shiori, dependencyPaths: [name])
                }
            }
            #expect(throws: Permissions.Problem.dependencyPath) {
                _ = try Permissions.inspect(host, role: .shiori, dependencyPaths: ["lib.dll", "LIB.dll"])
            }
            #expect(throws: Permissions.Problem.dependencySize) {
                _ = try Permissions.inspect(host, role: .shiori, dependencyPaths: (0...8).map { "\($0).dll" })
            }
            #expect(throws: Permissions.Problem.dependencyPath) {
                _ = try Permissions.dependencyPaths([directory.deletingLastPathComponent().appendingPathComponent("lib.dll")], for: host)
            }
            for bad in [metadata(is64: true), cliMetadata(is64: false), Data("abc".utf8)] {
                try bad.write(to: library)
                #expect(throws: Permissions.Problem.dependencyImage) {
                    _ = try Permissions.inspect(host, role: .shiori, dependencyPaths: ["lib.dll"])
                }
            }
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("alias.dll"), withDestinationURL: host)
            #expect(throws: Permissions.Problem.self) {
                _ = try Permissions.inspect(host, role: .shiori, dependencyPaths: ["alias.dll"])
            }
            let sparse = try FileHandle(forWritingTo: library)
            defer { try? sparse.close() }
            try sparse.truncate(atOffset: 32 * 1024 * 1024 + 1)
            #expect(throws: Permissions.Problem.dependencySize) {
                _ = try Permissions.inspect(host, role: .shiori, dependencyPaths: ["lib.dll"])
            }
        }
    }

    @Test func pluginDatabaseRequiresSeparateNativeApproval() throws {
        try withDLL { file, defaults in
            var missingEnd = try Permissions.inspect(file, role: .plugin)
            missingEnd.pluginDatabase = "mailBox.db"
            #expect(throws: Permissions.Problem.missingDatabaseUnload) {
                try Permissions.approve(missingEnd, in: defaults)
            }
            #expect(Permissions.entries(in: defaults).isEmpty)
            try metadata(exports: ["request", "unload"]).write(to: file)
            let root = file.deletingLastPathComponent()
            try Data("test".utf8).write(to: root.appendingPathComponent("strings.txt"))
            let plain = try Permissions.inspect(file, role: .plugin)
            try Permissions.approve(plain, in: defaults)
            #expect(Permissions.entries(in: defaults).first?.pluginDatabase == nil)
            var entry = try Permissions.inspect(file, role: .plugin, resourcePaths: ["strings.txt"])
            entry.allowGUI = true
            entry.pluginDatabase = "mailBox.DB"
            try Permissions.approve(entry, in: defaults)
            let stored = try #require(Permissions.entries(in: defaults).first)
            #expect(stored.pluginDatabase == "mailbox.db" && stored.allowGUI == true)
            #expect(try Permissions.resourceSnapshots(for: stored).count == 1)
            #expect(!stored.validWineOptions)
            var conflicting = entry
            conflicting.dependencies = [.init(path: "lib.dll", sha256: plain.sha256)]
            #expect(throws: Permissions.Problem.pluginDatabase) { try Permissions.approve(conflicting, in: defaults) }
            #expect(Permissions.entries(in: defaults) == [stored])
            try Permissions.approve(plain, in: defaults)
            #expect(Permissions.entries(in: defaults) == [plain])
        }
    }

    @Test func pluginDatabaseNamesAndOptionsAreBounded() throws {
        typealias Entry = WindowsDLLConfiguration.Entry
        let hash = String(repeating: "0", count: 64)
        let entry = Entry(role: .plugin, path: "/guest/plugin.dll", sha256: hash, pluginDatabase: "MailBox.Db")
        func decode(_ value: Entry) throws -> WindowsDLLConfiguration {
            var data = Data(#"{"backend":"emulator","modules":["#.utf8)
            data += try JSONEncoder().encode(value)
            data += Data("]}".utf8)
            return try JSONDecoder().decode(WindowsDLLConfiguration.self, from: data)
        }
        #expect(try decode(entry).modules.first?.pluginDatabase == "mailbox.db")
        for name in ["a.db", "0_1-A.db", String(repeating: "x", count: 64) + ".DB"] {
            var value = entry
            value.pluginDatabase = name
            #expect(value.validEmulatorOptions)
        }
        for name in ["", "a", ".db", "_a.db", "-a.db", "a.b.db", "a.dbx", "/a.db", "../a.db",
                     "C:\\a.db", "a.db\0", "a.db\n", "a b.db", "K.db", "和.db", String(repeating: "A", count: 65) + ".db"] {
            var value = entry
            value.pluginDatabase = name
            #expect(throws: Error.self) { _ = try decode(value) }
        }
        for role in [WindowsDLLConfiguration.Role.saori, .shiori] {
            let other = Entry(role: role, path: entry.path, sha256: hash, pluginDatabase: "data.db")
            #expect(!other.validEmulatorOptions)
        }
        let shared = Entry(role: .plugin, path: "/guest/SHARED_VALUE.dll", sha256: hash, pluginDatabase: "data.db")
        #expect(!shared.validEmulatorOptions)
        for option in 0..<4 {
            var incompatible = entry
            switch option {
            case 0: incompatible.managed = true
            case 1: incompatible.privateSaves = true
            case 2: incompatible.dependencies = [.init(path: "lib.dll", sha256: hash)]
            default: incompatible.allowManagedDialog = true
            }
            #expect(throws: Error.self) { _ = try decode(incompatible) }
        }
        for suffix in ["", "-journal", "-WAL", "-shm"] {
            for tail in ["", "/words.txt"] {
                var bad = entry
                bad.resources = [.init(path: "MAILBOX.DB" + suffix + tail, sha256: hash)]
                #expect(throws: Error.self) { _ = try decode(bad) }
            }
        }
        var permitted = entry
        permitted.resources = [.init(path: "docs/mailbox.db/words.txt", sha256: hash)]
        #expect(permitted.validEmulatorOptions)
    }

    /// Only the ODB1 envelope and SQLite page header are inspected. No host SQL is executed.
    private func databaseFrame(size: Int = 512, page: Int = 512, count: Int = 1,
                               patch: (Int, UInt8)? = nil) -> Data {
        var db = Data(count: size)
        db.replaceSubrange(0..<16, with: "SQLite format 3\0".utf8)
        db[16] = UInt8(truncatingIfNeeded: page >> 8)
        db[17] = UInt8(truncatingIfNeeded: page)
        db[18] = 1
        db[19] = 1
        for i in 0..<4 { db[31 - i] = UInt8(truncatingIfNeeded: count >> (8 * i)) }
        if let patch { db[patch.0] = patch.1 }
        let body = Data("ODB1".utf8) + db
        return body + Data(SHA256.hash(data: body))
    }

    @Test func pluginDatabaseChecksPageLayoutAndDigest() {
        let kind = WindowsDLLState.Kind.pluginDatabase("sample.db")
        #expect(kind.wireFlag == 64 && kind.databaseName == "sample.db")
        #expect(kind.accepts(databaseFrame()))
        #expect(kind.accepts(databaseFrame(size: 65_536, page: 1)))
        #expect(kind.accepts(databaseFrame(size: 65_536, page: 32_768, count: 2)))
        let max = WindowsDLLState.limit / 512
        #expect(kind.accepts(databaseFrame(size: (max - 1) * 512, count: max - 1)))
        #expect(!kind.accepts(databaseFrame(size: max * 512, count: max)))
        var corrupt = databaseFrame()
        corrupt[40] ^= 1
        for bad in [Data(), corrupt, databaseFrame(size: 511), databaseFrame(size: 513),
                    databaseFrame(page: 0), databaseFrame(page: 256, count: 2),
                    databaseFrame(size: 768, page: 768), databaseFrame(count: 0), databaseFrame(count: 2),
                    databaseFrame(patch: (15, 1)), databaseFrame(patch: (18, 2)), databaseFrame(patch: (19, 2))] {
            #expect(!kind.accepts(bad))
        }
        #expect(!WindowsDLLState.Kind.satori.accepts(databaseFrame()))
    }

    @Test func pluginDatabaseUsesPrivateDomainAndPreservesPreviousState() throws {
        try withDLL { file, _ in
            let old = OurinPaths.testBaseOverride
            OurinPaths.testBaseOverride = file.deletingLastPathComponent()
            defer { OurinPaths.testBaseOverride = old }
            let digest = Data(repeating: 5, count: 32)
            let kind = WindowsDLLState.Kind.pluginDatabase("MailBox.DB")
            let state = try WindowsDLLState(module: file, digest: digest, kind: kind)
            let valid = databaseFrame()
            try state.save(valid)
            #expect(throws: Error.self) { try state.save(Data()) }
            #expect(throws: Error.self) { try state.save(databaseFrame(count: 0)) }
            let reopened = try WindowsDLLState(module: file, digest: digest, kind: .pluginDatabase("mailbox.db"))
            #expect(reopened.saved == valid)
            #expect(state.url == reopened.url)
            let name = state.url.lastPathComponent
            #expect(name.count == 68 && name.hasSuffix(".dat") && name.prefix(64).allSatisfy(\.isHexDigit))
            let other = WindowsDLLState.Kind.pluginDatabase("other.db")
            #expect(try other.storageName(module: file, digest: digest) != name)
            #expect(try kind.storageName(module: file, digest: Data(repeating: 6, count: 32)) != name)
            #expect(try kind.storageName(module: file.appendingPathExtension("dll"), digest: digest) != name)
            for legacy in [WindowsDLLState.Kind.sharedValue, .satori, .yaya] {
                let scope = legacy == .sharedValue ? Data() : Data("SHIORI\0".utf8)
                let oldName = SHA256.hash(data: scope + Data(file.path.utf8) + digest)
                    .map { String(format: "%02x", $0) }.joined() + ".dat"
                #expect(try legacy.storageName(module: file, digest: digest) == oldName)
                #expect(oldName != name)
            }
        }
    }

    @Test func privateSavesRequireMatchingLoadAndUnloadWithoutRestrictingOrdinaryDLLs() throws {
        try withDLL { file, defaults in
            let directory = file.deletingLastPathComponent()
            let dll = directory.appendingPathComponent("yaya.dll")
            try Data("talk".utf8).write(to: directory.appendingPathComponent("talk.dic"))
            let multi = ["multi_loadu", "multi_request", "multi_unload"]
            for exports in [["request"], ["load", "request"], ["load", "request"] + multi, ["request", "unload"]] {
                try metadata(exports: exports).write(to: dll)
                let plain = try Permissions.inspect(dll, role: .shiori, resourcePaths: ["talk.dic"])
                try Permissions.approve(plain, in: defaults)
                var selected = plain
                selected.privateSaves = true
                let expected: Permissions.Problem = exports.contains("unload") ? .missingSaveLoad : .missingSaveUnload
                #expect(throws: expected) { try Permissions.approve(selected, in: defaults) }
                #expect(Permissions.entries(in: defaults) == [plain])
                try Permissions.revoke(plain, in: defaults)
            }
            for exports in [multi, ["loadu", "request", "unload"]] {
                try metadata(exports: exports).write(to: dll)
                var selected = try Permissions.inspect(dll, role: .shiori, resourcePaths: ["talk.dic"])
                selected.privateSaves = true
                try Permissions.approve(selected, in: defaults)
                #expect(Permissions.entries(in: defaults) == [selected])
                try Permissions.revoke(selected, in: defaults)
            }
        }
    }

    @Test func privateSavesRequireExplicitApprovalAndCanBeDisabled() throws {
        try withDLL { file, defaults in
            let directory = file.deletingLastPathComponent()
            try Data("talk".utf8).write(to: directory.appendingPathComponent("talk.dic"))
            for name in ["YAYA.DLL", "satori.dll"] {
                let dll = directory.appendingPathComponent(name)
                try metadata(exports: ["load", "request", "unload"]).write(to: dll)
                var entry = try Permissions.inspect(dll, role: .shiori, resourcePaths: ["talk.dic"])
                #expect(entry.supportsPrivateSaves && entry.privateSaves == nil)
                try Permissions.approve(entry, in: defaults)
                #expect(Permissions.entries(in: defaults) == [entry])
                entry.privateSaves = true
                try Permissions.approve(entry, in: defaults)
                #expect(Permissions.entries(in: defaults) == [entry])
                entry.resources = nil
                #expect(throws: Permissions.Problem.saveResources) { try Permissions.approve(entry, in: defaults) }
                entry.privateSaves = false
                try Permissions.approve(entry, in: defaults)
                entry.privateSaves = nil
                #expect(Permissions.entries(in: defaults) == [entry])
                try Permissions.revoke(entry, in: defaults)
            }
        }
    }

    @Test func privateSavesRejectConflictsAndUnsupportedModulesEvenInStoredEntries() throws {
        try withDLL { file, defaults in
            let directory = file.deletingLastPathComponent()
            let cases: [(String, Permissions.Role, String)] = [
                ("yaya.dll", .shiori, "YAYA_VARIABLE.CFG"),
                ("satori.dll", .shiori, "Satori_SaveData.txt"),
                ("yaya.dll", .plugin, "talk.dic"),
                ("satori.dll", .saori, "talk.dic"),
                ("other.dll", .shiori, "talk.dic")
            ]
            for (name, role, path) in cases {
                let dll = directory.appendingPathComponent(name)
                try metadata(exports: ["load", "request", "unload"]).write(to: dll)
                try Data("test".utf8).write(to: directory.appendingPathComponent(path))
                var entry = try Permissions.inspect(dll, role: role, resourcePaths: [path])
                entry.privateSaves = true
                #expect(throws: Permissions.Problem.saveResources) { try Permissions.approve(entry, in: defaults) }
                defaults.set(try JSONEncoder().encode([entry]), forKey: "Ourin.WindowsDLLPermissions.v1")
                #expect(Permissions.entries(in: defaults).isEmpty)
            }
        }
    }

    @Test func packedAyaIsMetadataOnlyForPortableHost() throws {
        let original = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CORE_SAMPLES/yaya-shiori-500/OriginalAya/aya5.dll")
        let data = try Data(contentsOf: original)
        let info = try #require(PEImageInfo.parse(data))
        #expect(info.supportsWindowsHost)
        #expect(info.emulatorLimitation == .writableExecutable)
        #expect(throws: PEImageInfo.EmulatorLimitation.writableExecutable) {
            _ = try Permissions.inspect(original, role: .shiori)
        }
        let message = Permissions.explanation(PEImageInfo.EmulatorLimitation.writableExecutable)
        #expect(message.contains("UPX") && message.contains("内蔵の栞"))
    }

    @Test func nativeStaticTLSIsCheckedForBothModuleAndDependency() throws {
        try withDLL { file, defaults in
            let peer = file.deletingLastPathComponent().appendingPathComponent("peer.dll")
            for is64 in [false, true] {
                let width = is64 ? 8 : 4
                let base = is64 ? 0x1_8000_0000 : 0x1800_0000
                let optional = 0x80 + 24
                let dirs = optional + (is64 ? 112 : 96)
                let tls = dirs + 9 * 8
                let sectionFlags = dirs + 16 * 8 + 36
                var image = metadata(is64: is64)
                func put(_ offset: Int, _ value: Int, bytes: Int = 4) {
                    for i in 0..<bytes { image[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
                }
                put(optional + (is64 ? 24 : 28), base, bytes: width)
                put(sectionFlags, 0xc0000040)
                put(tls, 0x10a0)
                put(tls + 4, width * 4 + 8)
                put(0x2a0, base + 0x10e0, bytes: width)
                put(0x2a0 + width, base + 0x10e4, bytes: width)
                put(0x2a0 + 2 * width, base + 0x10e8, bytes: width)
                put(0x2a0 + 3 * width, base + 0x10f0, bytes: width)
                put(0x2a0 + 4 * width, 1_048_576 - 4)
                let valid = image
                try image.write(to: file)
                try image.write(to: peer)
                let entry = try Permissions.inspect(file, role: .plugin, dependencyPaths: ["peer.dll"])
                #expect(entry.managed == nil && entry.dependencies?.count == 1)
                #expect(try Permissions.dependencySnapshots(for: entry).first?.bytes == valid)

                for (offset, value) in [(tls, 0), (tls, 0x11fc), (tls + 4, is64 ? 24 : 40),
                                        (optional + 56, 0xffff_ffff), (optional + 56, 0x10e8),
                                        (0x2a0 + width, 1), (0x2a0 + 2 * width, 0),
                                        (0x2a0 + 3 * width, 0xffff_ffff), (0x2a0 + 4 * width, 1_048_576 - 3),
                                        (0x2a4 + 4 * width, 0xf00000), (sectionFlags, 0x40000040)] {
                    image = valid
                    put(offset, value)
                    #expect(try #require(PEImageInfo.parse(image)).emulatorLimitation == .staticTLS)
                    try image.write(to: peer)
                    #expect(throws: Permissions.Problem.dependencyImage) {
                        _ = try Permissions.inspect(file, role: .plugin, dependencyPaths: ["peer.dll"])
                    }
                }
                image = cliMetadata(is64: is64)
                // Keep both directories independently well formed.
                put(optional + (is64 ? 24 : 28), base, bytes: width)
                put(sectionFlags, 0xc0000040)
                put(tls, 0x1050)
                put(tls + 4, width * 4 + 8)
                put(0x250 + 2 * width, base + 0x11f0, bytes: width)
                let info = try #require(PEImageInfo.parse(image))
                #expect(!info.supportsManagedHost && info.emulatorLimitation == .staticTLS)
            }
            #expect(Permissions.entries(in: defaults).isEmpty)
        }
    }

    @Test func nativeDelayImportsRequireUnboundRVAAndSeparateStorage() throws {
        for is64 in [false, true] {
            var image = metadata(is64: is64)
            image.append(Data(repeating: 0, count: 0x200))
            func put(_ offset: Int, _ value: Int) {
                for i in 0..<4 { image[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
            }
            let directories = 0x80 + 24 + (is64 ? 112 : 96)
            let delay = directories + 13 * 8, sections = directories + 16 * 8
            image[0x86] = 3
            put(sections + 36, 0x4000_0000)
            put(sections + 40 + 8, 0x200)
            put(sections + 40 + 12, 0x2000)
            put(sections + 40 + 16, 0x200)
            put(sections + 40 + 20, 0x400)
            put(sections + 40 + 36, 0xc000_0000)
            // The third section is virtual only, with no actual code.
            put(sections + 80 + 8, 0x200)
            put(sections + 80 + 12, 0x3000)
            put(sections + 80 + 36, 0x6000_0000)
            put(0x300, 0x11c0) // Regular import lookup table
            put(0x310, 0x2040) // Distinct IAT for the normal import
            put(0x3c0, 0x11b0)
            put(delay, 0x1130)
            put(delay + 4, 64)
            put(0x330, 1)
            put(0x334, 0x1190)
            put(0x338, 0x2000)
            put(0x33c, 0x2010)
            put(0x340, 0x11a0)
            image.replaceSubrange(0x390..<0x398, with: "peer.dll".utf8)
            put(0x3a0, 0x11b0)
            image.replaceSubrange(0x3b2..<0x3b7, with: "probe".utf8)
            put(0x410, 0x103000)
            let valid = try #require(PEImageInfo.parse(image))
            #expect(valid.emulatorLimitation == nil)
            #expect(valid.imports.contains("peer.dll") && valid.supportsWindowsHost)
            let good = image
            for (at, value) in [(delay + 4, 32), (0x330, 0), (0x330, 3), (0x338, 0x2010),
                                (0x310, 0x2000), (0x310, 0x2010), (0x310, 0x2011), (0x300, 0x11ff),
                                (0x33c, 0x11a0), (0x340, 0xfffffff8), (0x344, 1), (0x348, 1),
                                (0x34c, 1), (0x350, 1), (0x400, 1), (0x410, 0),
                                (0x410 + (is64 ? 8 : 4), 1), (0x3a0, 0xfffffff0)] {
                image = good
                put(at, value)
                #expect(try #require(PEImageInfo.parse(image)).emulatorLimitation == .delayedImports)
            }
            image = cliMetadata(is64: is64)
            put(delay, 0x1130)
            put(delay + 4, 64)
            #expect(try #require(PEImageInfo.parse(image)).supportsManagedHost == false)
        }
    }

    @Test func unsupportedSectionsAndDirectoriesCannotBeApproved() throws {
        try withDLL { file, defaults in
            for is64 in [false, true] {
                let baseline = metadata(is64: is64)
                let valid = try #require(PEImageInfo.parse(baseline))
                #expect(valid.emulatorLimitation == nil)
                #expect(valid.supportsWindowsHost)
                let directories = 0x80 + 24 + (is64 ? 112 : 96)
                let cases: [(Int, UInt8, PEImageInfo.EmulatorLimitation)] = [
                    (directories + 14 * 8, 1, .clr),
                    (directories + 9 * 8 + 4, 1, .staticTLS),
                    (directories + 13 * 8, 1, .delayedImports),
                    (directories + 16 * 8 + 39, 0xe0, .writableExecutable)
                ]
                for (offset, byte, reason) in cases {
                    var bad = baseline
                    bad[offset] = byte
                    let info = try #require(PEImageInfo.parse(bad))
                    #expect(info.emulatorLimitation == reason)
                    #expect(info.supportsWindowsHost && info.exports == valid.exports)
                    try bad.write(to: file)
                    let hash = SHA256.hash(data: bad).map { String(format: "%02x", $0) }.joined()
                    let entry = Permissions.Entry(role: .shiori, path: file.path, sha256: hash)
                    #expect(throws: reason) { try Permissions.approve(entry, in: defaults) }
                }
                // Padding after NumberOfRvaAndSizes is not a data directory.
                var unused = baseline
                unused[directories - 4] = 2
                unused[directories + 9 * 8] = 1
                #expect(try #require(PEImageInfo.parse(unused)).emulatorLimitation == nil)
            }
            #expect(Permissions.entries(in: defaults).isEmpty)
        }
    }

    @Test func malformedNamesAndTableCountsAreBounded() throws {
        var malformed = metadata()
        malformed[0x80 + 6] = 97
        #expect(try #require(PEImageInfo.parse(malformed)).emulatorLimitation == .tableSize)
        malformed = metadata()
        malformed[0x200 + 25] = 0x10 // 4097 exported names
        #expect(try #require(PEImageInfo.parse(malformed)).emulatorLimitation == .tableSize)
        malformed = metadata()
        malformed[0x380] = 0x1b
        let badImport = try #require(PEImageInfo.parse(malformed))
        #expect(badImport.imports.isEmpty)
        #expect(badImport.supportsWindowsHost)
        #expect(badImport.emulatorLimitation == .invalidName)
        malformed = metadata()
        malformed.replaceSubrange(0x260..<0x400, with: Data(repeating: 65, count: 0x400 - 0x260))
        malformed.append(0) // terminator outside the section cannot complete the name
        let unterminated = try #require(PEImageInfo.parse(malformed))
        #expect(unterminated.exports.isEmpty)
        #expect(unterminated.emulatorLimitation == .invalidName)
    }

    @Test func explicitPermissionsAreScopedToRoleAndPhysicalPath() throws {
        try withDLL { file, defaults in
            #expect(Permissions.entries(in: defaults).isEmpty)
            var shiori = try Permissions.inspect(file, role: .shiori)
            #expect(shiori.path == UkagakaModuleABI.physicalPath(for: file))
            let bytes = try Data(contentsOf: file)
            let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(shiori.sha256 == expected)
            #expect(shiori.preferWindows != true)
            #expect(Permissions.entries(in: defaults).isEmpty)
            try Permissions.approve(shiori, in: defaults)
            shiori.preferWindows = true
            try Permissions.approve(shiori, in: defaults)
            #expect(Permissions.entries(in: defaults) == [shiori])
            var plugin = try Permissions.inspect(file, role: .plugin)
            plugin.preferWindows = true
            try Permissions.approve(plugin, in: defaults)
            let rows = Permissions.entries(in: defaults)
            #expect(rows.count == 2)
            #expect(rows.first { $0.role == .plugin }?.preferWindows != true)
            #expect(!rows.contains { $0.role == .saori })
            try Permissions.revoke(shiori, in: defaults)
            #expect(Permissions.entries(in: defaults).map { $0.role } == [.plugin])
            try FileManager.default.removeItem(at: file)
            try Permissions.revoke(plugin, in: defaults)
            #expect(Permissions.entries(in: defaults).isEmpty)
        }
    }

    @Test func changedFileRequiresNewConfirmation() throws {
        try withDLL { file, defaults in
            let original = try Permissions.inspect(file, role: .saori)
            try Permissions.approve(original, in: defaults)
            let bytes = try Data(contentsOf: file)
            try (bytes + Data([42])).write(to: file, options: .atomic)
            #expect(throws: Permissions.Problem.changed) {
                try Permissions.approve(original, in: defaults)
            }
            let updated = try Permissions.inspect(file, role: .saori)
            #expect(updated.sha256 != original.sha256)
            #expect(Permissions.entries(in: defaults) == [original])
            try Permissions.approve(updated, in: defaults)
            #expect(Permissions.entries(in: defaults) == [updated])
        }
    }

    @Test func rejectsNonLocalLinksAndMalformedImages() throws {
        try withDLL { file, defaults in
            let root = file.deletingLastPathComponent()
            let link = root.appendingPathComponent("alias.dll")
            let parentLink = root.appendingPathComponent("linked")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: root)
            let remote = try #require(URL(string: "https://example.invalid/test.dll"))
            for rejected in [link, parentLink.appendingPathComponent(file.lastPathComponent), remote] {
                #expect(throws: Permissions.Problem.path) {
                    _ = try Permissions.inspect(rejected, role: .shiori)
                }
            }
            let wrongExtension = root.appendingPathComponent("test.exe")
            try FileManager.default.copyItem(at: file, to: wrongExtension)
            #expect(throws: Permissions.Problem.path) {
                _ = try Permissions.inspect(wrongExtension, role: .shiori)
            }
            var unsupported = try Data(contentsOf: file)
            let pe = unsupported[0x3c..<0x40].reversed().reduce(0) { $0 << 8 | Int($1) }
            unsupported[pe + 4] = 0x64
            unsupported[pe + 5] = 0xaa
            for data in [unsupported, Data("MZ".utf8)] {
                try data.write(to: file)
                #expect(throws: Permissions.Problem.incompatible) {
                    _ = try Permissions.inspect(file, role: .shiori)
                }
            }
            try Data().write(to: file)
            #expect(throws: Permissions.Problem.size) {
                _ = try Permissions.inspect(file, role: .shiori)
            }
            let sparse = try FileHandle(forWritingTo: file)
            defer { try? sparse.close() }
            try sparse.truncate(atOffset: 256 * 1024 * 1024 + 1)
            #expect(throws: Permissions.Problem.size) {
                _ = try Permissions.inspect(file, role: .shiori)
            }
            #expect(Permissions.entries(in: defaults).isEmpty)
        }
    }

    @Test func dictionarySelectionApprovalAndReplacementAreExplicit() throws {
        try withDLL { file, defaults in
            let root = file.deletingLastPathComponent()
            let folder = root.appendingPathComponent("辞書")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let words = folder.appendingPathComponent("words.DiC")
            let empty = root.appendingPathComponent("empty.ini")
            let text = Data([0x82, 0xa0, 0x0d, 0x0a])
            try text.write(to: words)
            try Data().write(to: empty)
            try Data("not selected".utf8).write(to: folder.appendingPathComponent("private.txt"))
            let paths = try Permissions.resourcePaths([words, empty], for: file)
            #expect(paths == ["辞書/words.DiC", "empty.ini"])
            for role in WindowsDLLConfiguration.Role.allCases {
                let bare = try Permissions.inspect(file, role: role)
                #expect(try Permissions.resourceSnapshots(for: bare).isEmpty)
                let selected = try Permissions.inspect(file, role: role, resourcePaths: paths)
                let snapshots = try Permissions.resourceSnapshots(for: selected)
                #expect(snapshots.map { $0.path } == paths)
                #expect(snapshots.map { $0.bytes } == [text, Data()])
                #expect(snapshots.first?.digest == Data(SHA256.hash(data: text)))
                try Permissions.approve(selected, in: defaults)
                #expect(Permissions.entries(in: defaults).first { $0.role == role } == selected)
            }
            let old = try #require(Permissions.entries(in: defaults).first { $0.role == .shiori })
            try Data("新しい辞書".utf8).write(to: words, options: .atomic)
            #expect(throws: Permissions.Problem.changed) { _ = try Permissions.resourceSnapshots(for: old) }
            #expect(throws: Permissions.Problem.changed) { try Permissions.approve(old, in: defaults) }
            #expect(Permissions.entries(in: defaults).contains(old))
            let updated = try Permissions.inspect(file, role: .shiori, resourcePaths: [paths[0]])
            try Permissions.approve(updated, in: defaults)
            #expect(Permissions.entries(in: defaults).contains(updated))
            #expect(!Permissions.entries(in: defaults).contains(old))
            try FileManager.default.removeItem(at: words)
            #expect(throws: Permissions.Problem.resourceRead) { _ = try Permissions.resourceSnapshots(for: updated) }
            try Permissions.revoke(updated, in: defaults)
            #expect(Permissions.entries(in: defaults).count == 2)
        }
    }

    @Test(arguments: ["AYM", "UkA"])
    func yayaModuleDictionariesRequireIndividualApproval(_ ext: String) throws {
        try withDLL { file, defaults in
            let dir = file.deletingLastPathComponent()
            let role: WindowsDLLConfiguration.Role = ext == "UkA" ? .plugin : .saori
            let library = dir.appendingPathComponent("library.\(ext)")
            let content = Data("テスト\u{1}桜\u{2}テスト\u{1}鈴\u{5}引数\r\n".utf8)
            try content.write(to: library)
            try content.write(to: dir.appendingPathComponent("other.\(ext.lowercased())"))
            let paths = try Permissions.resourcePaths([library], for: file)
            let entry = try Permissions.inspect(file, role: role, resourcePaths: paths)
            try Permissions.approve(entry, in: defaults)
            let selected = try #require(Permissions.entries(in: defaults).first)
            let snapshots = try Permissions.resourceSnapshots(for: selected)
            #expect(snapshots.map(\.path) == [library.lastPathComponent])
            #expect(snapshots.map(\.bytes) == [content])
            try Data([65, 3, 66]).write(to: library)
            #expect(throws: Permissions.Problem.resourceType) {
                _ = try Permissions.inspect(file, role: role, resourcePaths: paths)
            }
            try Data().write(to: library)
            #expect(throws: Permissions.Problem.changed) { _ = try Permissions.resourceSnapshots(for: selected) }
        }
    }

    @Test func deniesUnsafeDictionaryNamesEvenFromExternalConfiguration() throws {
        try withDLL { file, _ in
            let root = file.deletingLastPathComponent()
            let outside = root.deletingLastPathComponent().appendingPathComponent("outside.txt")
            #expect(throws: Permissions.Problem.resourcePath) {
                _ = try Permissions.resourcePaths([outside], for: file)
            }
            var entry = try Permissions.inspect(file, role: .plugin)
            for path in ["", "/x.txt", "C:/x.txt", "x\\y.txt", "x//y.txt", "a/../x.txt", "./x.txt",
                         ".secret/x.txt", ".x.txt", "illegal*.dic", "sub./x.txt", "sub /x.txt", "x.txt ", "x.txt.",
                         "x\ny.txt", "abc\0.txt", String(repeating: "あ", count: 170) + ".txt"] {
                entry.resources = [.init(path: path, sha256: "")]
                #expect(throws: Permissions.Problem.resourcePath) { _ = try Permissions.resourceSnapshots(for: entry) }
            }
            for path in ["values.dat", "foo.dll", "foo.txt.exe", "plain"] {
                entry.resources = [.init(path: path, sha256: "")]
                #expect(throws: Permissions.Problem.resourceType) { _ = try Permissions.resourceSnapshots(for: entry) }
            }
            entry.resources = [.init(path: "Dir/a.kis", sha256: ""), .init(path: "dir/A.KIS", sha256: "")]
            #expect(throws: Permissions.Problem.resourcePath) { _ = try Permissions.resourceSnapshots(for: entry) }
            entry.resources = (0...128).map { .init(path: "x\($0).cfg", sha256: "") }
            #expect(throws: Permissions.Problem.resourceSize) { _ = try Permissions.resourceSnapshots(for: entry) }
        }
    }

    @Test func rejectsDictionaryLinksBinaryAndOversizedFiles() throws {
        try withDLL { file, _ in
            let root = file.deletingLastPathComponent()
            let folder = root.appendingPathComponent("source")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dictionary = folder.appendingPathComponent("test.kis")
            try Data("hello".utf8).write(to: dictionary)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: folder)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: dictionary)
            for path in ["alias/test.kis", "link.txt"] {
                #expect(throws: Permissions.Problem.self) {
                    _ = try Permissions.inspect(file, role: .plugin, resourcePaths: [path])
                }
            }
            try Data([0x4d, 0x5a, 0, 1]).write(to: dictionary)
            #expect(throws: Permissions.Problem.resourceType) {
                _ = try Permissions.inspect(file, role: .saori, resourcePaths: ["source/test.kis"])
            }
            let sparse = try FileHandle(forWritingTo: dictionary)
            defer { try? sparse.close() }
            try sparse.truncate(atOffset: 8 * 1024 * 1024 + 1)
            #expect(throws: Permissions.Problem.resourceSize) {
                _ = try Permissions.inspect(file, role: .saori, resourcePaths: ["source/test.kis"])
            }
        }
    }

    @Test func exactPerFileLimitCountsTowardAggregateLimit() throws {
        try withDLL { file, _ in
            let folder = file.deletingLastPathComponent()
            let bytes = Data(repeating: 65, count: 8 * 1024 * 1024)
            let paths = ["one.txt", "two.cfg", "three.ini", "four.kis", "last.dic"]
            for name in paths.dropLast() {
                try bytes.write(to: folder.appendingPathComponent(name))
            }
            try Data([65]).write(to: folder.appendingPathComponent("last.dic"))
            #expect(throws: Permissions.Problem.resourceSize) {
                _ = try Permissions.inspect(file, role: .plugin, resourcePaths: paths)
            }
            let one = try Permissions.inspect(file, role: .plugin, resourcePaths: ["one.txt"])
            #expect(one.resources?.count == 1)
        }
    }
}
