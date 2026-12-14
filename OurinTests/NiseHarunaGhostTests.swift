// OurinTests/NiseHarunaGhostTests.swift
import Foundation
import Testing
@testable import Ourin

/// 偽春菜期の配布物をゴーストとして取り込み、起動するまで。
/// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §6、§9
@Suite(.serialized, .eventBridgeIsolated)
struct NiseHarunaGhostTests {
    // MARK: - 補助

    private func sjis(_ text: String) -> Data {
        text.data(using: NiseHarunaText.encoding)!
    }

    /// 暗号化した台本・画像と平文の当たり判定を置いた、配布物の形のフォルダを作る。
    /// `shiori.dll` は中身のない作り物なので、文生成は使えない。
    private func makeDistribution(in parent: URL) throws -> URL {
        let root = parent.appendingPathComponent("source", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        func write(_ name: String, _ plain: Data, encrypted: Bool) throws {
            let bytes = encrypted ? NiseHarunaCipher.transform(plain, kind: .data) : plain
            try bytes.write(to: data.appendingPathComponent(name))
        }
        let script = [
            "[SAKURA]",
            "#bootup morning", "\\h\\s0朝の起動。", "",
            "#bootup etc", "\\h\\s0起動。\\e", "",
            "#bootup night", "\\h夜。", "",
            "#firstboot", "\\hはじめまして。", "",
            "#bootup biorhythm check", "%by年%bm月%bd日", "",
            "#o'clock", "%h時。", "",
            "#date", "%o/%d", "",
            "#terminate plus", "\\-", "",
            "#mainmenu header", "何？\\n", "",
            "#mainmenu", "\\q0[#headattack copy][A]  \\q1[][閉じる]  \\z", "",
            "#timeout alternate", "\\h時間切れ。", "",
            "#extimemessage header", "\\hふう。", "",
            "#extimemessage verylong", "長い。", "",
            "#terminate night", "\\h\\s0夜の終了。", "",
            "#timemessage 12", "\\h\\s0正午。", "",
            "#timemessage 13", "100%%m%", "",
            "#headattack", "\\h\\s1なでられた。%ms", "",
            "#headattack copy", "\\h\\s0そう。", "",
            "#faceattack", "\\h\\s2顔。", "",
            "#bustattackhalf", "\\h\\s3途中。", "",
            "#bustattack", "\\h\\s4最後。", "",
        ].joined(separator: "\r\n") + "\r\n"
        try write("news.dat", sjis("[SAKURA]\r\n\\h一つ目。\\e\r\n\r\n\\h二つ目。\\e\r\n"), encrypted: true)
        try write("timing.dat", sjis("[SAKURA]\r\n2001,1,5,12,7,\\h予定。\\e\r\n2001,1,5,12,8,\\h予定。\\e\r\n"), encrypted: true)
        try write("shiori.dll", Data("MZ".utf8), encrypted: false)
        try write("script.dat", sjis(script), encrypted: true)
        let png = parent.appendingPathComponent("plain.png")
        try TestGhostFixture.writeSolidPNG(to: png, width: 32, height: 40)
        try write("surface0.dap", try Data(contentsOf: png), encrypted: true)
        try write("surface10.dap", try Data(contentsOf: png), encrypted: true)
        try write("surface0s.dat", sjis("4,2,20,10\r\n0,0,0,0\r\n6,20,26,38\r\n"), encrypted: false)
        // バルーンは phase 37.52 の形（平文の PNG と当時の書式の設定）。
        let skin = root.appendingPathComponent("balloon/classic", isDirectory: true)
        try FileManager.default.createDirectory(at: skin, withIntermediateDirectories: true)
        for name in ["balloons0.png", "balloonk0.png", "arrow0.png"] {
            try FileManager.default.copyItem(at: png, to: skin.appendingPathComponent(name))
        }
        try sjis("name,クラシック\r\nfontcolor.r,10\r\nfontcolor.g,20\r\nfontcolor.b,30\r\n")
            .write(to: skin.appendingPathComponent("descript.txt"))
        return root
    }

    private func installed() throws -> (base: URL, ghost: URL, source: URL) {
        let base = try TestGhostFixture.makeRoot("ourin-niseharuna")
        let source = try makeDistribution(in: base)
        let ghosts = base.appendingPathComponent("ghost", isDirectory: true)
        try FileManager.default.createDirectory(at: ghosts, withIntermediateDirectories: true)
        let ghost = try NiseHarunaGhostInstaller.install(from: source, intoGhostsDirectory: ghosts)
        return (base, ghost, source)
    }

    private func loadedRuntime(_ ghost: URL, hour: Int = 12, minute: Int = 7) throws -> NiseHarunaShioriRuntime {
        let context = ShioriRuntimeLoadContext(
            ghostURL: ghost, ghostRoot: ghost.appendingPathComponent("ghost/master"),
            moduleName: NiseHarunaGhostInstaller.moduleName)
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context) as? NiseHarunaShioriRuntime)
        #expect(runtime.load(context: context))
        var components = DateComponents()
        components.year = 2001; components.month = 1; components.day = 5; components.hour = hour
        components.minute = minute
        let date = try #require(Calendar.current.date(from: components))
        runtime.now = { date }
        runtime.chance = { _ in 0 }
        runtime.unit = { 0 }
        return runtime
    }

    private func get(_ runtime: NiseHarunaShioriRuntime, _ id: String, _ refs: [String] = []) -> String? {
        runtime.request(method: "GET", id: id, refs: refs, timeout: 1)?.value
    }

    // MARK: - 取り込み

    @Test func installWritesStandardLayoutAndKeepsTheSourceUntouched() throws {
        let (base, ghost, source) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        let before = try FileManager.default.subpathsOfDirectory(atPath: source.path).sorted()

        let descript = try String(contentsOf: ghost.appendingPathComponent("ghost/master/descript.txt"), encoding: .utf8)
        #expect(descript.contains("name,偽春菜\r\n"))
        #expect(descript.contains("sakura.name,さくら\r\n"))
        #expect(descript.contains("kero.name,うにゅう\r\n"))
        #expect(descript.contains("shiori,niseharuna.dll\r\n"))
        let config = try #require(GhostConfiguration.load(from: ghost.appendingPathComponent("ghost/master")))
        #expect(config.name == "偽春菜")

        // 画像は復号しただけの PNG。
        let shell = ghost.appendingPathComponent("shell/master")
        let png = try Data(contentsOf: shell.appendingPathComponent("surface0.png"))
        #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(FileManager.default.fileExists(atPath: shell.appendingPathComponent("surface10.png").path))

        // 当たり判定は左上を 1 画素詰める（元は 4 辺とも境界を含まない）。大きさ 0 の部位は書かない。
        let surfaces = try String(contentsOf: shell.appendingPathComponent("surfaces.txt"), encoding: .utf8)
        #expect(surfaces.contains("surface0\r\n{\r\ncollision0,5,3,20,10,Head\r\ncollision1,7,21,26,38,Bust\r\n}"))
        #expect(!surfaces.contains("Face"))
        #expect(!surfaces.contains("surface10"))

        // バルーンの位置は元の式（本体：上端＋70、左置きは左端＋20−320。相方：下端−96−20、左端−10−320）を
        // シェルの設定に直したもの。試験用の絵は幅 32、相方の高さ 40。
        let shellDescript = try String(contentsOf: shell.appendingPathComponent("descript.txt"), encoding: .utf8)
        for line in ["sakura.balloon.offsetxl,-268", "sakura.balloon.offsetxr,20", "sakura.balloon.offsety,70",
                     "kero.balloon.offsetxl,-298", "kero.balloon.offsetxr,-10", "kero.balloon.offsety,-76"] {
            #expect(shellDescript.contains(line + "\r\n"), "missing \(line)")
        }

        // バルーンは今の名前と書式で置く。
        let balloon = ghost.appendingPathComponent("balloon")
        for name in ["balloons0.png", "balloonk0.png", "arrow0.png"] {
            #expect(FileManager.default.fileExists(atPath: balloon.appendingPathComponent(name).path))
        }
        let balloonConfig = try #require(BalloonConfig.load(from: balloon.appendingPathComponent("descript.txt").path))
        #expect(balloonConfig.name == "偽春菜")
        let balloonText = try String(contentsOf: balloon.appendingPathComponent("descript.txt"), encoding: .utf8)
        #expect(balloonText.contains("font.color.r,10\r\nfont.color.g,20\r\nfont.color.b,30\r\n"))

        // 元のフォルダは変わらず、写しは暗号化されたまま。
        #expect(try FileManager.default.subpathsOfDirectory(atPath: source.path).sorted() == before)
        let copy = try #require(NiseHarunaGhostInstaller.distributionRoot(inGhost: ghost))
        #expect(try Data(contentsOf: copy.appendingPathComponent("data/script.dat"))
            == Data(contentsOf: source.appendingPathComponent("data/script.dat")))
    }

    @Test func installRefusesToOverwriteAndRejectsOtherFolders() throws {
        let (base, ghost, source) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(throws: NiseHarunaGhostInstaller.InstallError.alreadyInstalled(ghost)) {
            try NiseHarunaGhostInstaller.install(from: source, intoGhostsDirectory: ghost.deletingLastPathComponent())
        }
        #expect(throws: NiseHarunaGhostInstaller.InstallError.notDistribution) {
            try NiseHarunaGhostInstaller.install(from: base, intoGhostsDirectory: ghost.deletingLastPathComponent(),
                                                 directoryName: "other")
        }
        // 失敗した取り込みは半端なフォルダを残さない。
        let names = try FileManager.default.contentsOfDirectory(atPath: ghost.deletingLastPathComponent().path)
        #expect(names == ["niseharuna"])
    }

    // MARK: - 実行系

    @Test func factorySelectsTheRuntimeOnlyForImportedGhosts() throws {
        let (base, ghost, _) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        let runtime = try loadedRuntime(ghost)
        #expect(runtime.kind == .niseHaruna)
        #expect(runtime.isLoaded)
        #expect(!runtime.canGenerateSentences)

        // 目印の名前だけでは選ばない。
        let plain = try TestGhostFixture.makeRoot("ourin-niseharuna-plain")
        defer { try? FileManager.default.removeItem(at: plain) }
        let other = ShioriRuntimeFactory.makeRuntime(context: ShioriRuntimeLoadContext(
            ghostURL: plain, ghostRoot: plain.appendingPathComponent("ghost/master"),
            moduleName: NiseHarunaGhostInstaller.moduleName))
        #expect(!(other is NiseHarunaShioriRuntime))

        runtime.unload()
        #expect(!runtime.isLoaded)
        #expect(runtime.request(method: "GET", id: "OnBoot", refs: [], timeout: 1) == nil)
    }

    /// 元の本体は日時の数値の前に、桁数が奇数なら半角空白を足す。
    /// 足さないと「%」の直後の「%m」が 0 分のとき「%0」（姓）になり、次の置換に巻き込まれる。
    @Test func paddedNumbersDoNotFormAnotherMetaToken() throws {
        let (base, ghost, _) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        let runtime = try loadedRuntime(ghost, hour: 13, minute: 0)
        runtime.userFamilyName = "姓"
        #expect(get(runtime, "OnHourTimeSignal") == "\\0100%0%\\e")
    }

    @Test func bootAndCloseScriptsFollowTheHour() throws {
        let (base, ghost, _) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        let partner = "\\1\\s[10]\\0"
        // 起動：相方を出し、時刻の一言と空行の後に時間帯の台本。\e がなければ補う。
        #expect(get(try loadedRuntime(ghost, hour: 8), "OnBoot") == partner + "\\08時。\\n\\n\\0\\s[0]朝の起動。\\e")
        #expect(get(try loadedRuntime(ghost, hour: 12), "OnBoot") == partner + "\\012時。\\n\\n\\0\\s[0]起動。\\e")
        // 夜中と早朝は前置きなし。
        #expect(get(try loadedRuntime(ghost, hour: 2), "OnBoot") == partner + "\\0\\0夜。\\e")
        // 乱数が上端のときはバイオリズムの台本で、前置きは日付。生年月日は起動ごとの乱数。
        let biorhythm = try loadedRuntime(ghost, hour: 2)
        biorhythm.unit = { 1 }
        let check = try #require(get(biorhythm, "OnBoot"))
        #expect(check.hasPrefix(partner + "\\01/5\\n\\n19") && check.hasSuffix("日\\e"))

        // 終了：時間帯の台本の後ろに必ず #terminate plus が続く。
        #expect(get(try loadedRuntime(ghost, hour: 2), "OnClose") == "\\0\\0\\s[0]夜の終了。\\-\\e")
        let noon = try loadedRuntime(ghost, hour: 12)
        #expect(get(noon, "OnHourTimeSignal") == "\\0\\0\\s[0]正午。\\e")
        // 台本にないキーと、知らないイベントは 204。
        #expect(noon.request(method: "GET", id: "OnClose", refs: [], timeout: 1)?.status == 204)
        #expect(noon.request(method: "GET", id: "OnSurfaceChange", refs: [], timeout: 1)?.status == 204)
        // 通知には応えない。
        #expect(noon.request(method: "NOTIFY", id: "OnBoot", refs: [], timeout: 1)?.status == 204)
        // 文生成が使えないときは、ランダムトークも会話も黙る。
        #expect(get(try loadedRuntime(ghost, minute: 9), "OnMinuteChange", ["0", "0", "0", "1"]) == nil)
        #expect(get(noon, "OnCommunicate", ["user", "こんにちは"]) == nil)
    }

    @Test func firstBootScheduleNewsAndGive() throws {
        let (base, ghost, _) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        let talk = ["0", "0", "0", "1"]

        // 初回起動：相方を出し、#firstboot を話す。
        let runtime = try loadedRuntime(ghost)
        #expect(get(runtime, "OnFirstBoot") == "\\1\\s[10]\\0\\0\\t\\c\\0はじめまして。\\e")

        // 予定：年月日時分が今と一致した行を実行する。同じ台本の行は、読み直した後も実行しない。
        #expect(get(runtime, "OnMinuteChange", talk) == "\\0\\v\\0予定。\\e")
        #expect(get(runtime, "OnMinuteChange", talk) == nil)
        #expect(get(try loadedRuntime(ghost, minute: 8), "OnMinuteChange", talk) == nil)

        // ニュース：15・30・45 分に、1 行ずつ順番に 1 回だけ読む。空行は飛ばす。
        let quarter = try loadedRuntime(ghost, minute: 15)
        #expect(get(quarter, "OnMinuteChange", talk) == "\\0\\t\\c\\v\\0一つ目。\\e")
        #expect(get(try loadedRuntime(ghost, minute: 30), "OnMinuteChange", talk) == "\\0\\t\\c\\v\\0二つ目。\\e")
        #expect(get(try loadedRuntime(ghost, minute: 45), "OnMinuteChange", talk) == nil)
        // 正時は対象外。
        #expect(get(try loadedRuntime(ghost, minute: 0), "OnMinuteChange", talk) == nil)

        // 状態は配布物の写しではなく、ゴーストの profile に残る。
        let state = ghost.appendingPathComponent("ghost/master/profile/niseharuna.json")
        #expect(try String(contentsOf: state, encoding: .utf8).contains("\"newsCounter\":3"))

        // SSTP GIVE の文書には何も返さない（話題の語を拾うだけ）。
        let give = runtime.request(method: "GET", id: "OnChoiceSelect", headers: ["Document": "何かの文"],
                                   refs: ["#headattack copy"], timeout: 1)
        #expect(give?.status == 204)
    }

    @Test func elapsedTimeMessageComesWhenTheUptimeHourChanges() throws {
        let (base, ghost, _) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        let runtime = try loadedRuntime(ghost, minute: 9)
        runtime.uptime = { 1000 * 3600 }
        // 話してよい状態でなければ何もしない（機会は持ち越す）。
        #expect(get(runtime, "OnMinuteChange", ["0", "0", "0", "0"]) == nil)
        #expect(get(runtime, "OnMinuteChange", ["0", "0", "0", "1"]) == "\\0\\0ふう。長い。\\e")
        #expect(get(runtime, "OnMinuteChange", ["0", "0", "0", "1"]) == nil)
        #expect(get(runtime, "OnChoiceTimeout") == "\\0\\0時間切れ。\\e")
    }

    @Test(arguments: [
        (hour: 0, band: "night"), (3, "night"), (4, "early morning"), (6, "early morning"),
        (7, "morning"), (9, "morning"), (10, "etc"), (19, "etc"), (20, "early night"), (23, "early night"),
    ])
    func timeBands(_ sample: (hour: Int, band: String)) {
        #expect(NiseHarunaShioriRuntime.timeBand(hour: sample.hour) == sample.band)
    }

    @Test func legacyTagsAreRewrittenForTheCurrentEngine() {
        var environment = NiseHarunaShioriRuntime.TranslationEnvironment()
        environment.surfaces = [0, 4, 7, 10]
        environment.script = { $0 == "#next" ? "\\s4次。\\e" : nil }
        environment.talk = { "\\0話。\\e" }
        func translate(_ script: String) -> String {
            NiseHarunaShioriRuntime.translate(script, environment: environment)
        }
        // 必ず本体側から始まり、\e がなければ補う。タグの外の半角空白は無視し、\ が空白 1 つ。
        #expect(translate("a b\\ c") == "\\0ab c\\e")
        // \sN は 1 桁。相方の番は相方のサーフェス N+10 で、画像がなければ 10。本体は画像がなければ 0。
        #expect(translate("\\s7あ\\u\\s4い\\h\\s1う\\s10") == "\\0\\s[7]あ\\1\\s[10]い\\0\\s[0]う\\s[0]0\\e")
        environment.surfaces.insert(14)
        #expect(translate("\\u\\s4") == "\\0\\1\\s[14]\\e")
        // 選択肢は \z で本体側に 1 行ずつ並ぶ。題のカンマは引用符で守る。空の ID は閉じるだけの目印になる。
        #expect(translate("どう？\\n\\n  \\q0[#a b][はい]  \\q1[][a,b]  \\z\\e")
            == "\\0どう？\\n\\n\\q[はい,#a b]\\n\\q[\"a,b\",niseharuna:close]\\n\\e")
        #expect(translate("\\u\\q0[#k][題]\\z") == "\\0\\1\\0\\q[題,#k]\\n\\1\\e")
        // \j[キー] と \a は残りを捨てて別の台本に置き換える。URL はブラウザーで開いて続ける。
        #expect(translate("前\\j[#next]後") == "\\0前\\1\\c\\0\\c\\0\\s[4]次。\\e")
        #expect(translate("前\\j[#none]後") == "\\0前\\e")
        #expect(translate("前\\a後") == "\\0前\\1\\c\\0\\c\\0話。\\e")
        #expect(translate("\\j[http://example.com/a]後") == "\\0\\![open,browser,http://example.com/a]後\\e")
        // \x の続きは、両方のバルーンを消して本体側から。
        #expect(translate("\\uあ\\x\\s4い") == "\\0\\1あ\\x\\1\\c\\0\\c\\s[4]い\\e")
        // 当時だけの機能のタグは捨てる（今の \0・\1 とは意味が違う）。知らないタグは文字として出る。
        #expect(translate("\\0\\1\\2\\l\\8[a.wav]\\9[xmas]\\3[x]あ\\4\\\\") == "\\0あ\\\\4\\\\\\e")
        #expect(translate("\\t\\*\\w8\\w0\\c\\n\\v\\-") == "\\0\\t\\*\\w8\\c\\n\\v\\-\\e")
        // \e の後ろは読まない。
        #expect(translate("あ\\eい") == "\\0あ\\e")
        let engine = SakuraScriptEngine()
        #expect(engine.parse(script: translate("\\q0[#a b][はい]\\z")) == engine.parse(script: "\\0\\q[はい,#a b]\\n\\e"))
    }

    @Test func strokesAndClicksUseTheRegionNames() throws {
        let (base, ghost, _) = try installed()
        defer { try? FileManager.default.removeItem(at: base) }
        let runtime = try loadedRuntime(ghost)
        func move(_ region: String) -> String? { get(runtime, "OnMouseMove", ["0", "0", "0", "0", region, "0"]) }

        // 頭は 0x30 回目の移動で反応し、数え直す。文生成がないので %ms は空になる。
        // 画像のないサーフェス（1、3、4）は本体の 0 になる。
        for _ in 0..<0x2F { #expect(move("Head") == nil) }
        #expect(move("Head") == "\\0\\0\\s[0]なでられた。\\e")
        #expect(move("Head") == nil)

        // 矩形を外れても数は戻らない。
        for _ in 0..<0x2E { _ = move("Head") }
        #expect(move("") == nil)
        #expect(move("Head") == "\\0\\0\\s[0]なでられた。\\e")

        // 胸は 0x30 回目と、0x80 回を超えたとき。
        for _ in 0..<0x2F { #expect(move("Bust") == nil) }
        #expect(move("Bust") == "\\0\\0\\s[0]途中。\\e")
        for _ in 0..<0x50 { #expect(move("Bust") == nil) }
        #expect(move("Bust") == "\\0\\0\\s[0]最後。\\e")
        // 胸の数は毎秒 2 ずつ減る（通知でも減る）。
        for _ in 0..<0x2F { _ = move("Bust") }
        _ = runtime.request(method: "NOTIFY", id: "OnSecondChange", refs: [], timeout: 1)
        #expect(move("Bust") == nil)
        #expect(move("Bust") == nil)
        #expect(move("Bust") == "\\0\\0\\s[0]途中。\\e")

        // 選択肢の ID は台本のキー。空の ID は閉じるだけ、URL はブラウザーで開く。
        #expect(get(runtime, "OnChoiceSelect", ["#headattack copy"]) == "\\0\\0\\s[0]そう。\\e")
        #expect(get(runtime, "OnChoiceSelect", ["#no such key"]) == nil)
        #expect(get(runtime, "OnChoiceSelect", [NiseHarunaShioriRuntime.closeChoiceID]) == "\\0\\b[-1]\\1\\b[-1]\\e")
        #expect(get(runtime, "OnChoiceSelect", ["http://example.com/"]) == "\\![open,browser,http://example.com/]\\e")

        // 本体を左ボタンでダブルクリック：顔の上なら反応、それ以外はメニュー。
        #expect(get(runtime, "OnMouseDoubleClick", ["0", "0", "0", "0", "Face", "0"]) == "\\0\\0\\s[0]顔。\\e")
        #expect(get(runtime, "OnMouseDoubleClick", ["0", "0", "0", "0", "", "0"])
            == "\\0何？\\n\\q[A,#headattack copy]\\n\\q[閉じる,niseharuna:close]\\n\\e")
        #expect(get(runtime, "OnMouseDoubleClick", ["0", "0", "0", "0", "", "1"]) == nil)
        #expect(get(runtime, "OnMouseDoubleClick", ["0", "0", "0", "1", "", "0"]) == nil)
        #expect(get(runtime, "OnMouseClick", ["0", "0", "0", "0", "Face", "0"]) == nil)
    }

    // MARK: - 起動

    @MainActor
    @Test func importedGhostBootsThroughGhostManager() async throws {
        let (base, ghost, _) = try installed()
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        let manager = GhostManager(ghostURL: ghost)
        defer { manager.shutdown() }
        var result: GhostBootResult?
        manager.start(bootRequest: nil) { _, bootResult in result = bootResult }
        let deadline = ContinuousClock.now + .seconds(8)
        while result == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let boot = try #require(result)
        #expect(boot.succeeded)
        #expect(manager.shioriRuntime is NiseHarunaShioriRuntime)
        #expect(manager.ghostConfig?.name == "偽春菜")

        // サーフェスと当たり判定が Ourin の経路で読める。
        #expect(manager.loadImage(surfaceId: 0, scope: 0, applyTransparency: true, transparencyMode: .legacy) != nil)
        manager.characterViewModels[0] = CharacterViewModel()
        manager.loadAnimationsForCurrentSurface(surfaceID: 0, scope: 0)
        #expect(manager.collisionRegionName(at: CGPoint(x: 10, y: 5), scope: 0) == "Head")
        #expect(manager.collisionRegionName(at: CGPoint(x: 4, y: 5), scope: 0) != "Head")
        #expect(manager.collisionRegionName(at: CGPoint(x: 10, y: 30), scope: 0) == "Bust")
    }

    // MARK: - 実配布物（任意）

    /// phase 35 に 37.52 の差分を上書きしたフォルダを取り込み、ランダムトークと会話が返ることを確かめる。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P3752_DIR"] != nil,
                   "Set TEST_RUNNER_OURIN_NISEHARUNA_P3752_DIR to phase 35 overlaid with the 37.52 update"))
    func realDistributionTalksAndResponds() throws {
        let source = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P3752_DIR"]))
        let base = try TestGhostFixture.makeRoot("ourin-niseharuna-real")
        defer { try? FileManager.default.removeItem(at: base) }
        let ghost = try NiseHarunaGhostInstaller.install(from: source, intoGhostsDirectory: base)
        let runtime = try loadedRuntime(ghost, hour: 8)
        #expect(runtime.canGenerateSentences)

        let shell = ghost.appendingPathComponent("shell/master")
        #expect(FileManager.default.fileExists(atPath: shell.appendingPathComponent("surface0.png").path))
        #expect(try String(contentsOf: shell.appendingPathComponent("surfaces.txt"), encoding: .utf8).contains(",Head"))

        let boot = try #require(get(runtime, "OnBoot"))
        #expect(boot.hasPrefix("\\1\\s[10]\\0") && boot.hasSuffix("\\e"))
        #expect(FileManager.default.fileExists(atPath: ghost.appendingPathComponent("balloon/balloons0.png").path))
        let talk = try #require(get(runtime, "OnMinuteChange", ["0", "0", "0", "1"]))
        // 文型のほとんどは `\s0` で始まるが、元の DLL でも 400 文に 1 つほどは地の文から始まる。
        #expect(talk.hasPrefix("\\0") && talk.hasSuffix("\\e"), "\(talk)")
        // 話してよい状態でなければ黙る。
        #expect(get(runtime, "OnMinuteChange", ["0", "0", "0", "0"]) == nil)
        // 元の DLL は 100 回に 1 回ほど中身のない応答（`\e` だけ）を返す。そのときは黙る。
        if let reply = get(runtime, "OnCommunicate", ["user", "今日は眠い"]) {
            #expect(reply.hasSuffix("\\e") && !reply.contains("\u{1}"))
        }
        // バルーンの位置（絵の幅 326、相方の高さ 128）。
        let shellDescript = try String(contentsOf: shell.appendingPathComponent("descript.txt"), encoding: .utf8)
        #expect(shellDescript.contains("sakura.balloon.offsetxl,26\r\n") && shellDescript.contains("kero.balloon.offsety,12\r\n"))
        // ニュースを読むと話題の語がたまり、乱数が「話題から」を選べばその語から話す。
        let quarter = try loadedRuntime(ghost, hour: 8, minute: 15)
        let news = try #require(get(quarter, "OnMinuteChange", ["0", "0", "0", "1"]))
        #expect(news.hasPrefix("\\0\\t\\c") && news.hasSuffix("\\e"))
        var draws = [0.0, 1.0].makeIterator()
        runtime.unit = { draws.next() ?? 0 }
        _ = runtime.request(method: "GET", id: "OnChoiceSelect", headers: ["Document": news], refs: [], timeout: 1)
        #expect(get(runtime, "OnMinuteChange", ["0", "0", "0", "1"])?.hasSuffix("\\e") == true)
        runtime.unit = { 0 }
        // メニューは選択肢の並びになる。
        let menu = try #require(get(runtime, "OnMouseDoubleClick", ["0", "0", "0", "0", "", "0"]))
        #expect(menu.contains("\\q[") && !menu.contains("\\z"))
        // 台本のメタ文字列は辞書の語に置き換わる。
        for key in ["OnBoot", "OnClose", "OnHourTimeSignal"] {
            if let value = get(runtime, key) { #expect(!value.contains("%ms") && !value.contains("%dms")) }
        }
    }

    /// phase 35 の会話は、利用者の手元の sakura.exe から読んだ定型句で応える。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P35_DIR"] != nil,
                   "Set TEST_RUNNER_OURIN_NISEHARUNA_P35_DIR to the extracted phase 35 distribution"))
    func realPhase35CommunicateUsesPhrasesFromTheExecutable() throws {
        let source = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P35_DIR"]))
        let base = try TestGhostFixture.makeRoot("ourin-niseharuna-real35")
        defer { try? FileManager.default.removeItem(at: base) }
        let ghost = try NiseHarunaGhostInstaller.install(from: source, intoGhostsDirectory: base)
        let runtime = try loadedRuntime(ghost, hour: 12)
        #expect(runtime.canGenerateSentences)
        // 辞書の語を含まない文には「該当なし」の定型句（サーフェス 4）。
        let unknown = try #require(get(runtime, "OnCommunicate", ["user", "qqqq"]))
        #expect(unknown.hasPrefix("\\0\\0\\s[4]") && unknown.hasSuffix("\\e"))
        // 起動の台本の前置きは展開済み。
        let boot = try #require(get(runtime, "OnBoot"))
        #expect(!boot.contains("%h") && !boot.contains("%o") && boot.contains("\\n\\n"))
    }
}
