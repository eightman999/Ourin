// OurinTests/NiseHarunaTests.swift
import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Ourin

/// 偽春菜期の配布物の読み込み。仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md
struct NiseHarunaTests {

    // MARK: - 補助

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func sjis(_ text: String) -> Data {
        text.data(using: NiseHarunaText.encoding)!
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OurinNiseHarunaTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// アルファなしの PNG。左上を含む全面が `key`、(1,1) だけ `mark`。
    private func opaquePNG(width: Int, height: Int, key: [UInt8], mark: [UInt8]) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: width * 3, bitsPerPixel: 24))
        let pixels = try #require(rep.bitmapData)
        for y in 0..<height {
            for x in 0..<width {
                let color = (x == 1 && y == 1) ? mark : key
                for c in 0..<3 { pixels[(y * width + x) * 3 + c] = color[c] }
            }
        }
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private func rgba(_ image: NSImage) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: cg.width, height: cg.height, bitsPerComponent: 8,
            bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return (cg.width, cg.height, pixels)
    }

    // MARK: - 復号

    /// 独立に書いた実装（Python）で求めた乱数列と一致すること。
    /// 入力を全部 0 にすると、出力は乱数列そのものになる。
    @Test(arguments: [
        (16, NiseHarunaCipher.Kind.data, "804e5353a706ce873aed5d016557cc46"),
        (16, NiseHarunaCipher.Kind.profile, "81db419469bac943efeeef120b58453e"),
        (16, NiseHarunaCipher.Kind.override, "0221b8b4ca1447a1ca6e389a5ed9023a"),
    ])
    func keystreamMatchesIndependentImplementation(size: Int, kind: NiseHarunaCipher.Kind, expected: String) {
        #expect(hex(NiseHarunaCipher.transform(Data(count: size), kind: kind)) == expected)
    }

    /// 種はファイル全体の大きさで決まる。先頭 16 バイトだけを比べる。
    @Test(arguments: [
        (27130, NiseHarunaCipher.Kind.data, "56f0a388e7c8bc7a13e241dbe7c7e017"),
        (140, NiseHarunaCipher.Kind.profile, "2d7d4ebebd6d6c8cd0160cb397c4285e"),
        (1314, NiseHarunaCipher.Kind.override, "eec4f4e9037fac3f3a238bdeb038b7f9"),
    ])
    func seedDependsOnWholeFileSize(size: Int, kind: NiseHarunaCipher.Kind, expected: String) {
        let stream = NiseHarunaCipher.transform(Data(count: size), kind: kind)
        #expect(hex(stream.prefix(16)) == expected)
    }

    @Test func transformIsItsOwnInverse() {
        let plain = sjis("[SAKURA]\r\n#bootup\r\n\\h\\s0こんにちは。\\e\r\n")
        for kind in [NiseHarunaCipher.Kind.data, .legacyImage, .profile, .override] {
            let encrypted = NiseHarunaCipher.transform(plain, kind: kind)
            #expect(encrypted != plain)
            #expect(NiseHarunaCipher.transform(encrypted, kind: kind) == plain)
        }
        #expect(NiseHarunaCipher.transform(Data(), kind: .data) == Data())
    }

    @Test(arguments: [
        ("data/script.dat", NiseHarunaCipher.Kind.data),
        ("data\\ai0.dat", .data),
        ("data/surface0.dap", .data),
        ("data/surface/surface10.dap", .data),
        ("profile/surface.dat", .profile),
        ("Profile/piro.dat", .profile),
        ("plugin/moonphase/moonphase.ddt", .override),
        ("persona/x/surface0.ddp", .override),
        ("persona/x/data/voice.ddw", .override),
        ("data/surface0.dbp", .legacyImage),
    ])
    func encryptedKinds(path: String, kind: NiseHarunaCipher.Kind) {
        #expect(NiseHarunaCipher.kind(forRelativePath: path) == kind)
    }

    @Test(arguments: [
        "data/surface0r.dat", "data/surfacemur.dat", "data/surface0s.dat", "data/surface4a.dat",
        "data/surface4f.dat", "data/runonce.dat", "data/updates.dau", "data/makoto0.lst",
        "balloon/air/descript.txt", "balloon/air/balloons0.png", "data/SURFACE0.DAP", "readme",
    ])
    func plainFiles(path: String) {
        #expect(NiseHarunaCipher.kind(forRelativePath: path) == nil)
    }

    // MARK: - 行の分割

    @Test func linesFollowDelphiRules() {
        #expect(NiseHarunaText.lines(sjis("a\r\nb\nc\rd")) == ["a", "b", "c", "d"])
        // 空行は残る。末尾の改行は空行を作らない。
        #expect(NiseHarunaText.lines(sjis("a\r\n\r\nb\r\n")) == ["a", "", "b"])
        // 最初の NUL で打ち切る。
        #expect(NiseHarunaText.lines(sjis("a\r\nb") + Data([0]) + sjis("c\r\n")) == ["a", "b"])
        #expect(NiseHarunaText.lines(Data()) == [])
        // 2 バイト文字の 2 バイト目が 0x5C（表）でも行は壊れない。
        #expect(NiseHarunaText.lines(sjis("表示\r\nソ")) == ["表示", "ソ"])
        #expect(NiseHarunaText.droppingSignature(["[SAKURA]", "x"]) == ["x"])
        #expect(NiseHarunaText.droppingSignature(["x", "[SAKURA]"]) == ["x", "[SAKURA]"])
    }

    // MARK: - 台本

    private func table(_ text: String) -> NiseHarunaScriptTable {
        NiseHarunaScriptTable(data: sjis(text.replacingOccurrences(of: "\n", with: "\r\n")))
    }

    @Test func valueJoinsLinesWithoutSeparator() {
        let t = table("""
        [SAKURA]

        #bootup
        \\h\\s0おはよう。
        \\u\\s10おう。\\e

        #other key
        値
        #next
        x
        """)
        #expect(t.value(forKey: "#bootup") == "\\h\\s0おはよう。\\u\\s10おう。\\e")
        // キーは空白を含んでよい。値は次の `#` の行の手前まで。
        #expect(t.value(forKey: "#other key") == "値")
        #expect(t.keys == ["#bootup", "#other key", "#next"])
    }

    @Test func keyMatchIsExactAndCaseSensitive() {
        let t = table("#Boot\nA\n\n#boot\nB\n")
        #expect(t.value(forKey: "#boot") == "B")
        #expect(t.value(forKey: "#Boot") == "A")
        #expect(t.value(forKey: "#BOOT") == nil)
        // `#` を付けないキーは引けない。
        #expect(t.value(forKey: "boot") == nil)
        // 前方一致では引けない。
        #expect(t.value(forKey: "#boo") == nil)
    }

    @Test func firstMatchingKeyWins() {
        var t = table("#k\nbase\n")
        t.append(sjis("[SAKURA]\r\n#k\r\nappended\r\n#only\r\nlate\r\n"))
        #expect(t.value(forKey: "#k") == "base")
        #expect(t.value(forKey: "#only") == "late")
        // 人格フォルダの上書きは先頭に入り、既存の台本より優先される。
        t.prepend(sjis("[SAKURA]\r\n#k\r\noverride\r\n"))
        #expect(t.value(forKey: "#k") == "override")
    }

    @Test func countPicksNumberedKey() {
        let t = table("#restore\ncount3\n\n#restore0\nzero\n\n#restore1\none\n\n#restore2\ntwo\n")
        var asked: [Int] = []
        #expect(t.value(forKey: "#restore", random: { asked.append($0); return 2 }) == "two")
        #expect(asked == [3])
        #expect(t.value(forKey: "#restore", random: { _ in 0 }) == "zero")
    }

    @Test func countIsOnlyRecognisedUpToEightCharacters() {
        // `count` + 数字で 8 文字以下のときだけ N 択になる。
        let t = table("#a\ncount123\n\n#a7\nseven\n\n#b\ncount1234\n\n#c\ncounter\n")
        #expect(t.value(forKey: "#a", random: { _ in 7 }) == "seven")
        #expect(t.value(forKey: "#b") == "count1234")
        // 8 文字以下で数字でない場合、元の実装は例外で何も返さない。
        #expect(t.value(forKey: "#c") == nil)
    }

    @Test func missingKeyFallsBackToEtcOnce() {
        let t = table("#bootup etc\nfallback\n\n#x\ncount2\n\n#x1 etc\nnumbered fallback\n")
        #expect(t.value(forKey: "#bootup morning") == nil)
        #expect(t.value(forKey: "#bootup") == "fallback")
        // 引き直したキーが無い場合にも ` etc` が効く。
        #expect(t.value(forKey: "#x", random: { _ in 1 }) == "numbered fallback")
        // ` etc` を付けても無ければ何も返さない。
        #expect(t.value(forKey: "#x", random: { _ in 0 }) == nil)
        #expect(t.value(forKey: "#nothing") == nil)
    }

    @Test func lineAfterKeyIsAlwaysTaken() {
        // キーの直後の行は、`#` で始まっていても値になる（元の実装のとおり）。
        let t = table("#a\n#b\nvalue of b\n\n#last")
        #expect(t.value(forKey: "#a") == "#bvalue of b")
        #expect(t.value(forKey: "#b") == "value of b")
        // キーが最後の行で、続く行がない。
        #expect(t.value(forKey: "#last") == nil)
        // 直後が空行でも打ち切らず、その次の行から値が続く（元の実装のとおり）。
        #expect(table("#e\n\nstill mine\n\nnot mine\n").value(forKey: "#e") == "still mine")
        // 値が空になる場合は何も返さない。
        #expect(table("#e\n\n\nnot mine\n").value(forKey: "#e") == nil)
    }

    /// 元の `getscript` の終了条件（0x40e92a）に合わせた挙動。
    @Test func fallbackNeverFollowsCountAndLastLineKeyAborts() {
        // ` etc` で引いた先が `count` でも、引き直さずに何も返さない。
        #expect(table("#a etc\ncount1\n\n#a etc0\nok\n").value(forKey: "#a", random: { _ in 0 }) == nil)
        // キーが最後の行にあると例外で終わり、` etc` も試さない。
        #expect(table("#a etc\nfallback\n\n#a").value(forKey: "#a") == nil)
        // `count` の長さは Shift_JIS のバイト数で数える。全角 1 文字は 2 バイト。
        #expect(table("#b\ncountあa\n").value(forKey: "#b") == nil)
        #expect(table("#b\ncountあいう\n").value(forKey: "#b") == "countあいう")
        // 数は Delphi の StrToInt と同じく、先頭の空白と 16 進を受ける。
        var asked: [Int] = []
        let t = table("#c\ncount 2\n\n#c1\none\n\n#d\ncount$a\n\n#d9\nnine\n")
        #expect(t.value(forKey: "#c", random: { asked.append($0); return 1 }) == "one")
        #expect(t.value(forKey: "#d", random: { asked.append($0); return 9 }) == "nine")
        #expect(asked == [2, 10])
    }

    @Test func selfReferencingCountTerminates() {
        let t = table("#loop\ncount1\n\n#loop0\ncount1\n\n#loop00\ncount1\n")
        #expect(t.value(forKey: "#loop", random: { _ in 0 }) == nil)
    }

    // MARK: - 設定

    @Test func profileReturnsSecondField() {
        let p = NiseHarunaProfile(data: sjis("[SAKURA]\r\nname,偽春菜\r\nkeroname,うにゅう\r\nname,二つ目\r\nempty,\r\nlone\r\na,b,c\r\n"))
        #expect(p.value(forKey: "name") == "偽春菜")
        #expect(p.value(forKey: "keroname") == "うにゅう")
        #expect(p.value(forKey: "empty") == "")
        #expect(p.value(forKey: "lone") == nil)
        #expect(p.value(forKey: "a") == "b")
        #expect(p.value(forKey: "missing") == nil)
    }

    // MARK: - 当たり判定

    @Test func collisionReadsThreeRectsWithExclusiveEdges() {
        let c = NiseHarunaCollision(data: sjis("10,20,30,40\r\n1,2,3,4\r\n100,200,110,210\r\n9,9,9,9\r\n"))
        #expect(c.head == .init(left: 10, top: 20, right: 30, bottom: 40))
        #expect(c.face == .init(left: 1, top: 2, right: 3, bottom: 4))
        #expect(c.bust == .init(left: 100, top: 200, right: 110, bottom: 210))
        // 4 辺とも境界を含まない。
        #expect(c.head.contains(x: 11, y: 21))
        #expect(c.head.contains(x: 29, y: 39))
        #expect(!c.head.contains(x: 10, y: 30))
        #expect(!c.head.contains(x: 30, y: 30))
        #expect(!c.head.contains(x: 20, y: 20))
        #expect(!c.head.contains(x: 20, y: 40))
    }

    @Test func collisionWithMissingOrBrokenLinesIsEmpty() {
        let partial = NiseHarunaCollision(data: sjis("1,2,3,4\r\nbroken\r\n"))
        #expect(partial.head == .init(left: 1, top: 2, right: 3, bottom: 4))
        #expect(partial.face == .init())
        #expect(partial.bust == .init())
        #expect(!NiseHarunaCollision().head.contains(x: 0, y: 0))
    }

    // MARK: - 配布物（合成）

    /// 暗号化した台本・画像と平文の当たり判定を置いたフォルダを作る。
    private func makeDistribution() throws -> URL {
        let root = try makeTempDir()
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        func write(_ name: String, _ plain: Data, _ kind: NiseHarunaCipher.Kind?) throws {
            let bytes = kind.map { NiseHarunaCipher.transform(plain, kind: $0) } ?? plain
            try bytes.write(to: data.appendingPathComponent(name))
        }
        try write("shiori.dll", Data("MZ".utf8), nil)
        try write("script.dat", sjis("[SAKURA]\r\n#bootup\r\n\\h\\s0起動。\\e\r\n\r\n#shared\r\nfrom script\r\n"), .data)
        try write("script2.dat", sjis("[SAKURA]\r\n#extra\r\n追加の台本\\e\r\n\r\n#shared\r\nfrom script2\r\n"), .data)
        try write("surface0.dap", try opaquePNG(width: 4, height: 3, key: [0, 255, 0], mark: [200, 10, 20]), .data)
        try write("surface0s.dat", sjis("1,1,3,3\r\n0,0,0,0\r\n0,0,0,0\r\n"), nil)
        try write("surface7.dap", Data("not a png".utf8), .data)
        return root
    }

    @Test func distributionRequiresScriptAndShiori() throws {
        let empty = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(NiseHarunaDistribution(root: empty) == nil)
        let root = try makeDistribution()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(NiseHarunaDistribution(root: root) != nil)
    }

    @Test func distributionLoadsScriptsInOrder() throws {
        let root = try makeDistribution()
        defer { try? FileManager.default.removeItem(at: root) }
        let dist = try #require(NiseHarunaDistribution(root: root))
        let script = try dist.scriptTable()
        #expect(script.value(forKey: "#bootup") == "\\h\\s0起動。\\e")
        #expect(script.value(forKey: "#extra") == "追加の台本\\e")
        // `script.dat` が先に入るので、同じキーは `script.dat` の値になる。
        #expect(script.value(forKey: "#shared") == "from script")
        // ディスク上は暗号化されたまま。
        let onDisk = try Data(contentsOf: root.appendingPathComponent("data/script.dat"))
        #expect(!onDisk.starts(with: Data("[SAKURA]".utf8)))
        #expect(try dist.contents(of: "data/script.dat").starts(with: Data("[SAKURA]".utf8)))
        #expect(try dist.contents(of: "data/script.dat", decoding: .plain) == onDisk)
        #expect(throws: NiseHarunaDistribution.LoadError.missing("data/none.dat")) {
            try dist.contents(of: "data/none.dat")
        }
    }

    @Test func surfaceUsesTopLeftPixelAsTransparentKey() throws {
        let root = try makeDistribution()
        defer { try? FileManager.default.removeItem(at: root) }
        let dist = try #require(NiseHarunaDistribution(root: root))
        #expect(dist.surfaceIDs() == [0, 7])

        let image = try dist.surfaceImage(0)
        #expect(image.size == NSSize(width: 4, height: 3))
        let bitmap = try rgba(image)
        #expect(bitmap.width == 4 && bitmap.height == 3)
        // 左上と同じ色は透過。
        #expect(Array(bitmap.pixels[0..<4]) == [0, 0, 0, 0])
        // (1,1) だけ不透明で、色が残る。
        let mark = (1 * 4 + 1) * 4
        #expect(Array(bitmap.pixels[mark..<mark + 4]) == [200, 10, 20, 255])
        let opaque = stride(from: 3, to: bitmap.pixels.count, by: 4).filter { bitmap.pixels[$0] != 0 }
        #expect(opaque.count == 1)

        #expect(dist.collision(0).head == .init(left: 1, top: 1, right: 3, bottom: 3))
        #expect(dist.collision(7) == NiseHarunaCollision())
        // 復号しても PNG にならないファイルは画像として扱わない。
        #expect(throws: NiseHarunaDistribution.LoadError.notPNG("data/surface7.dap")) {
            try dist.surfacePNG(7)
        }
        #expect(throws: NiseHarunaDistribution.LoadError.missing("surface9.dap")) {
            try dist.surfacePNG(9)
        }
    }

    @Test func surfaceSubfolderWinsOverDataFolder() throws {
        let root = try makeDistribution()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("data/surface", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let png = try opaquePNG(width: 2, height: 2, key: [9, 9, 9], mark: [1, 2, 3])
        try NiseHarunaCipher.transform(png, kind: .data).write(to: sub.appendingPathComponent("surface0.dap"))
        let dist = try #require(NiseHarunaDistribution(root: root))
        #expect(try dist.surfaceImage(0).size == NSSize(width: 2, height: 2))
    }

    // MARK: - 実配布物（任意）

    /// phase 35（v3.7.35h）の展開済みフォルダで確かめる。配布物はリポジトリに置かない。
    /// `TEST_RUNNER_OURIN_NISEHARUNA_P35_DIR` に `sakura.exe` のあるフォルダを渡す。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P35_DIR"] != nil,
                   "Set TEST_RUNNER_OURIN_NISEHARUNA_P35_DIR to the extracted phase 35 distribution"))
    func realPhase35Distribution() throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P35_DIR"]))
        // 解析に使った検体と同じものであること。
        let exe = try Data(contentsOf: root.appendingPathComponent("sakura.exe"))
        #expect(SHA256.hash(data: exe).map { String(format: "%02x", $0) }.joined()
            == "ea9b51ee50682a0d04b806cd1d8230c3463293cb69ab3e72ecd6ee1207a4a142")

        let dist = try #require(NiseHarunaDistribution(root: root))

        // 台本: 識別行が取れ、本体が引くキーが見つかる。
        let script = try dist.scriptTable()
        #expect(script.lines.first != "[SAKURA]")
        #expect(script.keys.count > 100)
        for key in ["#headattack", "#faceattack", "#bustattack", "#targethost"] {
            #expect(script.value(forKey: key) != nil, "missing \(key)")
        }

        // サーフェス: 305×400、左上の画素が透過になる。
        #expect(dist.surfaceIDs() == [0, 1, 2, 3, 4, 6, 7, 8, 10, 100, 101])
        let image = try dist.surfaceImage(0)
        #expect(image.size == NSSize(width: 305, height: 400))
        let bitmap = try rgba(image)
        #expect(bitmap.pixels[3] == 0)
        let opaque = stride(from: 3, to: bitmap.pixels.count, by: 4).filter { bitmap.pixels[$0] == 255 }.count
        #expect(opaque > 10_000 && opaque < 305 * 400)
        #expect(try dist.surfaceImage(10).size == NSSize(width: 128, height: 128))

        // 元の本体が保存したウィンドウの形（Win32 の RGNDATA）と、透過にした結果が画素単位で一致する。
        for id in [0, 1, 2, 3, 4, 6, 10, 100, 101] {
            let region = try dist.contents(of: "data/surface\(id)r.dat")
            func int32(_ offset: Int) -> Int {
                Int(Int32(littleEndian: region.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
            }
            let count = int32(8)
            #expect(int32(0) == 32 && region.count == 32 + 16 * count)
            let keyed = try rgba(try dist.surfaceImage(id))
            var expected = [Bool](repeating: false, count: keyed.width * keyed.height)
            for index in 0..<count {
                let base = 32 + 16 * index
                for y in int32(base + 4)..<int32(base + 12) {
                    for x in int32(base)..<int32(base + 8) { expected[y * keyed.width + x] = true }
                }
            }
            let actual = (0..<keyed.width * keyed.height).map { keyed.pixels[$0 * 4 + 3] != 0 }
            #expect(actual == expected, "surface\(id): opaque area differs from the saved window region")
        }

        // 当たり判定: 3 つとも画像の内側にあり、頭は顔より上にある。
        let collision = dist.collision(0)
        for rect in [collision.head, collision.face, collision.bust] {
            #expect(rect.left >= 0 && rect.left < rect.right && rect.right <= 305)
            #expect(rect.top >= 0 && rect.top < rect.bottom && rect.bottom <= 400)
        }
        #expect(collision.head.bottom <= collision.face.top + 1)
        #expect(collision.face.bottom <= collision.bust.top + 1)

        // 暗号化されている種類のファイルは、すべて PNG か Shift_JIS のテキストに戻る。
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var checked = 0
        for case let url as URL in enumerator {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            guard let kind = NiseHarunaCipher.kind(forRelativePath: relative), kind != .legacyImage else { continue }
            let plain = NiseHarunaCipher.transform(try Data(contentsOf: url), kind: kind)
            let isPNG = plain.starts(with: [0x89, 0x50, 0x4E, 0x47])
            let isText = String(data: plain, encoding: NiseHarunaText.encoding) != nil
                && !plain.contains(where: { $0 < 0x09 })
            #expect(isPNG || isText, "not decoded: \(relative)")
            checked += 1
        }
        #expect(checked == 44)

        // 設定: 更新後の版の記録は平文で読める。
        let runonce = NiseHarunaProfile(data: try dist.contents(of: "data/runonce.dat"))
        #expect(runonce.value(forKey: "latestphase") != nil)
        // 画像ごとの CRC の記録（暗号化、倍率 3）。
        let surfaces = NiseHarunaProfile(data: try dist.contents(of: "profile/surface.dat"))
        #expect(surfaces.value(forKey: "surface0")?.count == 4)
    }
}
