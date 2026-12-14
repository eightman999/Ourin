import AppKit
import Foundation

/// サーフェスの当たり判定。`surface<N>s.dat` の 3 行で、順に頭・顔・胸。
/// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §6.3、§7.5
struct NiseHarunaCollision: Equatable {
    /// 画像の左上を原点とする矩形。座標は画素。
    struct Rect: Equatable {
        var left = 0, top = 0, right = 0, bottom = 0

        /// 元の本体と同じく、4 辺とも境界を含まない。
        func contains(x: Int, y: Int) -> Bool {
            left < x && x < right && top < y && y < bottom
        }
    }

    var head = Rect()
    var face = Rect()
    var bust = Rect()

    init() {}

    /// 行が足りない部位と、数値として読めない行は判定なし（すべて 0）になる。
    init(data: Data) {
        let rects = NiseHarunaText.lines(data).prefix(3).map { line -> Rect in
            let values = line.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard values.count >= 4, let l = values[0], let t = values[1],
                  let r = values[2], let b = values[3] else { return Rect() }
            return Rect(left: l, top: t, right: r, bottom: b)
        }
        if rects.count > 0 { head = rects[0] }
        if rects.count > 1 { face = rects[1] }
        if rects.count > 2 { bust = rects[2] }
    }
}

/// 展開済みの偽春菜期の配布物（phase 35〜37.52 で確認）。
///
/// 読み込みだけを行う。DLL は呼ばず、ファイルも書き換えない。
struct NiseHarunaDistribution {
    enum LoadError: Error, Equatable {
        case missing(String)
        case notPNG(String)
    }

    /// ファイルの読み方。
    enum Decoding: Equatable {
        /// 相対パスから暗号化の種別を決める。
        case automatic
        /// 平文として読む。
        case plain
        /// 指定した種別で復号する。
        case encrypted(NiseHarunaCipher.Kind)
    }

    /// `sakura.exe` のあるフォルダ。
    let root: URL
    private let fileManager: FileManager

    /// `data/script.dat` と `data/shiori.dll` があるフォルダだけを配布物として扱う。
    init?(root: URL, fileManager: FileManager = .default) {
        self.root = root
        self.fileManager = fileManager
        guard resolve("data/script.dat") != nil, resolve("data/shiori.dll") != nil else { return nil }
    }

    /// Windows 向けの配布物は記述と実ファイルで大文字と小文字が合わないことがある。
    func resolve(_ relativePath: String) -> URL? {
        UkagakaModuleABI.resolveCaseInsensitive(relativePath, in: root, fileManager: fileManager)
    }

    /// 相対パスのファイルを読み、暗号化されている種類なら復号して返す。
    func contents(of relativePath: String, decoding: Decoding = .automatic) throws -> Data {
        guard let url = resolve(relativePath) else { throw LoadError.missing(relativePath) }
        let raw = try Data(contentsOf: url)
        let kind: NiseHarunaCipher.Kind?
        switch decoding {
        case .automatic: kind = NiseHarunaCipher.kind(forRelativePath: relativePath)
        case .plain: kind = nil
        case .encrypted(let explicit): kind = explicit
        }
        return kind.map { NiseHarunaCipher.transform(raw, kind: $0) } ?? raw
    }

    // MARK: - 台本

    /// `data/script.dat` に、存在する `script0.dat`〜`script7.dat` を順につないだ表。
    func scriptTable() throws -> NiseHarunaScriptTable {
        var table = NiseHarunaScriptTable(data: try contents(of: "data/script.dat"))
        for index in 0...7 where resolve("data/script\(index).dat") != nil {
            table.append(try contents(of: "data/script\(index).dat"))
        }
        return table
    }

    // MARK: - 文生成

    /// 連想辞書の行。元の `load` と同じく、`ai0.dat` がないときだけ `ai.dat` を読み、
    /// 続けて存在する `ai0.dat`〜`ai9.dat` を順につなぐ。
    func dictionaryLines() throws -> [[UInt8]] {
        var lines: [[UInt8]] = []
        if resolve("data/ai.dat") != nil, resolve("data/ai0.dat") == nil {
            lines += NiseHarunaSentenceGenerator.lines(try contents(of: "data/ai.dat"))
        }
        for index in 0...9 where resolve("data/ai\(index).dat") != nil {
            lines += NiseHarunaSentenceGenerator.lines(try contents(of: "data/ai\(index).dat"))
        }
        return lines
    }

    /// ランダムトークの文生成器。文型はこの配布物の `data/shiori.dll` から読み出す
    /// （既知の版でなければ `NiseHarunaSentenceProgram.ExtractionError.unknownVersion`）。
    /// `ais.dat` は必須、`ai10.dat` と `aiw.dat` は phase 37.52 であれば読む。
    func sentenceGenerator(
        random: any NiseHarunaRandomSource = NiseHarunaMersenneTwister(
            seed: UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
    ) throws -> NiseHarunaSentenceGenerator {
        let program = try NiseHarunaSentenceProgram(shioriDLL: try contents(of: "data/shiori.dll", decoding: .plain))
        var secondary: [[UInt8]] = []
        if program.version == .phase3752, resolve("data/ai10.dat") != nil {
            secondary = NiseHarunaSentenceGenerator.lines(try contents(of: "data/ai10.dat"))
        }
        var generator = NiseHarunaSentenceGenerator(
            program: program,
            dictionary: try dictionaryLines(),
            ais: NiseHarunaSentenceGenerator.lines(try contents(of: "data/ais.dat")),
            secondary: secondary,
            random: random
        )
        if program.version == .phase3752, resolve("data/aiw.dat") != nil {
            generator.endings = NiseHarunaSentenceEndings(
                lines: NiseHarunaSentenceGenerator.lines(try contents(of: "data/aiw.dat")))
        }
        return generator
    }

    // MARK: - サーフェス

    /// 画像がある番号。元の本体は 0〜255 を調べる。
    func surfaceIDs() -> [Int] {
        (0...255).filter { surfacePath($0) != nil }
    }

    /// `data/surface/surface<N>.dap` を先に探し、無ければ `data/surface<N>.dap`。
    private func surfacePath(_ id: Int) -> String? {
        ["data/surface/surface\(id).dap", "data/surface\(id).dap"].first { resolve($0) != nil }
    }

    /// 復号した PNG のバイト列。
    func surfacePNG(_ id: Int) throws -> Data {
        guard let path = surfacePath(id) else { throw LoadError.missing("surface\(id).dap") }
        let png = try contents(of: path)
        guard png.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else {
            throw LoadError.notPNG(path)
        }
        return png
    }

    /// 左上の画素と同じ色を透過にした画像。大きさは画素数に合わせる。
    func surfaceImage(_ id: Int) throws -> NSImage {
        let png = try surfacePNG(id)
        guard let rep = NSBitmapImageRep(data: png) else { throw LoadError.notPNG("surface\(id).dap") }
        let size = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return RetinaImageLoader.applyingLegacyTransparency(to: image)
    }

    /// 当たり判定。ファイルが無ければ判定なし。
    func collision(_ id: Int) -> NiseHarunaCollision {
        for path in ["data/surface/surface\(id)s.dat", "data/surface\(id)s.dat"] {
            if let data = try? contents(of: path) { return NiseHarunaCollision(data: data) }
        }
        return NiseHarunaCollision()
    }
}
