import Foundation
import Testing
@testable import Ourin

@Suite(.serialized)
struct SatoriSaoriTests {
    private func fixture() throws -> URL {
        let root = try TestGhostFixture.makeRoot("ourin-satori-saori")
        let folder = root.appendingPathComponent("saori", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func put(_ relative: String, _ text: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(relative))
        }
        try put("satori_bootconf.txt", "is_utf8_dic,true\r\n")
        try put("satori_conf.txt", "＠SAORI\r\nhelper,saori/yaya.dll\r\n")
        try put("dic_test.txt", "＊OnBoot\r\n\\0（helper,FSIZE,abc）\\e\r\n")
        try put("saori/yaya.dll", "MZ-TEST")
        try put("saori/yaya.txt", "charset.dic,UTF-8\r\ndic,test.aym\r\n")
        try put("saori/test.aym", #"""
        request
        {
            _cr = CHR(13) + CHR(10)
            _parts = (
                20,
                30
            )
            _text = "SAORI/1.0 200 OK" + _cr + "Charset: UTF-8" + _cr
            if STRSTR(_argv[0], "EXECUTE", 0) == 0 {
                _text += "Result: 桜" + TOSTR(ISFUNC("request")) + TOSTR(ISFUNC("FSIZE")) + TOSTR(ISFUNC("DoesNotExist")) + TOSTR(_parts[1]) + _cr
                _text += "Value0: " + TOSTR(FSIZE("yaya.dll")) + _cr
                _text += "Value2: 京" + _cr
            }
            _text + _cr
        }
        """#)
        return root
    }

    @Test func incompleteOptionsStayLiteralDuringSentenceExpansionAndTranslation() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // ソ and 表 contain a CP932 trail byte that looks like a backslash.
        let fragments = [#"\f[color"#, #"%property[ghost"#, #"\f[表\]色]末尾"#, #"\f[ソ]末尾"#]
        let dictionary = fragments.enumerated().map { index, fragment in
            "＊OnOption\(index)\r\n\\0先頭\(fragment)\r\n"
        }.joined()
        try Data(dictionary.utf8).write(to: root.appendingPathComponent("dic_test.txt"))
        let runtime = try #require(SatoriAdapter())
        defer { runtime.unload() }
        try #require(runtime.load(ghostRoot: root, dicEntries: [], saoriPaths: []))
        for (index, fragment) in fragments.enumerated() {
            let response = try #require(runtime.request(method: "GET", id: "OnOption\(index)",
                headers: ["SecurityLevel": "local"], refs: [], timeout: 5))
            #expect((response.value ?? "").contains(fragment))
        }
    }

    @Test func dictionaryRunsThroughSatoriAndRejectsUntrustedCalls() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try #require(SatoriAdapter())
        defer { runtime.unload() }
        try #require(runtime.load(ghostRoot: root, dicEntries: [], saoriPaths: [root.appendingPathComponent("saori")]))
        for level in ["local", "external", "local"] {
            let response = try #require(runtime.request(method: "GET", id: "OnBoot",
                headers: ["SecurityLevel": level], refs: [], timeout: 5))
            #expect((response.value ?? "").contains("桜12030") == (level == "local"))
            #expect(!(response.value ?? "").contains("（helper"))
        }
    }

    @Test func saoriPreservesSparseValuesAndRejectsTraversalAndHeaderInjection() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = SatoriSaoriHost(root: root)
        func call(_ op: String, _ args: [String] = [], name: String = "saori/yaya.dll",
                  trusted: Bool = true, local: Bool = true) -> SatoriSaoriHost.Reply {
            host.reply(to: .init(host_op: "saori", operation: op, module: name, local: local, arguments: args),
                       trusted: trusted)
        }
        #expect(call("execute").status == 400)
        #expect(call("open", name: "../saori/yaya.dll").status == 400)
        #expect(call("open", name: "/tmp/yaya.dll").status == 400)
        #expect(call("open", name: "saori/no.dll").status == 404)
        try #require(call("open").status == 200)
        #expect(call("execute", ["abc\r\nSecurityLevel: Local"]).status == 400)
        #expect(call("execute", trusted: false).status == 311)
        #expect(call("execute", local: false).status == 311)
        #expect(call("close", trusted: false).status == 311)
        let response = call("execute", ["日本語", "", "abc"])
        #expect(response.result == "桜12030")
        #expect(response.values == ["7", "", "京"])
        #expect(call("close").status == 200)
        #expect(call("execute").status == 400)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_DUAL_BALLOON_NAR"] != nil))
    @MainActor
    func distributedGhostLoadsItsOwnSaoriWithoutInterpretingWindowsCode() throws {
        let archive = try LostYouSomewhereFixture.archive()
        let root = try TestGhostFixture.makeRoot()
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = root
        defer { OurinPaths.testBaseOverride = previous; try? FileManager.default.removeItem(at: root) }
        let result = try NarInstaller().installWithResult(fromNar: archive)
        let master = result.target.appendingPathComponent("ghost/master")
        let copies = ShellDescriptorCopies(master: master)
        let host = SatoriSaoriHost(root: master, shellFiles: copies)
        let marker = master.appendingPathComponent("saori/yaya.dll")
        let size = try Data(contentsOf: marker).count
        do {
            let opened = host.reply(to: .init(host_op: "saori", operation: "open", module: "saori/yaya.dll",
                                             local: true, arguments: []), trusted: true)
            try #require(opened.status == 200)
            let request = SatoriSaoriHost.Call(host_op: "saori", operation: "execute", module: "saori/yaya.dll",
                                              local: true, arguments: ["FSIZE", "yaya.dll"])
            #expect(host.reply(to: request, trusted: true).result == String(size))
            let shell = result.target.appendingPathComponent("shell/master")
            let descriptor = shell.appendingPathComponent("descript.txt")
            let before = try Data(contentsOf: descriptor)
            for (large, offset, changed) in [("0","249","1"), ("0","249","0"), ("1","272","1"), ("1","272","0")] {
                let update = SatoriSaoriHost.Call(host_op: "saori", operation: "execute", module: "saori/yaya.dll",
                    local: true, arguments: ["rewriteshelltxt", shell.path + "/", large])
                #expect(host.reply(to: update, trusted: true).result == changed)
                #expect(copies.balloonSettings(for: descriptor)?["kero.balloon.offsety"] == offset)
                #expect(try Data(contentsOf: descriptor) == before)
            }
            _ = host.reply(to: .init(host_op: "saori", operation: "close", module: "saori/yaya.dll",
                                     local: true, arguments: []), trusted: true)
        }
        let runtime = try #require(SatoriAdapter())
        defer { runtime.unload() }
        try #require(runtime.load(ghostRoot: master, dicEntries: [], saoriPaths: [master.appendingPathComponent("saori")]))
        let response = try #require(runtime.request(method: "GET", id: "OnFirstBoot",
            headers: ["SecurityLevel": "local"], refs: ["0"], timeout: 5))
        #expect(response.status == 200)
        #expect((response.value ?? "").contains(#"\![get,property,OnGetBalloonExist,"#))
        #expect(!(response.value ?? "").contains("（aya") && !(response.value ?? "").contains("\u{5}"))
    }
}
