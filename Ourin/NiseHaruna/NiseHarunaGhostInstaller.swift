import AppKit
import Foundation

/// 偽春菜期の配布物を、Ourin のゴーストとして起動できる形に取り込む。
///
/// 元のフォルダには手を付けない。ゴースト用のフォルダを新しく作り、その中に
/// - `niseharuna/`　　配布物の写し（暗号化されたまま）
/// - `ghost/master/`　Ourin が読む `descript.txt`
/// - `shell/master/`　復号したサーフェス画像と、当たり判定を書いた `surfaces.txt`
/// を置く。後の 2 つは写しから作り直せる派生物。
/// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §9
enum NiseHarunaGhostInstaller {
    /// ゴーストのフォルダの中で、配布物の写しを置く場所。
    static let distributionFolder = "niseharuna"
    /// `descript.txt` の `shiori` に書く目印。この名前のファイルは存在しない。
    static let moduleName = "niseharuna.dll"
    static let defaultDirectoryName = "niseharuna"

    enum InstallError: Error, Equatable {
        case notDistribution
        case alreadyInstalled(URL)
    }

    /// ゴーストのフォルダが取り込み済みの偽春菜なら、配布物の写しの場所を返す。
    static func distributionRoot(inGhost ghostURL: URL) -> URL? {
        let root = ghostURL.appendingPathComponent(distributionFolder, isDirectory: true)
        return NiseHarunaDistribution(root: root) == nil ? nil : root
    }

    /// `source`（`sakura.exe` のあるフォルダ）を `ghostsDirectory/<directoryName>` に取り込む。
    /// 同じ名前のフォルダが既にあれば上書きせず `alreadyInstalled` を投げる。
    @discardableResult
    static func install(from source: URL, intoGhostsDirectory ghostsDirectory: URL,
                        directoryName: String = defaultDirectoryName,
                        fileManager: FileManager = .default) throws -> URL {
        guard NiseHarunaDistribution(root: source, fileManager: fileManager) != nil else {
            throw InstallError.notDistribution
        }
        let ghostURL = ghostsDirectory.appendingPathComponent(directoryName, isDirectory: true)
        guard !fileManager.fileExists(atPath: ghostURL.path) else {
            throw InstallError.alreadyInstalled(ghostURL)
        }
        // 途中で失敗しても半端なゴーストを残さないよう、隣に作ってから名前を変える。
        let staging = ghostsDirectory.appendingPathComponent(".\(directoryName)-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try fileManager.copyItem(at: source, to: staging.appendingPathComponent(distributionFolder, isDirectory: true))
            try materialize(ghostURL: staging, fileManager: fileManager)
            try fileManager.moveItem(at: staging, to: ghostURL)
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
        return ghostURL
    }

    /// 配布物の写しから `ghost/master` と `shell/master` を作る（作り直しもできる）。
    static func materialize(ghostURL: URL, fileManager: FileManager = .default) throws {
        let root = ghostURL.appendingPathComponent(distributionFolder, isDirectory: true)
        guard let distribution = NiseHarunaDistribution(root: root, fileManager: fileManager) else {
            throw InstallError.notDistribution
        }
        let names = names(of: distribution)

        let master = ghostURL.appendingPathComponent("ghost/master", isDirectory: true)
        try fileManager.createDirectory(at: master, withIntermediateDirectories: true)
        try write([
            "charset,UTF-8",
            "type,ghost",
            "name,\(names.ghost)",
            "sakura.name,\(names.sakura)",
            "kero.name,\(names.kero)",
            "craftman,",
            "shiori,\(moduleName)",
        ], to: master.appendingPathComponent("descript.txt"))

        // シェルの設定がバルーンの幅を使うので、バルーンを先に置く。
        try materializeBalloon(distribution: distribution, ghostURL: ghostURL, fileManager: fileManager)

        let shell = ghostURL.appendingPathComponent("shell/master", isDirectory: true)
        try fileManager.createDirectory(at: shell, withIntermediateDirectories: true)
        var shellLines = [
            "charset,UTF-8",
            "type,shell",
            "name,master",
            // 元の画像はアルファを持たず、左上の画素の色が透過になる。
            "seriko.use_self_alpha,0",
        ]
        shellLines += balloonPlacement(distribution: distribution, ghostURL: ghostURL)
        try write(shellLines, to: shell.appendingPathComponent("descript.txt"))

        var definitions = ["charset,UTF-8", "", "descript", "{", "version,1", "}"]
        for id in distribution.surfaceIDs() {
            // 透過は表示側が行うので、復号しただけの PNG を置く。
            try distribution.surfacePNG(id).write(to: shell.appendingPathComponent("surface\(id).png"))
            let collision = distribution.collision(id)
            let regions = [("Head", collision.head), ("Face", collision.face), ("Bust", collision.bust)]
                .filter { $0.1 != NiseHarunaCollision.Rect() }
            guard !regions.isEmpty else { continue }
            definitions += ["", "surface\(id)", "{"]
            for (index, region) in regions.enumerated() {
                // 元の判定は 4 辺とも境界を含まない。Ourin は左上を含み右下を含まないので、左上を 1 画素詰める。
                let rect = region.1
                definitions.append("collision\(index),\(rect.left + 1),\(rect.top + 1),\(rect.right),\(rect.bottom),\(region.0)")
            }
            definitions.append("}")
        }
        try write(definitions, to: shell.appendingPathComponent("surfaces.txt"))
    }

    /// バルーンの絵をゴーストの `balloon/` に置く。
    /// phase 37.52 は `balloon/<名前>/` の平文の PNG（`classic` を優先）、phase 35 は `data/balloon*.dap`。
    /// 画像の名前は今のバルーンと同じ（`balloons0.png`、`balloonk0.png`、`arrow0.png` など）。
    private static func materializeBalloon(distribution: NiseHarunaDistribution, ghostURL: URL,
                                           fileManager: FileManager) throws {
        let target = ghostURL.appendingPathComponent("balloon", isDirectory: true)
        var images: [String: Data] = [:]
        var settings: [String: String] = [:]

        let skins = distribution.root.appendingPathComponent("balloon", isDirectory: true)
        let names = ((try? fileManager.contentsOfDirectory(atPath: skins.path)) ?? []).sorted()
        let preferred = names.filter { $0.lowercased() == "classic" } + names.filter { $0.lowercased() != "classic" }
        for name in preferred {
            let skin = skins.appendingPathComponent(name, isDirectory: true)
            let files = (try? fileManager.contentsOfDirectory(atPath: skin.path)) ?? []
            guard files.contains(where: { $0.lowercased() == "balloons0.png" }) else { continue }
            for file in files where file.lowercased().hasSuffix(".png") {
                images[file.lowercased()] = try Data(contentsOf: skin.appendingPathComponent(file))
            }
            if let data = try? Data(contentsOf: skin.appendingPathComponent("descript.txt")) {
                for line in NiseHarunaText.lines(data) {
                    let fields = line.split(separator: ",", maxSplits: 1).map(String.init)
                    if fields.count == 2 { settings[fields[0]] = fields[1].trimmingCharacters(in: .whitespaces) }
                }
            }
            break
        }
        if images.isEmpty {
            for stem in ["balloons0", "balloons1", "balloonk0", "balloonk1"] {
                if let data = try? distribution.contents(of: "data/\(stem).dap"), data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) {
                    images["\(stem).png"] = data
                }
            }
        }
        guard images["balloons0.png"] != nil else { return }

        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        for (name, data) in images { try data.write(to: target.appendingPathComponent(name)) }
        var lines = ["charset,UTF-8", "type,balloon", "name,\(self.names(of: distribution).ghost)"]
        // 当時の `fontcolor.*`・`shadowcolor.*` を今のキーに直す。文字の位置は今の既定値が当時の絵に合う。
        for (old, new) in [("fontcolor", "font.color"), ("shadowcolor", "font.shadowcolor")] {
            for channel in ["r", "g", "b"] {
                if let value = settings["\(old).\(channel)"], Int(value) != nil {
                    lines.append("\(new).\(channel),\(value)")
                }
            }
        }
        try write(lines, to: target.appendingPathComponent("descript.txt"))
    }

    /// 配布物の平文の `descript.txt`（`キー,値`）。なければ空。
    private static func descriptValues(of distribution: NiseHarunaDistribution) -> [String: String] {
        var values: [String: String] = [:]
        if let data = try? distribution.contents(of: "descript.txt", decoding: .plain) {
            for line in NiseHarunaText.lines(data) {
                let fields = line.split(separator: ",", maxSplits: 1).map(String.init)
                if fields.count == 2 { values[fields[0]] = fields[1].trimmingCharacters(in: .whitespaces) }
            }
        }
        return values
    }

    /// バルーンの位置を、元の本体の式に合わせてシェルの設定に直す。
    ///
    /// 元の本体（幅 320 の位置決め）：
    /// - 本体のバルーン：上端＝本体の上端＋`mbyoffset`。左に置くとき左端＝本体の左端＋`mbxoffset`−320、
    ///   右に置くとき左端＝本体の右端−`mbxoffset`。
    /// - 相方のバルーン：上端＝相方の下端−96−`mbuyoffset`。左右は本体と同じ式で `mbuxoffset`。
    ///
    /// Ourin のシェル設定は、左置きで「左端＝キャラクターの左端−バルーンの幅＋offsetxl」、
    /// 右置きで「左端＝キャラクターの右端−offsetxr」、「上端＝キャラクターの上端＋offsety」。
    private static func balloonPlacement(distribution: NiseHarunaDistribution, ghostURL: URL) -> [String] {
        let values = descriptValues(of: distribution)
        func number(_ key: String, _ fallback: Int) -> Int { values[key].flatMap(Int.init) ?? fallback }
        let mbx = number("mbxoffset", 20), mby = number("mbyoffset", 70)
        let mbux = number("mbuxoffset", -10), mbuy = number("mbuyoffset", 20)
        func width(_ name: String) -> Int? {
            let url = ghostURL.appendingPathComponent("balloon/\(name)")
            return NSImage(contentsOf: url)?.representations.first.map(\.pixelsWide)
        }
        let partnerHeight = (try? distribution.surfacePNG(10))
            .flatMap { NSBitmapImageRep(data: $0)?.pixelsHigh } ?? 128
        var lines = [
            "sakura.balloon.offsetxl,\(mbx - 320 + (width("balloons0.png") ?? 320))",
            "sakura.balloon.offsetxr,\(mbx)",
            "sakura.balloon.offsety,\(mby)",
        ]
        lines += [
            "kero.balloon.offsetxl,\(mbux - 320 + (width("balloonk0.png") ?? 320))",
            "kero.balloon.offsetxr,\(mbux)",
            "kero.balloon.offsety,\(partnerHeight - 96 - mbuy)",
        ]
        return lines
    }

    /// 名前。配布物に平文の `descript.txt` があればその値、なければ本体の既定値。
    static func names(of distribution: NiseHarunaDistribution) -> (ghost: String, sakura: String, kero: String) {
        let values = descriptValues(of: distribution)
        func clean(_ key: String, _ fallback: String) -> String {
            let value = (values[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty || value.contains(",") ? fallback : value
        }
        return (clean("name", "偽春菜"), clean("name2", "さくら"), clean("keroname", "うにゅう"))
    }

    private static func write(_ lines: [String], to url: URL) throws {
        try Data((lines.joined(separator: "\r\n") + "\r\n").utf8).write(to: url)
    }
}
