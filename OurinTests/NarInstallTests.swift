import Testing
import Foundation
@testable import Ourin

private final class UpdateDownloadURLProtocol: URLProtocol {
    static var payload = Data()
    static var deletePayload: Data?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "ourin-update.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let isDelete = request.url?.path.hasSuffix("/delete.txt") == true
        let responseStatus = isDelete && Self.deletePayload == nil ? 404 : 200
        let responsePayload = isDelete ? (Self.deletePayload ?? Data()) : Self.payload
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: responseStatus,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Length": String(responsePayload.count)]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if responseStatus == 200 {
            client?.urlProtocol(self, didLoad: responsePayload)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized)
struct NarInstallTests {
    @Test func aSingleWrapperWorksForInspectionAndAttachedFiles() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("OurinNarWrapped-\(UUID())", isDirectory: true)
        let prior = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = prior
            try? fm.removeItem(at: base)
        }
        let archive = try makeComplexNar(
            installTxt: "type,ghost\ndirectory,wrapped\nballoon.directory,author-balloon",
            attachedDirs: [("ghost/master", "descript.txt", "name,Wrapped"),
                           ("author-balloon", "descript.txt", "name,Author Balloon")],
            wrapper: "Author Release"
        )
        defer { try? fm.removeItem(at: archive.deletingLastPathComponent()) }
        let installer = NarInstaller()
        #expect(try installer.inspectManifest(fromNar: archive).directory == "wrapped")
        let result = try installer.installWithResult(fromNar: archive)
        #expect(fm.fileExists(atPath: result.target.appendingPathComponent("ghost/master/descript.txt").path))
        #expect(fm.fileExists(atPath: base.appendingPathComponent("balloon/author-balloon/descript.txt").path))
        #expect(!fm.fileExists(atPath: result.target.appendingPathComponent("Author Release").path))
    }

    @Test(arguments: ["shell\\master", ".\\shell\\master", "shell\\\\master"])
    func normalizeMixedWindowsDirectoriesPreservesBothTrees(mixedPath: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("shell/master"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent(mixedPath), withIntermediateDirectories: true)
        try "original".write(to: root.appendingPathComponent("shell/master/keep.txt"), atomically: true, encoding: .utf8)
        try "added".write(to: root.appendingPathComponent(mixedPath + "/added.txt"), atomically: true, encoding: .utf8)
        try "nested".write(to: root.appendingPathComponent(mixedPath + "/sub\\nested.txt"), atomically: true, encoding: .utf8)

        try ZipUtil.normalizeWindowsPaths(at: root)

        #expect(try String(contentsOf: root.appendingPathComponent("shell/master/keep.txt"), encoding: .utf8) == "original")
        #expect(try String(contentsOf: root.appendingPathComponent("shell/master/added.txt"), encoding: .utf8) == "added")
        #expect(try String(contentsOf: root.appendingPathComponent("shell/master/sub/nested.txt"), encoding: .utf8) == "nested")
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(mixedPath).path))
    }

    @Test
    func normalizeAmbiguousFileDoesNotOverwrite() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("ghost/master"), withIntermediateDirectories: true)
        let original = root.appendingPathComponent("ghost/master/descript.txt")
        try "original".write(to: original, atomically: true, encoding: .utf8)
        try "conflict".write(to: root.appendingPathComponent("ghost\\master\\descript.txt"), atomically: true, encoding: .utf8)
        #expect(throws: NarInstaller.Error.self) { try ZipUtil.normalizeWindowsPaths(at: root) }
        #expect(try String(contentsOf: original, encoding: .utf8) == "original")
    }

    @Test
    func normalizeWindowsTraversalCannotWriteOutsideRoot() throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = work.appendingPathComponent("extracted")
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let outside = work.appendingPathComponent("keep.txt")
        try "original".write(to: outside, atomically: true, encoding: .utf8)
        try "conflict".write(to: root.appendingPathComponent("..\\keep.txt"), atomically: true, encoding: .utf8)
        #expect(throws: NarInstaller.Error.self) { try ZipUtil.normalizeWindowsPaths(at: root) }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "original")
    }

    @Test
    func parseInstallTxt() throws {
        let raw = "type,ghost\ndirectory,foo"
        let manifest = try InstallTxtParser.parse(raw)
        #expect(manifest.type == "ghost")
        #expect(manifest.directory == "foo")
    }

    /// `type,saori` の設置先解決（UKADOC 未規定のため Ourin 定義:
    /// accept あり → 対象ゴーストの ghost/master/<dir>、なし → 共有 saori/<dir>）
    @Test
    func saoriInstallTargetResolution() throws {
        let shared = try OurinPaths.installTarget(forType: "saori", directory: "mciaudior")
        #expect(shared.path.hasSuffix("/saori/mciaudior"))

        let ghostLocal = try OurinPaths.installTarget(forType: "saori", directory: "mciaudior", accept: "emily4")
        #expect(ghostLocal.path.hasSuffix("/ghost/emily4/ghost/master/mciaudior"))
    }

    @Test
    func installUtf8Nar() throws {
        let nar = try makeSampleNar(encoding: .utf8, dirName: "sample1_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: nar.deletingLastPathComponent()) }
        let installer = NarInstaller()
        let target = try installer.install(fromNar: nar)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test
    func installSjisNar() throws {
        let sjisEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.shiftJIS.rawValue)))
        let nar = try makeSampleNar(encoding: sjisEnc, dirName: "sample_sjis_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: nar.deletingLastPathComponent()) }
        let installer = NarInstaller()
        let target = try installer.install(fromNar: nar)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test
    func secureCopyAcceptsAnAliasedRootAndRejectsEscapingDestinationLinks() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("OurinNar-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("installed")
        let alias = root.appendingPathComponent("alias")
        let outside = root.appendingPathComponent("outside")
        for dir in [source.appendingPathComponent("nested"), destination, outside] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let payload = Data("nar".utf8)
        try payload.write(to: source.appendingPathComponent("nested/install.txt"))
        try fm.createSymbolicLink(at: alias, withDestinationURL: destination)
        try ZipUtil.secureCopyTree(from: source, to: alias)
        #expect(try Data(contentsOf: destination.appendingPathComponent("nested/install.txt")) == payload)

        let nested = destination.appendingPathComponent("nested")
        try fm.removeItem(at: nested)
        try fm.createSymbolicLink(at: nested, withDestinationURL: outside)
        #expect(throws: NarInstaller.Error.self) { try ZipUtil.secureCopyTree(from: source, to: alias) }
        #expect(!fm.fileExists(atPath: outside.appendingPathComponent("install.txt").path))
    }

    @Test
    func updateDescriptorParsesRelativeAndAbsoluteEntries() throws {
        let text = """
        ; comment
        patch1.nar,2026-01-01
        https://example.com/ghost/patch2.nar\u{0001}meta
        """
        let base = URL(string: "https://example.com/ghost/")!
        let urls = UpdateDescriptorParser.parse(text, baseURL: base)
        #expect(urls.contains(URL(string: "https://example.com/ghost/patch1.nar")!))
        #expect(urls.contains(URL(string: "https://example.com/ghost/patch2.nar")!))
    }

    @Test
    func updateDescriptorKeepsStandardMD5Metadata() throws {
        let text = """
        charset,UTF-8
        file,ghost/master/dic.dic\u{0001}900150983cd24fb0d6963f7d28e17f72\u{0001}size=3\u{0001}date=2026-08-13T00:00:00\u{0001}
        """
        let base = URL(string: "https://example.com/ghost/")!
        let entries = UpdateDescriptorParser.parseEntries(text, baseURL: base)
        #expect(entries.count == 1)
        #expect(entries.first?.url == URL(string: "https://example.com/ghost/ghost/master/dic.dic")!)
        #expect(entries.first?.relativePath == "ghost/master/dic.dic")
        #expect(entries.first?.expectedMD5 == "900150983cd24fb0d6963f7d28e17f72")
        #expect(UpdateDescriptorParser.isValidDescriptor(text, baseURL: base))
    }

    @Test
    func updateDescriptorRejectsHTMLInsteadOfTreatingItAsNoUpdates() throws {
        let text = "<html><body>404 Not Found</body></html>"
        let base = URL(string: "https://example.com/ghost/")!
        #expect(UpdateDescriptorParser.parseEntries(text, baseURL: base).isEmpty)
        #expect(!UpdateDescriptorParser.isValidDescriptor(text, baseURL: base))
    }

    @Test
    func updateDescriptorRequiresMD5ForNetworkUpdates() throws {
        let text = "file,ghost/master/dic.dic\u{0001}size=3\u{0001}"
        let base = URL(string: "https://example.com/ghost/")!
        #expect(!UpdateDescriptorParser.isValidDescriptor(text, baseURL: base, requireMD5: true))
        #expect(UpdateDescriptorParser.parseEntries(text, baseURL: base, requireMD5: true).isEmpty)
    }

    @Test
    func updateDescriptorRejectsDotSegmentsAndWindowsDrivePaths() throws {
        let base = URL(string: "https://example.com/ghost/")!
        let text = "../outside.txt\u{0001}900150983cd24fb0d6963f7d28e17f72\nfoo/../bar.txt\u{0001}900150983cd24fb0d6963f7d28e17f72\nC:\\outside.txt\u{0001}900150983cd24fb0d6963f7d28e17f72"
        #expect(UpdateDescriptorParser.parseEntries(text, baseURL: base, requireMD5: true).isEmpty)
    }

    @Test
    func md5DigestMatchesKnownVector() throws {
        #expect(UpdateMD5.hexDigest(of: Data("abc".utf8)) == "900150983cd24fb0d6963f7d28e17f72")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ourin-md5-\(UUID().uuidString)")
        try? Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let fileDigest = try UpdateMD5.hexDigest(ofFile: file)
        #expect(fileDigest == "900150983cd24fb0d6963f7d28e17f72")
        let matching = UpdateMD5Comparison(
            filename: "dic.dic",
            correctMD5: "900150983cd24fb0d6963f7d28e17f72",
            downloadedMD5: "900150983cd24fb0d6963f7d28e17f72"
        )
        let mismatching = UpdateMD5Comparison(
            filename: "dic.dic",
            correctMD5: "00000000000000000000000000000000",
            downloadedMD5: "900150983cd24fb0d6963f7d28e17f72"
        )
        #expect(matching.matches)
        #expect(!mismatching.matches)
    }

    @Test
    func testOnlyDownloadsAndVerifiesWithoutReplacingTarget() async throws {
        let payload = Data("new content".utf8)
        UpdateDownloadURLProtocol.payload = payload
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ourin-testonly-\(UUID().uuidString)", isDirectory: true)
        let target = root.appendingPathComponent("dic.dic")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("old content".utf8).write(to: target)
        defer { try? FileManager.default.removeItem(at: root) }

        let entry = UpdateDescriptorEntry(
            url: URL(string: "https://ourin-update.test/dic.dic")!,
            relativePath: "dic.dic",
            expectedMD5: UpdateMD5.hexDigest(of: payload)
        )
        let result = await withCheckedContinuation { continuation in
            NarInstaller(session: session).downloadAndApply(
                entries: [entry],
                homeURLString: "https://ourin-update.test/",
                targetRoot: root,
                onMD5Compare: nil,
                apply: false,
                completion: { continuation.resume(returning: $0) }
            )
        }

        let filenames: [String]
        switch result {
        case .success(let value):
            filenames = value
        case .failure(let error):
            throw error
        }
        #expect(filenames == ["dic.dic"])
        #expect(try String(contentsOf: target, encoding: .utf8) == "old content")
    }

    @Test
    func remoteDeleteTxtRemovesFilesAfterUpdate() async throws {
        let payload = Data("new content".utf8)
        UpdateDownloadURLProtocol.payload = payload
        UpdateDownloadURLProtocol.deletePayload = Data("charset,UTF-8\nlegacy.txt\nlegacy-dir\\old.txt\\\n".utf8)
        defer { UpdateDownloadURLProtocol.deletePayload = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ourin-delete-update-\(UUID().uuidString)", isDirectory: true)
        let legacyDir = root.appendingPathComponent("legacy-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: root.appendingPathComponent("legacy.txt"))
        try Data("old nested".utf8).write(to: legacyDir.appendingPathComponent("old.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let entry = UpdateDescriptorEntry(
            url: URL(string: "https://ourin-update.test/new.txt")!,
            relativePath: "new.txt",
            expectedMD5: UpdateMD5.hexDigest(of: payload)
        )
        let result = await withCheckedContinuation { continuation in
            NarInstaller(session: session).downloadAndApply(
                entries: [entry],
                homeURLString: "https://ourin-update.test/",
                targetRoot: root,
                onMD5Compare: nil,
                completion: { continuation.resume(returning: $0) }
            )
        }

        switch result {
        case .success(let applied):
            #expect(applied.contains("new.txt"))
            #expect(applied.contains("legacy.txt"))
            #expect(applied.contains("legacy-dir/old.txt"))
        case .failure(let error):
            throw error
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("legacy.txt").path))
        #expect(!FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent("old.txt").path))
        #expect(try String(contentsOf: root.appendingPathComponent("new.txt"), encoding: .utf8) == "new content")
    }

    @Test
    func deleteTxtRemovesLegacyFiles() throws {
        let nar = try makeSampleNar(encoding: .utf8, dirName: "sample_delete_\(UUID().uuidString)", withDeleteInstruction: true)
        defer { try? FileManager.default.removeItem(at: nar.deletingLastPathComponent()) }
        let installer = NarInstaller()
        let target = try installer.install(fromNar: nar)
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("legacy.txt").path))
    }

    // MARK: - 複合 install.txt（付属コンポーネント同時インストール）

    /// type=ghost に balloon/headline/plugin/calendar.skin を同梱した install.txt が構造化パースされること。
    /// UKADOC: https://ssp.shillest.net/ukadoc/manual/descript_install.html (*.directory)
    @Test
    func parseComplexInstallTxtWithAttachedComponents() throws {
        let raw = """
        charset,UTF-8
        type,ghost
        directory,MyGhost
        balloon.directory,MyBalloon
        balloon.source.directory,balloon
        headline.directory,MyHeadline
        plugin.directory,MyPlugin
        calendar.skin.directory,MyCalSkin
        """
        let manifest = try InstallTxtParser.parse(raw)
        #expect(manifest.type == "ghost")
        #expect(manifest.directory == "MyGhost")
        // 後方互換: balloonDirectory / balloonSourceDirectory も維持されること
        #expect(manifest.balloonDirectory == "MyBalloon")
        #expect(manifest.balloonSourceDirectory == "balloon")
        // 構造化リスト: 4 コンポーネント
        #expect(manifest.attachedComponents.count == 4)
        let types = manifest.attachedComponents.map(\.type)
        #expect(types.contains("balloon"))
        #expect(types.contains("headline"))
        #expect(types.contains("plugin"))
        #expect(types.contains("calendar.skin"))
        // balloon には source.directory が反映されていること
        let balloon = manifest.attachedComponents.first { $0.type == "balloon" }
        #expect(balloon?.directory == "MyBalloon")
        #expect(balloon?.sourceDirectory == "balloon")
        #expect(balloon?.kindToken == "balloon")
        // source.directory 未指定のコンポーネントは nil（= directory と同義）
        let headline = manifest.attachedComponents.first { $0.type == "headline" }
        #expect(headline?.directory == "MyHeadline")
        #expect(headline?.sourceDirectory == nil)
        // calendar.skin の kindToken はドットを保持したまま
        let calSkin = manifest.attachedComponents.first { $0.type == "calendar.skin" }
        #expect(calSkin?.kindToken == "calendar.skin")
        #expect(calSkin?.directory == "MyCalSkin")
    }

    /// 同種の付属コンポーネントを複数指定（balloon0, balloon1）した場合のパース。
    /// UKADOC: 「複数の同じ種類のものをインストールしたい時は、\*部分を balloon0,balloon1,...のように」
    @Test
    func parseMultipleBalloonsAttachedComponents() throws {
        let raw = """
        type,ghost
        directory,MyGhost
        balloon0.directory,FirstBalloon
        balloon0.source.directory,src_balloon_0
        balloon1.directory,SecondBalloon
        """
        let manifest = try InstallTxtParser.parse(raw)
        let balloons = manifest.attachedComponents.filter { $0.type == "balloon" }
        #expect(balloons.count == 2)
        let byDir = Dictionary(uniqueKeysWithValues: balloons.map { ($0.directory, $0) })
        #expect(byDir["FirstBalloon"]?.sourceDirectory == "src_balloon_0")
        #expect(byDir["FirstBalloon"]?.kindToken == "balloon0")
        #expect(byDir["SecondBalloon"]?.sourceDirectory == nil)
        #expect(byDir["SecondBalloon"]?.kindToken == "balloon1")
        // balloon0/balloon1 は従来の balloonDirectory（数字なし "balloon" のみ）には反映されない
        #expect(manifest.balloonDirectory == nil)
    }

    @Test(arguments: ["shell", "supplement"], ["本体名", "別名乙", "ゴースト表示名", "fixture-id"])
    func acceptUsesGhostCharacterNameAndInstallAliases(type: String, accept: String) throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("Ourin-NarAccept-\(UUID())", isDirectory: true)
        let previousBase = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previousBase
            try? fm.removeItem(at: base)
        }

        let ghost = base.appendingPathComponent("ghost/fixture-id", isDirectory: true)
        let master = ghost.appendingPathComponent("ghost/master", isDirectory: true)
        try fm.createDirectory(at: master, withIntermediateDirectories: true)
        let descriptor = "charset,Shift_JIS\nname,ゴースト表示名\nsakura.name,本体名\ninstall.accept,別名甲, 別名乙\n"
        let data = try #require(descriptor.data(using: .ourinShiftJIS))
        try data.write(to: master.appendingPathComponent("descript.txt"))
        if accept == "本体名" || accept == "別名乙" {
            // A matching character name or alias takes precedence over a legacy folder match.
            try fm.createDirectory(at: base.appendingPathComponent("ghost/\(accept)"), withIntermediateDirectories: true)
        }

        let manifest = "type,\(type)\nname,fixture\naccept,\(accept)\n"
            + (type == "shell" ? "directory,new-shell\n" : "")
        let archive = try makeComplexNar(installTxt: manifest, attachedDirs: [("contents", "marker.txt", type)])
        defer { try? fm.removeItem(at: archive.deletingLastPathComponent()) }
        let expected = type == "shell" ? ghost.appendingPathComponent("shell/new-shell", isDirectory: true) : ghost
        let result = try NarInstaller().installWithResult(fromNar: archive)
        #expect(result.target.resolvingSymlinksInPath() == expected.resolvingSymlinksInPath())
        let marker = expected.appendingPathComponent("contents/marker.txt")
        #expect(try String(contentsOf: marker, encoding: .utf8) == type)
    }

    @Test(arguments: ["/", "\\"])
    func bundledBalloonSourcesAcceptEitherSeparator(_ separator: String) throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("Ourin-NarAttachments-\(UUID())", isDirectory: true)
        let previousBase = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previousBase
            try? fm.removeItem(at: base)
        }

        let manifest = """
        type,ghost
        name,fixture
        directory,fixture
        balloon.directory,main-balloon
        balloon.source.directory,extra\(separator)main
        balloon0.directory,spare-balloon
        balloon0.source.directory,extra\(separator)spare
        """
        let archive = try makeComplexNar(installTxt: manifest, attachedDirs: [
            ("extra/main", "descript.txt", "name,main"),
            ("balloon/extra/main", "descript.txt", "name,legacy fallback"),
            ("extra/spare", "descript.txt", "name,spare"),
        ])
        defer { try? fm.removeItem(at: archive.deletingLastPathComponent()) }

        _ = try NarInstaller().installWithResult(fromNar: archive)
        let main = base.appendingPathComponent("balloon/main-balloon/descript.txt")
        let spare = base.appendingPathComponent("balloon/spare-balloon/descript.txt")
        #expect(try String(contentsOf: main, encoding: .utf8) == "name,main")
        #expect(try String(contentsOf: spare, encoding: .utf8) == "name,spare")
    }

    /// `*.refresh` / `*.refreshundeletemask` のパース。
    @Test
    func parseAttachedComponentRefreshAndMask() throws {
        let raw = """
        type,ghost
        directory,MyGhost
        headline.directory,MyHeadline
        headline.refresh,1
        headline.refreshundeletemask,savedata:*.sav:userconfig.txt
        """
        let manifest = try InstallTxtParser.parse(raw)
        #expect(manifest.attachedComponents.count == 1)
        let headline = manifest.attachedComponents.first
        #expect(headline?.type == "headline")
        #expect(headline?.refresh == true)
        #expect(headline?.refreshUndeleteMask == ["savedata", "*.sav", "userconfig.txt"])
    }

    /// type=ghost に同梱された headline と plugin が、所定位置（headline/<name>, plugin/<name>）へ展開されること。
    @Test
    func installNarWithAttachedHeadlineAndPlugin() throws {
        let uid = UUID().uuidString
        let ghostName = "ghost_\(uid)"
        let headlineName = "headline_\(uid)"
        let pluginName = "plugin_\(uid)"
        let installTxt = """
        charset,UTF-8
        type,ghost
        directory,\(ghostName)
        headline.directory,\(headlineName)
        plugin.directory,\(pluginName)
        """
        let nar = try makeComplexNar(
            installTxt: installTxt,
            attachedDirs: [
                (headlineName, "descript.txt", "type,headline"),
                (pluginName, "descript.txt", "type,plugin"),
            ]
        )
        defer { try? FileManager.default.removeItem(at: nar.deletingLastPathComponent()) }

        // NAR の中身を検証: zip がディレクトリを正しく含めたか（NAR 作成問題の切り分け）
        let verifyDir = FileManager.default.temporaryDirectory.appendingPathComponent("verify_\(uid)", isDirectory: true)
        try FileManager.default.createDirectory(at: verifyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: verifyDir) }
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", nar.path, verifyDir.path]
        try ditto.run()
        ditto.waitUntilExit()
        let headlineVerify = verifyDir.appendingPathComponent(headlineName).appendingPathComponent("descript.txt")
        let pluginVerify = verifyDir.appendingPathComponent(pluginName).appendingPathComponent("descript.txt")
        #expect(FileManager.default.fileExists(atPath: headlineVerify.path), "NAR should contain \(headlineName)/descript.txt")
        #expect(FileManager.default.fileExists(atPath: pluginVerify.path), "NAR should contain \(pluginName)/descript.txt")

        let installer = NarInstaller()
        let target = try installer.install(fromNar: nar)
        #expect(FileManager.default.fileExists(atPath: target.path))

        let base = try OurinPaths.baseDirectory()
        let headlineFile = base.appendingPathComponent("headline/\(headlineName)/descript.txt")
        let pluginFile = base.appendingPathComponent("plugin/\(pluginName)/descript.txt")
        #expect(FileManager.default.fileExists(atPath: headlineFile.path), "headline should be installed under headline/")
        #expect(FileManager.default.fileExists(atPath: pluginFile.path), "plugin should be installed under plugin/")
    }

    /// type=ghost に同梱された calendar.skin が calendar/skin/<name> へ展開されること。
    /// ドット区切りの kindToken（calendar.skin）が OurinPaths.installTarget の calendar/skin へ正規化されることの確認。
    @Test
    func installNarWithAttachedCalendarSkin() throws {
        let uid = UUID().uuidString
        let ghostName = "ghost_\(uid)"
        let skinName = "calskin_\(uid)"
        let installTxt = """
        charset,UTF-8
        type,ghost
        directory,\(ghostName)
        calendar.skin.directory,\(skinName)
        """
        let nar = try makeComplexNar(
            installTxt: installTxt,
            attachedDirs: [
                (skinName, "descript.txt", "type,calendar.skin"),
            ]
        )
        defer { try? FileManager.default.removeItem(at: nar.deletingLastPathComponent()) }

        let installer = NarInstaller()
        _ = try installer.install(fromNar: nar)

        let base = try OurinPaths.baseDirectory()
        let skinFile = base.appendingPathComponent("calendar/skin/\(skinName)/descript.txt")
        #expect(FileManager.default.fileExists(atPath: skinFile.path), "calendar skin should be installed under calendar/skin/")
    }

    /// LZMA（zip の圧縮方式 14）の項目を含む NAR。ditto では展開できない（#169）。
    /// install.txt と descript.txt が LZMA、readme.txt が無圧縮。Python の zipfile（ZIP_LZMA）で作成。
    private static let lzmaNarBase64 = "UEsDBD8AAgAOAAAAWF2gJtEMVwAAAEwAAAALAAAAaW5zdGFsbC50eHQJBAUAXQAAgAAAMZoISEYy70HkIKGTlyXRxc9TW+fwCLGaFX05u7Uh5Zg81/1t/pDU89DTsiTkZZZxiDFiacGdOpynOtqla63phTDYfvsVyBf//6Q+oABQSwMEPwACAA4AAABYXWuSdP5KAAAAOQAAABkAAABnaG9zdC9tYXN0ZXIvZGVzY3JpcHQudHh0CQQFAF0AAIAAADGaCEhGMu9B5CChk5cl0cXPJfLaafHvtC+7V8DUaw659oFH+YCuJAqrR748Tgg49Um4BaYnY3X2rvfw/9z0AABQSwMEFAAAAAAAAABYXTZ7CCYOAAAADgAAAAoAAAByZWFkbWUudHh0c3RvcmVkIGVudHJ5DQpQSwECPwM/AAIADgAAAFhdoCbRDFcAAABMAAAACwAAAAAAAAAAAAAAgAEAAAAAaW5zdGFsbC50eHRQSwECPwM/AAIADgAAAFhda5J0/koAAAA5AAAAGQAAAAAAAAAAAAAAgAGAAAAAZ2hvc3QvbWFzdGVyL2Rlc2NyaXB0LnR4dFBLAQIUAxQAAAAAAAAAWF02ewgmDgAAAA4AAAAKAAAAAAAAAAAAAACAAQEBAAByZWFkbWUudHh0UEsFBgAAAAADAAMAuAAAADcBAAAAAA=="

    /// `../ourin_lzma_escape.txt` と `ok.txt` を LZMA で入れた zip。
    private static let lzmaTraversalZipBase64 = "UEsDBD8AAgAOAAAAWF2DFtyMFAAAAAEAAAAYAAAALi4vb3VyaW5fbHptYV9lc2NhcGUudHh0CQQFAF0AAIAAADxB+////+AAAABQSwMEPwACAA4AAABYXa930mIUAAAAAQAAAAYAAABvay50eHQJBAUAXQAAgAAAPUH7////4AAAAFBLAQI/Az8AAgAOAAAAWF2DFtyMFAAAAAEAAAAYAAAAAAAAAAAAAACAAQAAAAAuLi9vdXJpbl9sem1hX2VzY2FwZS50eHRQSwECPwM/AAIADgAAAFhdr3fSYhQAAAABAAAABgAAAAAAAAAAAAAAgAFKAAAAb2sudHh0UEsFBgAAAAACAAIAegAAAIIAAAAAAA=="

    @Test
    func installLzmaCompressedNar() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let nar = dir.appendingPathComponent("lzma.nar")
        try #require(Data(base64Encoded: Self.lzmaNarBase64)).write(to: nar)

        let target = try NarInstaller().install(fromNar: nar)
        defer { try? fm.removeItem(at: target) }
        let descript = try String(contentsOf: target.appendingPathComponent("ghost/master/descript.txt"), encoding: .utf8)
        #expect(descript.contains("sakura.name,さくら"))
        let readme = try String(contentsOf: target.appendingPathComponent("readme.txt"), encoding: .utf8)
        #expect(readme == "stored entry\r\n")
    }

    @Test
    func lzmaZipWithParentDirectoryEntryIsRejected() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let extract = dir.appendingPathComponent("inner/extract", isDirectory: true)
        try fm.createDirectory(at: extract, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let zip = dir.appendingPathComponent("traversal.zip")
        try #require(Data(base64Encoded: Self.lzmaTraversalZipBase64)).write(to: zip)

        #expect(throws: NarInstaller.Error.self) { try ZipUtil.extractZip(zip, to: extract) }
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("inner/ourin_lzma_escape.txt").path))
    }

    /// フォルダごと圧縮した NAR（Taromati2.nar と同じ形: `名前/install.txt` と隠しフォルダ `.nar_icon/`）。
    /// 直下のフォルダの中を NAR のルートとして扱い、同梱バルーンも入れる（#183）。
    @Test
    func installNarWrappedInASingleFolder() throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let ghostName = "wrapped_\(UUID().uuidString.prefix(8))"
        let balloonName = "wrappedballoon_\(UUID().uuidString.prefix(8))"
        let top = work.appendingPathComponent(ghostName, isDirectory: true)
        try fm.createDirectory(at: top.appendingPathComponent("ghost/master"), withIntermediateDirectories: true)
        try fm.createDirectory(at: top.appendingPathComponent(balloonName), withIntermediateDirectories: true)
        try fm.createDirectory(at: work.appendingPathComponent(".nar_icon"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        try "charset,UTF-8\r\ntype,ghost\r\nname,Wrapped\r\ndirectory,\(ghostName)\r\nballoon.directory,\(balloonName)\r\n"
            .write(to: top.appendingPathComponent("install.txt"), atomically: true, encoding: .utf8)
        try "charset,UTF-8\r\nname,Wrapped\r\n".write(to: top.appendingPathComponent("ghost/master/descript.txt"), atomically: true, encoding: .utf8)
        try "charset,UTF-8\r\ntype,balloon\r\nname,\(balloonName)\r\ndirectory,\(balloonName)\r\n"
            .write(to: top.appendingPathComponent("\(balloonName)/install.txt"), atomically: true, encoding: .utf8)
        try "charset,UTF-8\r\nname,\(balloonName)\r\n".write(to: top.appendingPathComponent("\(balloonName)/descript.txt"), atomically: true, encoding: .utf8)
        try Data([0]).write(to: work.appendingPathComponent(".nar_icon/common.ico"))

        let nar = work.appendingPathComponent("wrapped.nar")
        let zip = Process()
        zip.currentDirectoryURL = work
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-r", nar.path, ghostName, ".nar_icon"]
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)

        let installer = NarInstaller()
        #expect(try installer.inspectManifest(fromNar: nar).directory == ghostName)
        let result = try installer.installWithResult(fromNar: nar)
        defer { try? fm.removeItem(at: result.target) }
        #expect(result.target.lastPathComponent == ghostName)
        #expect(fm.fileExists(atPath: result.target.appendingPathComponent("ghost/master/descript.txt").path))
        // フォルダの 1 段上（ghost/<名前>/<名前>/…）に入れてしまわない。
        #expect(!fm.fileExists(atPath: result.target.appendingPathComponent(ghostName).path))
        let balloon = try OurinPaths.baseDirectory().appendingPathComponent("balloon/\(balloonName)")
        defer { try? fm.removeItem(at: balloon) }
        #expect(fm.fileExists(atPath: balloon.appendingPathComponent("descript.txt").path))
    }

    /// 直下にフォルダが 2 つ以上あるもの、フォルダの中にも install.txt が無いものは従来どおり失敗する。
    @Test
    func packageRootIsOnlyUnwrappedForASingleFolderWithInstallTxt() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        #expect(ZipUtil.packageRoot(in: root) == root)
        try "type,ghost".write(to: root.appendingPathComponent("a/install.txt"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: root.appendingPathComponent(".nar_icon"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("__MACOSX"), withIntermediateDirectories: true)
        #expect(ZipUtil.packageRoot(in: root).lastPathComponent == "a")
        try fm.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        #expect(ZipUtil.packageRoot(in: root) == root)
    }

    private func makeSampleNar(encoding: String.Encoding, dirName: String, withDeleteInstruction: Bool = false) throws -> URL {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let installText = "type,ghost\ndirectory,\(dirName)"
        let installURL = base.appendingPathComponent("install.txt")
        try installText.data(using: encoding)!.write(to: installURL)
        let readmeURL = base.appendingPathComponent("README.txt")
        try "sample".data(using: encoding)!.write(to: readmeURL)
        if withDeleteInstruction {
            let legacyURL = base.appendingPathComponent("legacy.txt")
            try "legacy".data(using: encoding)!.write(to: legacyURL)
            let deleteURL = base.appendingPathComponent("delete.txt")
            try "legacy.txt".data(using: encoding)!.write(to: deleteURL)
        }
        let nar = base.appendingPathComponent("sample.nar")
        let proc = Process()
        proc.currentDirectoryURL = base
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        var files = ["install.txt", "README.txt"]
        if withDeleteInstruction {
            files.append(contentsOf: ["legacy.txt", "delete.txt"])
        }
        proc.arguments = ["-q", nar.path] + files
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw NSError(domain: "zip", code: Int(proc.terminationStatus), userInfo: nil) }
        return nar
    }

    /// カスタム install.txt と同梱ディレクトリを含む NAR を作成する。
    /// attachedDirs: (アーカイブ内のディレクトリ名, その配下に置くファイル名, ファイル内容)
    /// 同梱ディレクトリはアーカイブルート直下に置かれる（UKADOC manual_install.html の標準構成）。
    private func makeComplexNar(
        installTxt: String,
        encoding: String.Encoding = .utf8,
        attachedDirs: [(archiveDir: String, fileName: String, content: String)] = [],
        wrapper: String? = nil
    ) throws -> URL {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let source = wrapper.map { base.appendingPathComponent($0, isDirectory: true) } ?? base
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let installURL = source.appendingPathComponent("install.txt")
        try installTxt.data(using: encoding)!.write(to: installURL)
        var entries: [String] = ["install.txt"]
        for ad in attachedDirs {
            let dirURL = source.appendingPathComponent(ad.archiveDir, isDirectory: true)
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let fileURL = dirURL.appendingPathComponent(ad.fileName)
            try ad.content.data(using: encoding)!.write(to: fileURL)
            entries.append(ad.archiveDir)
        }
        let nar = base.appendingPathComponent("sample.nar")
        let proc = Process()
        proc.currentDirectoryURL = base
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        // ディレクトリを再帰的に含めるため -r を指定。
        proc.arguments = ["-rq", nar.path] + (wrapper.map { [$0] } ?? entries)
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw NSError(domain: "zip", code: Int(proc.terminationStatus), userInfo: nil) }
        return nar
    }
}
