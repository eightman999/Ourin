import Foundation
import Testing
@testable import Ourin

/// SSP 2.9.41 がゴースト起動時（読み込みから OnFirstBoot まで）に栞へ送った要求を正解として、
/// Ourin のイベント仕様表（EventReferenceTable）と突き合わせる。
///
/// 記録は tools/ssp-oracle/sstp_oracle.py boot が作る boot_sequence.json。
/// 比べる観点（aspect）:
/// - `spec`: そのイベントが EventReferenceTable に定義されているか
/// - `referenceCount`: SSP が送った Reference の数と、仕様表の Reference の数が一致するか
///   （フォント一覧やインストール済み一覧など、環境で数が変わるものは比べない）
struct SSPOracleBootTests {
    struct Fixture: Decodable {
        let requests: [SSPOracleSSTPTests.Message]
    }

    struct BootEvent: Sendable, CustomTestStringConvertible {
        let method: String
        let id: String
        let referenceCount: Int
        var testDescription: String { "\(method) \(id)" }
    }

    struct Observation: Equatable, Codable {
        var spec: Bool
        var referenceCount: Int?
    }

    static let fixture = SSPOracle.load("boot_sequence.json", as: Fixture.self)
    static let knownDiffs = SSPOracle.knownDiffs("boot_oracle_known_diffs.json")

    /// 数が環境（フォント・インストール済みのもの・SSP の機能）で決まるイベント。
    static let variableLength: Set<String> = [
        "OnNotifyFontInfo", "capability", "installedsakuraname", "installedkeroname", "installedghostname",
        "installedballoonname", "installedheadlinename", "installedcalendarskinname", "installedcalendarpluginname",
        "installedplugin", "installedshellname", "ghostpathlist", "balloonpathlist", "headlinepathlist",
        "pluginpathlist", "calendarskinpathlist", "calendarpluginpathlist", "OnNotifyDressupInfo", "hwnd",
    ]

    /// 栞へ値を問い合わせる GET（version・name・sakura.defaultx 等）は、イベントではないので除く。
    static let events: [BootEvent] = {
        var seen = Set<String>()
        var result: [BootEvent] = []
        for request in fixture.requests {
            let method = request.startLine.split(separator: " ").first.map(String.init) ?? ""
            guard let id = request.value("ID") else { continue }
            guard method == "NOTIFY" || id.hasPrefix("On") else { continue }
            guard seen.insert(id).inserted else { continue }
            let count = request.headers.filter { ($0.first ?? nil)?.hasPrefix("Reference") == true }.count
            result.append(BootEvent(method: method, id: id, referenceCount: count))
        }
        return result
    }()

    @Test
    func fixtureEndsAtFirstBoot() {
        #expect(Self.events.count >= 40)
        #expect(Self.events.last?.id == "OnFirstBoot")
        let ids = Set(Self.events.map(\.id))
        for key in Self.knownDiffs {
            let parts = key.split(separator: "#").map(String.init)
            #expect(parts.count == 2 && ids.contains(parts[0]), "stale known diff: \(key)")
        }
    }

    @Test(arguments: SSPOracleBootTests.events)
    func eventIsDescribedLikeSSP(_ event: BootEvent) {
        let spec = EventReferenceTable.specs[event.id]
        let checkCount = !Self.variableLength.contains(event.id)
        let expected = Observation(spec: true, referenceCount: checkCount ? event.referenceCount : nil)
        let actual = Observation(spec: spec != nil, referenceCount: checkCount ? spec?.references.count : nil)
        SSPOracleDump.record(suite: "boot", id: event.id, expected: expected, actual: actual)

        compare(event, "spec", expected.spec, actual.spec)
        if checkCount, spec != nil {
            compare(event, "referenceCount", expected.referenceCount, actual.referenceCount)
        }
    }

    private func compare<T: Equatable>(_ event: BootEvent, _ aspect: String, _ expected: T, _ actual: T) {
        let key = "\(event.id)#\(aspect)"
        if Self.knownDiffs.contains(key) {
            withKnownIssue("SSP との既知の差分: \(key)") {
                #expect(actual == expected, "\(key)")
            }
        } else {
            #expect(actual == expected, "\(key)")
        }
    }
}
