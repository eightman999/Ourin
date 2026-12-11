import AppKit
import Foundation
import Testing
@testable import Ourin

/// 1 フレームに 1 万個を超える `\i[ID]` を送るゴースト（SSP_DOOM）向けの経路。
/// SSP 2.9.42 / 2.9.43 相当: `\![embedrestart]`、出してすぐ消える上書きアニメーションの合成、
/// 単純なタグが続くスクリプトの解析。
struct SerikoStampTests {
    // MARK: - 定義の判定

    private func definition(_ lines: String, id: Int = 0, surface: Int = 20) -> SerikoParser.AnimationDefinition? {
        let text = "descript\n{\nversion,1\n}\nsurface\(surface)\n{\n\(lines)\n}\n"
        return SerikoParser.parseSurfaces(text)[surface]?.animations[id]
    }

    @Test func showThenHideOverlayIsAStamp() throws {
        let parsed = try #require(definition("""
            animation0.interval,never
            animation0.pattern0,overlay,1003,0,6,9
            animation0.pattern1,overlay,-1,114,6,9
            """))
        let template = try #require(SerikoStampTemplate.make(from: parsed))
        #expect(template == SerikoStampTemplate(animationID: 0, surfaceID: 1003, x: 6, y: 9, lifetime: 0.114))
    }

    @Test(arguments: [
        // 自動で始まる
        "animation0.interval,always\nanimation0.pattern0,overlay,1003,0,6,9\nanimation0.pattern1,overlay,-1,114,6,9",
        // 消すコマが無い（出したまま残る）
        "animation0.interval,never\nanimation0.pattern0,overlay,1003,0,6,9",
        // 出すまでに待ちがある
        "animation0.interval,never\nanimation0.pattern0,overlay,1003,50,6,9\nanimation0.pattern1,overlay,-1,114,6,9",
        // ウェイトが乱数指定（SSP 拡張）
        "animation0.interval,never\nanimation0.pattern0,overlay,1003,0,6,9\nanimation0.pattern1,overlay,-1,100-200,6,9",
        // 3 コマ
        "animation0.interval,never\nanimation0.pattern0,overlay,1003,0,6,9\nanimation0.pattern1,overlay,1004,50,6,9\nanimation0.pattern2,overlay,-1,114,6,9",
        // 上書き以外の描画
        "animation0.interval,never\nanimation0.pattern0,replace,1003,0,6,9\nanimation0.pattern1,overlay,-1,114,6,9",
        // オプション付き
        "animation0.interval,never\nanimation0.option,exclusive\nanimation0.pattern0,overlay,1003,0,6,9\nanimation0.pattern1,overlay,-1,114,6,9",
        // 2 コマ目が消去ではない（surfaceID 欄が空欄・括弧で -1 になる method）
        "animation0.interval,never\nanimation0.pattern0,overlay,1003,0,6,9\nanimation0.pattern1,move,,100,10,0",
        "animation0.interval,never\nanimation0.pattern0,overlay,1003,0,6,9\nanimation0.pattern1,alternativestart,(10,11)",
        "animation0.interval,never\nanimation0.pattern0,overlay,1003,0,6,9\nanimation0.pattern1,stop,10",
    ])
    func otherShapesStayOnTheGeneralPath(lines: String) throws {
        let parsed = try #require(definition(lines))
        #expect(SerikoStampTemplate.make(from: parsed) == nil)
    }

    // MARK: - 合成

    private static let red: UInt32 = 0xFF00_00FF
    private static let green: UInt32 = 0xFF00_FF00
    private static let halfBlue: UInt32 = 0x8080_0000 // 乗算済み: A=0x80, B=0x80

    private func bitmap(_ color: UInt32, width: Int = 3, height: Int = 3) -> SerikoStampBitmap {
        SerikoStampBitmap(width: width, height: height, pixels: [UInt32](repeating: color, count: width * height))
    }

    private func layer() throws -> SerikoStampLayer {
        try #require(SerikoStampLayer(size: CGSize(width: 12, height: 9)))
    }

    private func template(_ id: Int, x: Int = 3, y: Int = 3, lifetime: TimeInterval = 0.114) -> SerikoStampTemplate {
        SerikoStampTemplate(animationID: id, surfaceID: 1000 + id, x: x, y: y, lifetime: lifetime)
    }

    @Test func stampIsShownImmediatelyAndRemovedAfterItsWait() throws {
        let layer = try layer()
        let slot = try #require(layer.register(template(5), bitmap: bitmap(Self.red)))
        layer.start(slot: slot, now: 10.0)
        #expect(layer.pixel(x: 3, y: 3) == Self.red)
        #expect(layer.pixel(x: 5, y: 5) == Self.red)
        #expect(layer.pixel(x: 2, y: 3) == 0)
        #expect(layer.pixel(x: 6, y: 3) == 0)
        #expect(layer.isActive(animationID: 5))
        #expect(layer.isVisible(at: CGPoint(x: 4.5, y: 4.5)))

        layer.expire(now: 10.113)
        #expect(layer.pixel(x: 3, y: 3) == Self.red)
        layer.expire(now: 10.115)
        #expect(layer.pixel(x: 3, y: 3) == 0)
        #expect(!layer.isActive(animationID: 5))
        #expect(layer.activeCount == 0)
        #expect(!layer.isVisible(at: CGPoint(x: 4.5, y: 4.5)))
    }

    @Test func restartingExtendsTheLifetime() throws {
        let layer = try layer()
        let slot = try #require(layer.register(template(5), bitmap: bitmap(Self.red)))
        layer.start(slot: slot, now: 10.0)
        layer.start(slot: slot, now: 10.057)
        layer.expire(now: 10.115)
        #expect(layer.pixel(x: 3, y: 3) == Self.red)
        #expect(layer.remainingLifetime(animationID: 5, now: 10.114).map { abs($0 - 0.057) < 1e-9 } == true)
        layer.expire(now: 10.172)
        #expect(layer.pixel(x: 3, y: 3) == 0)
    }

    /// UKADOC: アニメーション間の上下はアニメーション ID の大きい方が上（既定）。
    @Test(arguments: [true, false])
    func largerAnimationIDStaysOnTop(largerFirst: Bool) throws {
        let layer = try layer()
        let small = try #require(layer.register(template(3), bitmap: bitmap(Self.red)))
        let large = try #require(layer.register(template(7), bitmap: bitmap(Self.green)))
        if largerFirst {
            layer.start(slot: large, now: 10.0)
            layer.start(slot: small, now: 10.057)
        } else {
            layer.start(slot: small, now: 10.0)
            layer.start(slot: large, now: 10.057)
        }
        #expect(layer.pixel(x: 4, y: 4) == Self.green)

        // 上が消えたら、まだ出ている下のスタンプが見える。
        layer.stop(animationID: 7)
        #expect(layer.pixel(x: 4, y: 4) == Self.red)
        layer.stop(animationID: 3)
        #expect(layer.pixel(x: 4, y: 4) == 0)
    }

    @Test func translucentStampsAreBlendedInAnimationOrder() throws {
        let layer = try layer()
        let below = try #require(layer.register(template(3), bitmap: bitmap(Self.red)))
        let above = try #require(layer.register(template(7), bitmap: bitmap(Self.halfBlue)))
        layer.start(slot: above, now: 10.0)
        #expect(layer.pixel(x: 4, y: 4) == Self.halfBlue)
        layer.start(slot: below, now: 10.0)
        // 赤(不透明)の上に半透明の青: A=FF, B=80, R=7F
        #expect(layer.pixel(x: 4, y: 4) == 0xFF80_007F)
        layer.stop(animationID: 3)
        #expect(layer.pixel(x: 4, y: 4) == Self.halfBlue)
    }

    @Test func partiallyOverlappingStampsAreRebuiltInAnimationOrder() throws {
        let layer = try layer()
        let left = try #require(layer.register(template(9, x: 0, y: 0), bitmap: bitmap(Self.red, width: 6, height: 3)))
        let right = try #require(layer.register(template(2, x: 3, y: 0), bitmap: bitmap(Self.green, width: 6, height: 3)))
        layer.start(slot: left, now: 10.0)
        layer.start(slot: right, now: 10.0)
        #expect(layer.pixel(x: 1, y: 1) == Self.red)
        #expect(layer.pixel(x: 4, y: 1) == Self.red)   // 重なり部分は ID の大きい左が上
        #expect(layer.pixel(x: 7, y: 1) == Self.green)
        layer.stop(animationID: 9)
        #expect(layer.pixel(x: 1, y: 1) == 0)
        #expect(layer.pixel(x: 4, y: 1) == Self.green)
    }

    @Test func stampsOutsideTheSurfaceAreLeftToTheGeneralPath() throws {
        let layer = try layer()
        #expect(layer.register(template(1, x: 10, y: 3), bitmap: bitmap(Self.red)) == nil)
        #expect(layer.register(template(2, x: -1, y: 3), bitmap: bitmap(Self.red)) == nil)
    }

    @Test func manyStampsExpireInStartOrder() throws {
        let layer = try #require(SerikoStampLayer(size: CGSize(width: 60, height: 36)))
        var slots: [Int] = []
        for cell in 0..<240 {
            for color in 0..<16 {
                let id = cell * 16 + color
                let t = SerikoStampTemplate(animationID: id, surfaceID: 1000 + color,
                                            x: (cell % 20) * 3, y: (cell / 20) * 3, lifetime: 0.114)
                slots.append(try #require(layer.register(t, bitmap: bitmap(0xFF00_0000 | UInt32(color + 1)))))
            }
        }
        // 2 フレーム: 色 5 → 色 3。ID の大きい色 5 が消えるまで上に残り、その後に色 3 が見える。
        for cell in 0..<240 { layer.start(slot: slots[cell * 16 + 5], now: 1.000) }
        for cell in 0..<240 { layer.start(slot: slots[cell * 16 + 3], now: 1.057) }
        #expect(layer.activeCount == 480)
        #expect(layer.pixel(x: 31, y: 16) == 0xFF00_0006)
        layer.expire(now: 1.115)
        #expect(layer.activeCount == 240)
        #expect(layer.pixel(x: 31, y: 16) == 0xFF00_0004)
        layer.expire(now: 1.172)
        #expect(layer.activeCount == 0)
        #expect(layer.pixel(x: 31, y: 16) == 0)
        #expect(layer.makeImage()?.width == 60)
    }

    // MARK: - スクリプトの解析

    @Test func simpleTagPrefixProducesTheSameTokensAsTheGeneralParser() {
        let engine = SakuraScriptEngine()
        let scripts = [
            "\\p[2]\\i[100]\\i[3839]\\p[57]\\i[0]\\p[1]\\![anim,clear,3917]\\i[3919]\\__w[114]\\![embedrestart,OnDlFrame]",
            "\\0\\1\\h\\u\\p[10]\\i[1]text\\i[2]\\e",
            "\\i[12,wait]\\i[3]",
            "\\i[abc]\\i[4]",
            "\\i[]\\p[]\\i[5]",
            "\\p[3\\i[5]",
            "\\i[1234567890]\\i[2]",
            "\\i[007]\\p[012]",
            "\\i12\\p3\\i[4]",
            "\\i[1]",
            "\\",
            "\\i",
            "\\i[",
            "\\i[3",
            "",
        ]
        for script in scripts {
            // 先頭に別のタグを置くと、単純タグの先読みは働かない。両者のトークンが一致すること。
            let direct = engine.parse(script: script, expandEnvironment: false)
            let general = Array(engine.parse(script: "\\4" + script, expandEnvironment: false).dropFirst())
            #expect(direct == general, "script=\(script)")
        }
        #expect(engine.parse(script: "\\p[2]\\i[100]\\i[3839]") == [.scope(2), .animation(100, wait: false), .animation(3839, wait: false)])
    }

    @Test func frameSizedScriptIsParsedQuickly() {
        var script = ""
        for scope in 2...57 {
            script += "\\p[\(scope)]"
            for cell in 0..<240 { script += "\\i[\(cell * 16 + (cell + scope) % 16)]" }
        }
        script += "\\__w[114]\\![embedrestart,OnDlFrame]"
        let engine = SakuraScriptEngine()
        let started = Date()
        let tokens = engine.parse(script: script, expandEnvironment: false)
        let elapsed = Date().timeIntervalSince(started)
        #expect(tokens.count == 56 * 241 + 2)
        #expect(tokens.last == .command(name: "!", args: ["embedrestart", "OnDlFrame"]))
        // 1 フレーム 57ms の中で解析に使える時間はわずか。Release では 20ms 未満が目安。
        // Debug・並列実行・CI の揺れで誤検出しないよう、回帰の検出は 1 フレーム分で見る。
        #expect(elapsed < 0.057, "parse took \(elapsed * 1000)ms")
    }

    // MARK: - 実行器

    @Test func neverOnlyDefinitionsDoNotKeepTheClockRunning() {
        var animations: [Int: SerikoParser.AnimationDefinition] = [:]
        for id in 0..<3840 {
            animations[id] = definition("""
                animation\(id).interval,never
                animation\(id).pattern0,overlay,1003,0,6,9
                animation\(id).pattern1,overlay,-1,114,6,9
                """, id: id)
        }
        let executor = SerikoExecutor()
        executor.replace(animations: animations)
        #expect(!executor.needsScheduling)
        executor.startLoop()
        #expect(executor.activeAnimations.isEmpty)
        #expect(!executor.hasTalkHistory)

        animations[9000] = definition("animation9000.interval,always\nanimation9000.pattern0,overlay,1003,100,0,0", id: 9000)
        executor.replace(animations: animations)
        #expect(executor.needsScheduling)
        executor.startLoop()
        #expect(Array(executor.activeAnimations.keys) == [9000])
    }
}

/// `\![embedrestart,イベント,ref0,...]`（SSP 2.9.43）。
@MainActor
struct EmbedRestartTests {
    private final class FrameRuntime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var requests: [(method: String, id: String, refs: [String])] = []
        var frames: [String] = []

        func load(context: ShioriRuntimeLoadContext) -> Bool { true }

        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            requests.append((method, id, refs))
            guard id == "OnFrame", !frames.isEmpty else { return .init(ok: true, status: 204) }
            return .init(ok: true, status: 200, value: frames.removeFirst())
        }

        func unload() { isLoaded = false }
    }

    private func wait(until condition: () -> Bool) async throws {
        // 条件が成り立てばすぐ抜ける。全体テストの並列実行でメインスレッドが長く塞がることがあるので、期限は長めに取る。
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @Test func parsesAsAnOrdinaryCommand() {
        let tokens = SakuraScriptEngine().parse(script: "\\![embedrestart,OnDlFrame,a,b]")
        #expect(tokens == [.command(name: "!", args: ["embedrestart", "OnDlFrame", "a", "b"])])
    }

    @Test func discardsTheRestAndRunsTheResultFromItsStart() async throws {
        let gm = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ghost-test-embedrestart"))
        defer { _ = gm.shutdown() }
        let runtime = FrameRuntime()
        runtime.frames = ["B\\![embedrestart,OnFrame,2]dropped", "C"]
        gm.shioriRuntime = runtime

        gm.runTranslatedScript("\\_qA\\![embedrestart,OnFrame,1]dropped")
        let vm = gm.getBalloonVM(for: 0)
        try await wait { vm.text == "ABC" && !gm.hasPendingScriptPlayback }

        // バルーンを消さずに続きから書く。タグの後ろに書いた本文は捨てる。
        #expect(vm.text == "ABC")
        let frameRequests = runtime.requests.filter { $0.id == "OnFrame" }
        #expect(frameRequests.map(\.method) == ["GET", "GET"])
        #expect(frameRequests.map(\.refs) == [["1"], ["2"]])
        // スクリプトの開始処理（OnTranslate）は連鎖のたびには走らない。
        #expect(!runtime.requests.contains { $0.id == "OnTranslate" })
    }

    @Test func keepsThePreciseWaitBaseAcrossFrames() async throws {
        let gm = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ghost-test-embedrestart-wait"))
        defer { _ = gm.shutdown() }
        let runtime = FrameRuntime()
        // 基準を引き継ぐので、2 フレーム目の \__w[240] は開始から 240ms（1 フレーム目の 120ms 後）。
        runtime.frames = ["b\\__w[240]\\![embedrestart,OnFrame]", "c"]
        gm.shioriRuntime = runtime

        gm.runTranslatedScript("\\_qa\\__w[120]\\![embedrestart,OnFrame]")
        let base = gm.preciseBase
        let vm = gm.getBalloonVM(for: 0)
        try await wait { vm.text == "abc" }
        let elapsed = Date().timeIntervalSince(base)

        #expect(vm.text == "abc")
        // 基準を取り直していたら、連鎖のたびに新しい時刻へ変わる。
        // （経過時間の上限は並列実行の負荷で揺れるので、基準そのものを比べる。）
        #expect(gm.preciseBase == base)
        // 2 フレーム目の \__w[240] は、引き継いだ基準から 240ms より前には終わらない。
        #expect(elapsed >= 0.235, "elapsed=\(elapsed)")
    }

    /// UKADOC: 結果が返されなかった場合は `\![embed]` と同じく、このタグの次から実行を続ける。
    @Test func emptyResultContinuesAfterTheTag() async throws {
        let gm = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ghost-test-embedrestart-empty"))
        defer { _ = gm.shutdown() }
        let runtime = FrameRuntime()
        gm.shioriRuntime = runtime

        gm.runTranslatedScript("\\_qA\\![embedrestart,OnFrame]kept")
        try await wait { !gm.hasPendingScriptPlayback && runtime.requests.contains { $0.id == "OnFrame" } }
        #expect(gm.getBalloonVM(for: 0).text == "Akept")
        #expect(!gm.hasPendingScriptPlayback)
    }
}

struct SspKeyMappingTests {
    @Test func mapsMacKeyCodesToWin32VirtualKeys() {
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x35) == "27")   // Esc
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x78) == "113")  // F2
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x63) == "114")  // F3
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x7E) == "38")   // ↑
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x7B) == "37")   // ←
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x0D) == "87")   // W
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x12) == "49")   // 1
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x31) == "32")   // Space
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0xFF) == "")
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x68) == "21")   // かな
    }

    @Test func namesKeysWithTheUkadocKeyNameTable() {
        func top(_ code: UInt16, _ chars: String?, jis: Bool = false) -> String {
            SspKeyMapping.keyTop(forKeyCode: code, charactersIgnoringModifiers: chars, jis: jis)
        }
        #expect(top(0x7E, "\u{F700}") == "up")
        #expect(top(0x7C, "\u{F703}") == "right")
        #expect(top(0x31, " ") == "space")
        #expect(top(0x30, "\t") == "tab")
        #expect(top(0x7A, "\u{F704}") == "f1")
        #expect(top(0x69, "\u{F710}") == "f13")
        #expect(top(0x0D, "W") == "w")
        #expect(top(0x12, "1") == "1")
        #expect(top(0x53, "1") == "1")            // テンキーの 1 も同じ名前
        // 文字として渡せないキーも表の名前で届く（制御文字や私用領域の文字にしない）
        #expect(top(0x24, "\r") == "return")
        #expect(top(0x4C, "\u{3}") == "return")  // テンキーの Enter
        #expect(top(0x35, "\u{1B}") == "escape")
        #expect(top(0x33, "\u{7F}") == "back")
        #expect(top(0x75, "\u{F728}") == "delete")
        #expect(top(0x73, "\u{F729}") == "home")
        #expect(top(0x74, "\u{F72C}") == "pageup")
        #expect(top(0x68, "", jis: true) == "kana")
        // 記号は日本語配列のキートップの名前。JIS 配列では物理位置どおりの値になる
        #expect(top(0x29, ";", jis: true) == ";")
        #expect(top(0x27, ":", jis: true) == ":")
        #expect(top(0x21, "@", jis: true) == "@")
        #expect(top(0x18, "^", jis: true) == "^")
        #expect(top(0x5D, "¥", jis: true) == "\\")
        // 表に名前の無いキーは仮想キーコードの数値
        #expect(top(0x5E, "_", jis: true) == "226")
    }

    @Test func mapsJisSymbolKeysToJapaneseWindowsVirtualKeys() {
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x29, jis: true) == "187")  // ;
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x27, jis: true) == "186")  // :
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x5D, jis: true) == "220")  // ¥
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x5E, jis: true) == "226")  // _
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x29, jis: false) == "186") // US の ;
        #expect(SspKeyMapping.virtualKey(forKeyCode: 0x5D, jis: false) == "")
    }

    @Test func listsModifiersInUkadocForm() {
        #expect(SspKeyMapping.modifiers([.control, .option]) == "ctrl,alt")
        #expect(SspKeyMapping.modifiers([.shift]) == "shift")
        #expect(SspKeyMapping.modifiers([]) == "")
    }
}

/// SSP_DOOM を実アプリで動かして見つかった、UKADOC / SSP との食い違いの回帰テスト。
struct ShellSwitchCompatibilityTests {
    @Test func shellChangeReferencesFollowUkadoc() {
        #expect(EventReferenceTable.params(forEvent: "OnShellChanged", refs: [
            "shellName": "tiles", "ghostName": "SSP_DOOM", "shellPath": "/g/shell/tiles"
        ]) == ["Reference0": "tiles", "Reference1": "SSP_DOOM", "Reference2": "/g/shell/tiles"])
        #expect(EventReferenceTable.params(forEvent: "OnShellChanging", refs: [
            "newShellName": "tiles", "prevShellName": "master", "newShellPath": "/g/shell/tiles"
        ]) == ["Reference0": "tiles", "Reference1": "master", "Reference2": "/g/shell/tiles"])
    }

    @Test func scopeRectIsLeftTopRightBottomFromTheTopLeft() {
        let rect = GhostManager.propertyRectValue(
            frame: CGRect(x: 1182, y: 65, width: 480, height: 48),
            primaryScreenHeight: 1117
        )
        #expect(rect == "1182,1004,1662,1052")
    }

    @Test func surfaceNumberWinsOverTheScopeOnePrefix() {
        let kero = GhostManager.surfaceImageNames(id: 5, scope: 1)
        #expect(kero.first == "surface5.png")
        let exact = kero.firstIndex(of: "surface0005.png")
        let fallback = kero.firstIndex(of: "surface15.png")
        #expect(exact != nil && fallback != nil && exact! < fallback!)
        #expect(!GhostManager.surfaceImageNames(id: 5, scope: 0).contains("surface15.png"))
    }
}
