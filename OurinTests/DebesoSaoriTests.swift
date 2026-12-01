import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Ourin

final class DebesoSaoriTests: XCTestCase {
    private struct TaromatiCase: Decodable {
        let sourceGhost: String
        let workingGhost: String
        let gatedHelper: String
        let gatedHelperSHA256: String
        let outputDirectory: String
    }

    private let fileManager = FileManager.default
    private let module = "saori\\debeso.dll"
    private let seedPath = "ghost/master/saori/debeso.db.base"
    private let taromatiSeedSHA256 = "37d2ca6a6a2833935164b487f439cfeda4dc0acb90e7a04904d5210b28758496"

    func testPackagedWorkerThroughRegistryAndManager() throws {
        guard ProcessInfo.processInfo.environment["OURIN_TEST_PACKAGED_DEBESO"] == "1" else {
            throw XCTSkip("Set OURIN_TEST_PACKAGED_DEBESO=1 to exercise the packaged SQLite worker.")
        }
        try requirePackagedWorker()
        let root = fileManager.temporaryDirectory.appendingPathComponent("Ourin-Debeso-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let master = root.appendingPathComponent("ghost/master")
        let saori = master.appendingPathComponent("saori")
        try fileManager.createDirectory(at: saori, withIntermediateDirectories: true)
        let marker = saori.appendingPathComponent("debeso.dll")
        try Data([0x4d, 0x5a]).write(to: marker)
        try Data().write(to: saori.appendingPathComponent("debeso.db"))

        let manager = makeSaoriManager(master: master)
        defer { manager.unloadAll() }
        let version = try manager.request(moduleName: module, requestText: "GET Version SAORI/1.0\r\nCharset: UTF-8\r\n\r\n")
        XCTAssertEqual(try SaoriProtocol.parseResponse(version).statusCode, 200)
        try assertReply(manager, ["CREATE TABLE Example (id INTEGER, 作者 TEXT)"], result: "0")
        try assertReply(manager, ["INSERT INTO Example VALUES (1, '第一')"], result: "0")
        try assertReply(manager, ["INSERT INTO Example VALUES (2, '第二')"], result: "0")
        try assertReply(manager, ["-f", "SELECT 作者 FROM Example ORDER BY id"], result: "2", values: ["第一", "第二"])
        try assertReply(manager, ["-f -j", "SELECT 作者 FROM Example ORDER BY id"], result: "第一\u{1}第二")
        let refused = try manager.execute(moduleName: module, arguments: ["ATTACH DATABASE 'outside.db' AS other"])
        XCTAssertLessThan(try XCTUnwrap(Int(refused.headerValue("Result") ?? "")), 0)
        XCTAssertFalse(fileManager.fileExists(atPath: saori.appendingPathComponent("outside.db").path))

        manager.unloadAll()
        let reloaded = makeSaoriManager(master: master)
        defer { reloaded.unloadAll() }
        try assertReply(reloaded, ["SELECT count(*) FROM Example"], result: "1", values: ["2"])
        XCTAssertEqual(try Data(contentsOf: marker), Data([0x4d, 0x5a]))
    }

    @MainActor
    func testPackagedWorkerWithIsolatedTaromati2() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let manifestPath = environment["OURIN_TAROMATI2_DEBESO_CASE"] else {
            throw XCTSkip("Set OURIN_TAROMATI2_DEBESO_CASE to the verified Seatbelt fixture manifest.")
        }
        try requirePackagedWorker()
        let config = try JSONDecoder().decode(TaromatiCase.self, from: Data(contentsOf: scratchURL(manifestPath)))
        let helper = try scratchURL(config.gatedHelper)
        let source = try scratchURL(config.sourceGhost)
        let working = try scratchURL(config.workingGhost, newEntry: true)
        let output = try scratchURL(config.outputDirectory, newEntry: true)
        _ = try XCTUnwrap(fileManager.isExecutableFile(atPath: helper.path) ? helper : nil)
        let helperHash = try sha256(helper)
        try requireCondition(helperHash == config.gatedHelperSHA256.lowercased(), "The helper hash must match the audited Seatbelt launcher.")
        try requireCondition(!contains(working, in: source) && !contains(output, in: source),
                             "Working data and artifacts must be outside the immutable source.")
        try requireCondition(!fileManager.fileExists(atPath: working.path), "The working ghost path must be unused.")
        try verifyPlainTree(at: source)
        let sourceSeed = source.appendingPathComponent(seedPath)
        let initialSeedHash = try sha256(sourceSeed)
        try requireCondition(initialSeedHash == taromatiSeedSHA256, "Use the pinned Taromati2 release database.")
        defer { XCTAssertEqual(try sha256(sourceSeed), initialSeedHash) }
        try fileManager.createDirectory(at: output, withIntermediateDirectories: true)
        try fileManager.copyItem(at: source, to: working)

        let master = working.appendingPathComponent("ghost/master")
        let root = try scratchURL(XCTUnwrap(environment["OURIN_TEST_BASE_DIR"]))
        try requireCondition(!contains(root, in: source), "The test base must be outside the immutable source.")
        let previousBase = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer { OurinPaths.testBaseOverride = previousBase }
        let defaults = UserDefaults.standard
        let argumentDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var testDefaults = argumentDomain
        testDefaults["OurinResource.__claimedBy"] = "DebesoSaoriTests"
        testDefaults["OurinEnableFileLogging"] = false
        defaults.setVolatileDomain(testDefaults, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(argumentDomain, forName: UserDefaults.argumentDomain) }

        try fileManager.createDirectory(at: master.appendingPathComponent("profile"), withIntermediateDirectories: true)
        let database = master.appendingPathComponent("saori/debeso.db")
        let savedDatabase = master.appendingPathComponent("profile/debeso.db")
        try requireCondition(!fileManager.fileExists(atPath: database.path) && !fileManager.fileExists(atPath: savedDatabase.path),
                             "Use an unbooted copy of the distribution.")

        let ghost = GhostManager(ghostURL: working)
        defer { ghost.shutdown() }
        ghost.ghostConfig = try XCTUnwrap(GhostConfiguration.load(from: master))
        let moduleName = ShioriRuntimeFactory.moduleName(for: ghost.ghostConfig)
        let context = ghost.makeShioriLoadContext(moduleName: moduleName, ghostRoot: master)
        XCTAssertEqual(moduleName.replacingOccurrences(of: "\\", with: "/").lowercased(), "shiori/aya.dll")
        XCTAssertEqual(context.dictionaryEntries.count, 77)
        XCTAssertEqual(context.yayaRoot.resolvingSymlinksInPath().path, master.resolvingSymlinksInPath().path)

        var evidence: [String: Any] = ["sourceSeedSHA256": initialSeedHash, "helperSHA256": helperHash,
                                       "dictionaryCount": context.dictionaryEntries.count]
        defer {
            if let report = try? JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]) {
                try? report.write(to: output.appendingPathComponent("report.json"), options: .atomic)
            }
        }
        let first = try exerciseTaromati(context: context, helper: helper, output: output, firstBoot: true)
        evidence["firstBoot"] = first
        let saved = try sha256(savedDatabase)
        try requireCondition(try sha256(database) == saved, "OnClose should copy the active SQLite database to the profile.")
        try fileManager.removeItem(at: database)
        let second = try exerciseTaromati(context: context, helper: helper, output: output, firstBoot: false)
        evidence["reload"] = second
        XCTAssertTrue(fileManager.fileExists(atPath: savedDatabase.path))
    }

    private func exerciseTaromati(context: ShioriRuntimeLoadContext, helper: URL, output: URL,
                                  firstBoot: Bool) throws -> [String: Any] {
        let runtime = try XCTUnwrap(YayaAdapter(executableURL: helper))
        defer { runtime.unload() }
        try requireCondition(runtime.load(context: context), "The isolated runtime must load through YayaAdapter.")
        let phase = firstBoot ? "initial" : "reload"
        var requestEvidence: [[String: Any]] = []
        func event(_ id: String, _ method: String = "GET", _ refs: [String] = [], script: Bool = false) throws -> String {
            let response = try XCTUnwrap(runtime.request(method: method, id: id,
                headers: ["Charset": "UTF-8", "Sender": "Ourin", "SecurityLevel": "local"], refs: refs, timeout: 25), id)
            let value = response.value ?? ""
            requestEvidence.append(["event": id, "method": method, "status": response.status,
                                    "bytes": value.utf8.count])
            if script {
                XCTAssertEqual(response.status, 200, id)
                XCTAssertFalse(value.isEmpty, id)
                try value.write(to: output.appendingPathComponent("\(phase)-\(id).txt"), atomically: true, encoding: .utf8)
            }
            return value
        }
        _ = try event("OnInitialize", "NOTIFY")
        _ = try event("OnNotifySelfInfo", "NOTIFY", ["", ""])
        _ = try event("OnNotifyUserInfo", "NOTIFY", ["Ourin Test Fixture"])
        _ = try event("OnLanguageChange", "NOTIFY", ["Japanese"])
        _ = try event(firstBoot ? "OnFirstBoot" : "OnBoot", "GET", [firstBoot ? "0" : "master"], script: true)

        let saori = makeSaoriManager(master: context.yayaRoot)
        let databaseCase = try queryTaromatiDatabase(saori, firstBoot: firstBoot)
        let menu = try event("OnResP", "GET", ["All_Author"], script: true)
        let authors = SakuraScriptEngine().parse(script: menu, expandEnvironment: false).compactMap { token -> String? in
            guard case .command("q", let args) = token, args.count >= 4,
                  args[1] == "OnResP", args[3] == "eras〓" else { return nil }
            return args[2]
        }
        XCTAssertEqual(authors.count, 78)
        XCTAssertEqual(Set(authors), databaseCase.authors)
        let poem = try event("OnPoesyShow", "GET", [databaseCase.title, databaseCase.author, databaseCase.author], script: true)
        XCTAssertTrue(poem.contains(databaseCase.title))
        XCTAssertTrue(poem.contains(databaseCase.author))
        _ = try event("OnClose", script: true)
        _ = try event("OnDestroy", "NOTIFY")
        runtime.unload()
        XCTAssertFalse(runtime.isLoaded)
        return ["events": requestEvidence, "menuChoices": authors.count, "databaseAuthors": databaseCase.authors.count,
                "databaseStateRestored": !firstBoot, "unloaded": !runtime.isLoaded]
    }

    private func queryTaromatiDatabase(_ saori: SaoriManager, firstBoot: Bool) throws -> (authors: Set<String>, title: String, author: String) {
        defer { saori.unloadAll() }
        let list = try saori.execute(moduleName: module, arguments: ["-f", "SELECT 作者 FROM Poesy"])
        XCTAssertEqual(list.statusCode, 200)
        XCTAssertEqual(list.headerValue("Result"), "310")
        let names = Set((0..<310).compactMap { list.headerValue("Value\($0)") })
        XCTAssertEqual(names.count, 78)
        let poem = try saori.execute(moduleName: module, arguments: ["-j", "SELECT 标题, 作者 FROM Poesy WHERE 标题 != '' AND 作者 != '' ORDER BY ID LIMIT 1"])
        XCTAssertEqual(poem.statusCode, 200)
        let fields = try XCTUnwrap(poem.headerValue("Result")).components(separatedBy: "\u{1}")
        try requireCondition(fields.count == 2 && fields.allSatisfy { !$0.isEmpty }, "A real poem must return a title and author.")
        if firstBoot {
            try assertReply(saori, ["CREATE TABLE OurinCompatibilityProbe (value TEXT)"], result: "0")
            try assertReply(saori, ["INSERT INTO OurinCompatibilityProbe VALUES ('restored')"], result: "0")
        } else {
            let restored = try saori.execute(moduleName: module, arguments: ["SELECT value FROM OurinCompatibilityProbe"])
            try requireCondition(restored.statusCode == 200 && restored.headerValue("Result") == "1" &&
                                 restored.headerValue("Value0") == "restored", "The profile database must restore the saved row.")
        }
        return (names, fields[0], fields[1])
    }

    private func assertReply(_ manager: SaoriManager, _ arguments: [String], result: String, values: [String] = []) throws {
        let reply = try manager.execute(moduleName: module, arguments: arguments, securityLevel: "local")
        XCTAssertEqual(reply.statusCode, 200)
        XCTAssertEqual(reply.headerValue("Result"), result)
        let returned = (0..<values.count).compactMap { reply.headerValue("Value\($0)") }
        XCTAssertEqual(returned, values)
        XCTAssertNil(reply.headerValue("Value\(values.count)"))
    }

    private func makeSaoriManager(master: URL) -> SaoriManager {
        let registry = SaoriRegistry(searchPaths: [master.appendingPathComponent("saori")])
        let manager = SaoriManager(registry: registry)
        manager.setGhostRoot(master)
        return manager
    }

    private func requirePackagedWorker() throws {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ourin-debeso")
        try requireCondition(fileManager.isExecutableFile(atPath: bundled.path), "Build Ourin with its packaged Debeso worker.")
    }

    private func verifyPlainTree(at root: URL) throws {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        let files = try XCTUnwrap(fileManager.enumerator(at: root, includingPropertiesForKeys: Array(keys)))
        for case let file as URL in files {
            let type = try file.resourceValues(forKeys: keys)
            try requireCondition(type.isSymbolicLink != true && (type.isRegularFile == true || type.isDirectory == true),
                                 "The NAR copy must contain only ordinary files and directories.")
        }
    }

    private func scratchURL(_ path: String, newEntry: Bool = false) throws -> URL {
        let input = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = if newEntry && !fileManager.fileExists(atPath: input.path) {
            try physicalURL(input.deletingLastPathComponent()).appendingPathComponent(input.lastPathComponent)
        } else {
            try physicalURL(input)
        }
        let scratchDirectories = try [URL(fileURLWithPath: "/private/tmp"), fileManager.temporaryDirectory]
            .map(physicalURL)
        try requireCondition(path.hasPrefix("/") && scratchDirectories.contains {
            contains(resolved, in: $0) && resolved.path != $0.path
        }, "Use absolute scratch paths for the fixture, helper, and results.")
        return resolved
    }

    private func physicalURL(_ url: URL) throws -> URL {
        let resolved = try XCTUnwrap(realpath(url.path, nil), "Resolve \(url.path)")
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    private func contains(_ item: URL, in directory: URL) -> Bool {
        let base = directory.path
        return item.path == base || item.path.hasPrefix(base + "/")
    }

    private func sha256(_ path: URL) throws -> String {
        try SHA256.hash(data: Data(contentsOf: path, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func requireCondition(_ value: Bool, _ message: String) throws {
        _ = try XCTUnwrap(value ? true : nil, message)
    }
}
