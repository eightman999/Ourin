import Foundation
import Testing

/// 公式 YAYA（Tc608-6 の yaya.dll を CrossOver で実行）の戻り値を正解として、yaya_core の組み込み関数・構文を比べる。
///
/// ケースは tools/ssp-oracle/yaya_cases.txt にあり、`yaya_oracle.py record` で fixture を作り直せる。
/// 各ケースは補助関数の辞書と `Test` 関数だけを読み込んだ yaya_core で評価する。
struct SSPOracleYayaTests {
    struct Fixture: Decodable {
        struct Reference: Decodable {
            let product: String
            let sha256: String
        }
        let reference: Reference
        let support: String
        let cases: [OracleCase]
    }

    struct OracleCase: Decodable, Sendable, CustomTestStringConvertible {
        let id: String
        let category: String
        let body: String
        let expected: String?

        var testDescription: String { "\(category)/\(id)" }
    }

    static let fixture = SSPOracle.load("yaya_oracle.json", as: Fixture.self)
    static let knownDiffs = SSPOracle.knownDiffs("yaya_oracle_known_diffs.json")
    static let cases = fixture.cases.filter { $0.expected != nil }

    @Test
    func fixtureCoversEveryCategory() {
        let categories = Set(Self.cases.map(\.category))
        #expect(Self.cases.count >= 200)
        #expect(categories.isSuperset(of: ["string", "number", "array", "hash", "type", "re", "control", "json", "misc"]))
        // 既知の差分に、存在しないケース ID が残っていないこと。
        let ids = Set(Self.fixture.cases.map(\.id))
        #expect(Self.knownDiffs.subtracting(ids).isEmpty)
    }

    @Test(arguments: SSPOracleYayaTests.cases)
    func matchesOfficialYaya(_ oracle: OracleCase) throws {
        let expected = try #require(oracle.expected)
        let actual = try evaluate(oracle)
        if Self.knownDiffs.contains(oracle.id) {
            withKnownIssue("yaya_core と公式 YAYA の既知の差分: \(oracle.id)") {
                #expect(actual == expected, "body:\n\(oracle.body)")
            }
        } else {
            #expect(actual == expected, "body:\n\(oracle.body)")
        }
    }

    private func evaluate(_ oracle: OracleCase) throws -> String {
        let body = oracle.body
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : "\t" + $0 }
            .joined(separator: "\n")
        let dictionary = Self.fixture.support + "\nTest\n{\n" + body + "\n}\n"
        let core = try YayaCoreLineHarness(name: "Oracle", dictionary: dictionary)
        defer { core.close() }
        let loaded = try core.load()
        #expect(loaded["ok"] as? Bool == true)
        let response = try core.request(id: "Test")
        return response["value"] as? String ?? ""
    }
}
