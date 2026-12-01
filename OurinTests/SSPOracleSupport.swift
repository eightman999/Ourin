import Foundation

/// CrossOver 上の SSP・公式 SHIORI DLL で実測した値（tools/ssp-oracle が生成）を読み込む。
///
/// fixture は OurinTests/Fixtures/ssp-oracle/ にあり、再生成の手順は tools/ssp-oracle/README.md にある。
/// `*_known_diffs.json` には、実測と Ourin の結果が食い違っていて未修正のケース ID を並べる。
/// テストはその ID を `withKnownIssue` で包むので、Ourin 側を直すと「既知の差分が起きなかった」
/// として失敗し、一覧から外すよう促す。
enum SSPOracle {
    static let fixtureDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/ssp-oracle", isDirectory: true)

    static func load<T: Decodable>(_ name: String, as type: T.Type) -> T {
        let url = fixtureDirectory.appendingPathComponent(name)
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            fatalError("SSP oracle fixture \(name) を読めません: \(error)")
        }
    }

    static func knownDiffs(_ name: String) -> Set<String> {
        let url = fixtureDirectory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }
}
