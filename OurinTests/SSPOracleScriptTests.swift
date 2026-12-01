import Foundation
import Testing
@testable import Ourin

/// SSP が栞の応答スクリプトを実行したときに栞へ送った要求（OnTranslate と、\![raise] 等で起きるイベント）を正解として、
/// Ourin の表示前変換（GhostManager.translateForDisplay）とさくらスクリプトの解析結果を比べる。
///
/// 記録は sstp_oracle.json の category `script-to-shiori` のケースで、SSP 側では
/// SSTP の Event: OnOracleScript に対し、栞が Value にスクリプトを入れて返している。
///
/// 比べる観点（aspect）:
/// - `translateReference0`: OnTranslate の Reference0（変換前のスクリプト）
/// - `translateReferences`: OnTranslate の Reference1〜3（理由・元イベント・元 Reference）
/// - `events`: スクリプトの \![raise] / \![notify] / \![embed] / \![raiseother] / \![get,property] などで
///   栞へ届く要求（メソッド・ID・ReferenceN）
struct SSPOracleScriptTests {
    typealias OracleCase = SSPOracleSSTPTests.OracleCase

    /// このボトルの SSP のユーザー名設定（初回起動時の既定値）。%username の正解に使う。
    static let sspUserName = "crossover"
    static let triggerEvent = "OnOracleScript"

    static let cases = SSPOracleSSTPTests.fixture.cases.filter { $0.category == "script-to-shiori" }
    static let knownDiffs = SSPOracle.knownDiffs("script_oracle_known_diffs.json")

    struct Observation: Equatable, Codable {
        var translateReference0: String?
        var translateReferences: [String]
        var events: [String]
    }

    @Test
    func fixtureHasScriptCases() {
        #expect(Self.cases.count >= 20)
        let ids = Set(Self.cases.map(\.id))
        for key in Self.knownDiffs {
            let parts = key.split(separator: "#").map(String.init)
            #expect(parts.count == 2 && ids.contains(parts[0]), "stale known diff: \(key)")
        }
    }

    @Test(arguments: SSPOracleScriptTests.cases)
    @MainActor
    func matchesSSPScriptExecution(_ oracle: OracleCase) throws {
        let script = try #require(Self.script(of: oracle))
        let expected = Self.normalize(oracle.id, Self.expectedObservation(oracle))
        let actual = Self.normalize(oracle.id, Self.ourinObservation(script: script))
        SSPOracleDump.record(suite: "script", id: oracle.id, expected: expected, actual: actual)

        compare(oracle, "translateReference0", expected.translateReference0, actual.translateReference0)
        compare(oracle, "translateReferences", expected.translateReferences, actual.translateReferences)
        compare(oracle, "events", expected.events, actual.events)
    }

    private func compare<T: Equatable>(_ oracle: OracleCase, _ aspect: String, _ expected: T, _ actual: T) {
        let key = "\(oracle.id)#\(aspect)"
        if Self.environmentDependent.contains(key) { return }
        let script = Self.script(of: oracle) ?? ""
        if Self.knownDiffs.contains(key) {
            withKnownIssue("SSP との既知の差分: \(key)") {
                #expect(actual == expected, "\(key)\nscript: \(script)")
            }
        } else {
            #expect(actual == expected, "\(key)\nscript: \(script)")
        }
    }

    /// 栞が返したスクリプト（OnOracleScript の Value）。
    static func script(of oracle: OracleCase) -> String? {
        guard let wire = oracle.shioriResponses[triggerEvent] else { return nil }
        for line in wire.components(separatedBy: "\r\n") where line.hasPrefix("Value: ") {
            return String(line.dropFirst("Value: ".count))
        }
        return nil
    }

    // MARK: - SSP 側

    static func expectedObservation(_ oracle: OracleCase) -> Observation {
        let requests = oracle.shioriRequests.filter { $0.value("ID") != triggerEvent }
        let translate = requests.first { $0.value("ID") == "OnTranslate" }
        let events = requests.filter { $0.value("ID") != "OnTranslate" }.map { request -> String in
            let method = request.startLine.split(separator: " ").first.map(String.init) ?? ""
            return describe(method: method, event: request.value("ID") ?? "", references: denseReferences(request))
        }
        return Observation(
            translateReference0: translate?.value("Reference0"),
            translateReferences: (1...3).map { translate?.value("Reference\($0)") ?? "" },
            events: events
        )
    }

    static func denseReferences(_ request: SSPOracleSSTPTests.Message) -> [String] {
        var refs: [Int: String] = [:]
        for pair in request.headers where pair.count == 2 {
            guard let key = pair[0], key.hasPrefix("Reference"), let index = Int(key.dropFirst("Reference".count)),
                  let value = pair[1] else { continue }
            refs[index] = value
        }
        guard let maxIndex = refs.keys.max() else { return [] }
        return (0...maxIndex).map { refs[$0] ?? "" }
    }

    static func describe(method: String, event: String, references: [String]) -> String {
        ([method + " " + event] + references).joined(separator: " | ")
    }

    // MARK: - Ourin 側

    @MainActor
    static func ourinObservation(script: String) -> Observation {
        let manager = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-ssp-oracle-script"))
        let runtime = TranslateCapturingRuntime()
        manager.shioriRuntime = runtime
        defer {
            manager.shioriRuntime = nil
            manager.shutdown()
        }
        let config = GhostConfiguration(name: "OracleGhost", sakuraName: "Oracle", keroName: "OracleKero")
        manager.ghostConfig = config
        manager.applyCharacterNames(from: config)
        manager.sakuraEngine.envExpander.username = sspUserName

        let translated = manager.translateForDisplay(script, context: .init(eventID: triggerEvent))
        let translate = runtime.requests.first { $0.id == "OnTranslate" }
        let translateReferences = (1...3).map { translate?.headers["Reference\($0)"] ?? "" }

        var events: [String] = []
        for token in manager.sakuraEngine.parse(script: translated, expandEnvironment: false) {
            guard case let .command(name, args) = token, name == "!", let first = args.first?.lowercased() else { continue }
            switch first {
            case "raise", "embed":
                if args.count >= 2 { events.append(describe(method: "GET", event: args[1], references: Array(args.dropFirst(2)))) }
            case "notify":
                if args.count >= 2 { events.append(describe(method: "NOTIFY", event: args[1], references: Array(args.dropFirst(2)))) }
            case "raiseother":
                // 自分自身（OracleGhost）宛てだけを扱う。
                if args.count >= 3 { events.append(describe(method: "GET", event: args[2], references: Array(args.dropFirst(3)))) }
            case "timerraise":
                // 間隔 0 は解除なので何も送らない。
                if args.count >= 4, (Int(args[1]) ?? 0) > 0 {
                    events.append(describe(method: "GET", event: args[3], references: Array(args.dropFirst(4))))
                }
            case "get":
                if args.count >= 4, args[1].lowercased() == "property" {
                    let values = args.dropFirst(3).map { manager.sakuraEngine.propertyManager.get($0) ?? "" }
                    events.append(describe(method: "GET", event: args[2], references: Array(values)))
                }
            default:
                continue
            }
        }
        return Observation(
            translateReference0: translate?.refs.first,
            translateReferences: translateReferences,
            events: events
        )
    }

    /// 時刻・画面の大きさ・無作為な単語など、環境で変わる値は形だけを比べる（数字の並びは 9 1 文字にまとめる）。
    static func normalize(_ id: String, _ observation: Observation) -> Observation {
        var result = observation
        let digitsToNine = { (s: String) in s.replacingOccurrences(of: "[0-9]+", with: "9", options: .regularExpression) }
        if id.hasPrefix("property_") {
            // プロパティの値は環境（パス・時刻・画面）で変わるため、値があるかどうかだけを比べる。
            result.events = result.events.map { event in
                event.components(separatedBy: " | ").enumerated()
                    .map { $0.offset == 0 ? $0.element : ($0.element.isEmpty ? "(empty)" : "(value)") }
                    .joined(separator: " | ")
            }
            result.translateReference0 = nil
            return result
        }
        switch id {
        case "raise_env_time_shapes", "raise_env_screen", "raise_env_exh",
             "env_text_time_shapes", "env_text_screen", "env_text_exh":
            result.events = result.events.map(digitsToNine)
            result.translateReference0 = result.translateReference0.map(digitsToNine)
        case "raise_env_ms_and_lastword":
            result.events = result.events.map { event in
                event.components(separatedBy: " | ").enumerated()
                    .map { $0.offset == 0 || $0.element.hasPrefix("%") ? $0.element : ($0.element.isEmpty ? "" : "*") }
                    .joined(separator: " | ")
            }
            result.translateReference0 = nil
        case "env_text_lastword":
            // [単語] の中身は無作為なので、% で始まる（展開されなかった）か、値があるかだけを残す。
            result.translateReference0 = result.translateReference0.map { text in
                text.replacingOccurrences(of: "\\[([^%\\]][^\\]]*)\\]", with: "[*]", options: .regularExpression)
            }
        default:
            break
        }
        return result
    }

    /// テスト環境では比べられない観点。GhostManager が実際のゴーストを読み込んでいないため、
    /// currentghost 系のプロパティや現在のゴースト名が SSP（OracleGhost）と同じにならない。
    /// raiseother_self は、Ourin が自分自身宛ての raiseother をどう扱うかをこのテストでは再現していない。
    static let environmentDependent: Set<String> = [
        "get_property_tag#events", "property_currentghost#events", "property_scope#events", "property_lists#events",
        "raise_env_property#translateReference0", "env_text_property#translateReference0", "raiseother_self#events",
    ]
}

/// OnTranslate などの要求を記録し、どれにも 204 を返すランタイム（変換しない栞）。
final class TranslateCapturingRuntime: GhostShioriRuntime {
    struct Request {
        let method: String
        let id: String
        let headers: [String: String]
        let refs: [String]
    }

    let kind: ShioriRuntimeKind = .native
    var isLoaded = true
    var resourceManager: ResourceManager?
    private(set) var requests: [Request] = []

    func load(context: ShioriRuntimeLoadContext) -> Bool { true }

    func request(method: String, id: String, headers: [String: String], refs: [String], timeout: TimeInterval) -> ShioriRuntimeResponse? {
        requests.append(Request(method: method, id: id, headers: headers, refs: refs))
        return .init(ok: true, status: 204)
    }

    func unload() { isLoaded = false }
}
