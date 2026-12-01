import Foundation
import Testing
@testable import Ourin

/// CrossOver 上の SSP 2.9.41 に送った SSTP 要求と、その応答・SSP が栞へ送った SHIORI 要求を正解として、
/// 同じ要求を Ourin の受信経路（文字コード判定 → SSTPParser → SSTPDispatcher）に通して比べる。
///
/// 記録は tools/ssp-oracle/sstp_oracle.py が作る。SSP 側の栞は、ケースが指定した SHIORI 応答を返す
/// 検証用 DLL（oracle_shiori.dll）で、Ourin 側でも同じ応答を返す偽の SHIORI を差し込む。
///
/// 比べる観点（aspect）:
/// - `status`: SSTP 応答のステータスコード（応答が無ければ nil）
/// - `script`: SSTP 応答の Script ヘッダ
/// - `headers`: SSTP 応答のその他のヘッダ（Charset・Script と Ourin 独自の X-UKATEC-Spec を除く）
/// - `shioriEventIDs`: 栞へ届いた要求の ID の並び
/// - `shioriMethods`: 栞へ届いた要求のメソッド（GET／NOTIFY）の並び
/// - `shioriReferences`: 最初の要求の ReferenceN
/// - `shioriSecurityLevel`: 最初の要求の SecurityLevel
/// - `shioriOtherHeaders`: 最初の要求の Sender・SecurityOrigin・SenderType・X-SSTP-PassThru-*
///
/// 比べる観点は Fixtures/ssp-oracle/sstp_oracle_aspects.json で決める（tools/ssp-oracle/known_diffs.py も同じものを読む）。
///
/// スクリプト経由で栞へ届くケース（category `script-to-shiori`）は SSP がスクリプトを実行した結果なので、
/// このスイートでは SSTP 応答だけを比べ、栞への要求は SSPOracleScriptTests で比べる。
@Suite(.serialized, .eventBridgeIsolated)
struct SSPOracleSSTPTests {
    struct Fixture: Decodable {
        let cases: [OracleCase]
    }

    struct Message: Decodable, Sendable {
        let startLine: String
        let headers: [[String?]]

        func values(_ name: String) -> [String] {
            headers.compactMap { pair in
                guard pair.count == 2, let key = pair[0], let value = pair[1],
                      key.caseInsensitiveCompare(name) == .orderedSame else { return nil }
                return value
            }
        }

        func value(_ name: String) -> String? { values(name).first }
    }

    struct OracleCase: Decodable, Sendable, CustomTestStringConvertible {
        let id: String
        let category: String
        let request: String
        let requestEncoding: String
        let shioriResponses: [String: String]
        let sstpResponse: Message
        let sstpResponseRaw: String
        let shioriRequests: [Message]

        var testDescription: String { "\(category)/\(id)" }
    }

    /// 比較用に正規化した観測結果。
    struct Observation: Equatable, Codable {
        var status: Int?
        var script: String?
        var headers: [String: String]
        var shioriEventIDs: [String]
        var shioriMethods: [String]
        var shioriReferences: [String: String]
        var shioriSecurityLevel: String?
        var shioriOtherHeaders: [String: String]

        init(status: Int?, script: String?, headers: [String: String],
             shioriEvents: [(method: String, id: String)], shioriReferences: [String: String],
             shioriHeaders: [String: String]) {
            self.status = status
            self.script = script
            self.headers = headers
            self.shioriEventIDs = shioriEvents.map { $0.id }
            self.shioriMethods = shioriEvents.map { $0.method }
            self.shioriReferences = shioriReferences
            self.shioriSecurityLevel = shioriHeaders.first { $0.key.caseInsensitiveCompare("SecurityLevel") == .orderedSame }?.value
            self.shioriOtherHeaders = shioriHeaders.filter { $0.key.caseInsensitiveCompare("SecurityLevel") != .orderedSame }
        }
    }

    struct AspectConfig: Decodable {
        let compared: [String]
    }

    static let aspects = SSPOracle.load("sstp_oracle_aspects.json", as: AspectConfig.self).compared
    static let allAspects: Set<String> = [
        "status", "script", "headers", "shioriEventIDs", "shioriMethods", "shioriReferences",
        "shioriSecurityLevel", "shioriOtherHeaders",
    ]
    /// 栞への要求の観点。script-to-shiori のケースでは比べない。
    static let shioriAspects: Set<String> = [
        "shioriEventIDs", "shioriMethods", "shioriReferences", "shioriSecurityLevel", "shioriOtherHeaders",
    ]

    static let fixture = SSPOracle.load("sstp_oracle.json", as: Fixture.self)
    static let knownDiffs = SSPOracle.knownDiffs("sstp_oracle_known_diffs.json")
    static let cases = fixture.cases

    @Test
    func fixtureCoversEveryCategory() {
        let categories = Set(Self.cases.map(\.category))
        #expect(Self.cases.count >= 100)
        #expect(categories.isSuperset(of: [
            "version", "malformed", "sender", "send", "notify", "shiori-status", "shiori-headers",
            "passthru", "security", "charset", "option", "ifghost", "receiver", "execute", "communicate",
        ]))
        let aspects = Set(Self.aspects)
        #expect(aspects.isSubset(of: Self.allAspects))
        let ids = Set(Self.cases.map(\.id))
        for key in Self.knownDiffs {
            let parts = key.split(separator: "#").map(String.init)
            #expect(parts.count == 2 && ids.contains(parts[0]) && aspects.contains(parts[1]), "stale known diff: \(key)")
        }
    }

    @Test(arguments: SSPOracleSSTPTests.cases)
    func matchesSSP(_ oracle: OracleCase) {
        let expected = Self.expectedObservation(oracle)
        let actual = Self.ourinObservation(oracle)
        SSPOracleDump.record(suite: "sstp", id: oracle.id, expected: expected, actual: actual)

        for aspect in Self.aspects {
            if oracle.category == "script-to-shiori", Self.shioriAspects.contains(aspect) { continue }
            switch aspect {
            case "status": compare(oracle, aspect, expected.status, actual.status)
            case "script": compare(oracle, aspect, expected.script, actual.script)
            case "headers": compare(oracle, aspect, expected.headers, actual.headers)
            case "shioriEventIDs": compare(oracle, aspect, expected.shioriEventIDs, actual.shioriEventIDs)
            case "shioriMethods": compare(oracle, aspect, expected.shioriMethods, actual.shioriMethods)
            case "shioriReferences": compare(oracle, aspect, expected.shioriReferences, actual.shioriReferences)
            case "shioriSecurityLevel": compare(oracle, aspect, expected.shioriSecurityLevel, actual.shioriSecurityLevel)
            case "shioriOtherHeaders": compare(oracle, aspect, expected.shioriOtherHeaders, actual.shioriOtherHeaders)
            default: Issue.record("unknown aspect: \(aspect)")
            }
        }
    }

    /// テスト環境では現在のゴースト名が Oracle にならない（GhostManager が動いていない）ため比べられない観点。
    /// IfGhost が一致しない場合の振る舞いは ifghost_no_match_* で比べている。
    static let identityDependent: Set<String> = ["ifghost_match#script", "ifghost_sakura_only#script"]

    private func compare<T: Equatable>(_ oracle: OracleCase, _ aspect: String, _ expected: T, _ actual: T) {
        let key = "\(oracle.id)#\(aspect)"
        if Self.identityDependent.contains(key) { return }
        let comment: Comment = "\(key)\nrequest:\n\(oracle.request)\nSSP response:\n\(oracle.sstpResponseRaw)"
        if Self.knownDiffs.contains(key) {
            withKnownIssue("SSP との既知の差分: \(key)") {
                #expect(actual == expected, comment)
            }
        } else {
            #expect(actual == expected, comment)
        }
    }

    // MARK: - SSP 側（記録）

    static func expectedObservation(_ oracle: OracleCase) -> Observation {
        let response = oracle.sstpResponse
        let status: Int? = {
            let parts = response.startLine.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            return Int(parts[1])
        }()
        // OnTranslate は表示直前の変換で、Ourin ではゴーストの再生処理（このテストの範囲外）が送る。
        // SSTP 受付の比較からは除き、SSPOracleScriptTests で参照値を比べる。
        let requests = oracle.shioriRequests.filter { $0.value("ID") != "OnTranslate" }
        let firstEventRequest = requests.first
        return Observation(
            status: status,
            script: response.value("Script"),
            headers: responseHeaders(response.headers.compactMap { pair in
                guard pair.count == 2, let key = pair[0], let value = pair[1] else { return nil }
                return (key, value)
            }),
            shioriEvents: requests.map { request in
                let method = request.startLine.split(separator: " ").first.map(String.init) ?? ""
                return (method: method, id: request.value("ID") ?? "")
            },
            shioriReferences: firstEventRequest.map { request in
                var refs: [String: String] = [:]
                for pair in request.headers where pair.count == 2 {
                    if let key = pair[0], key.hasPrefix("Reference"), let value = pair[1] {
                        refs[key] = value
                    }
                }
                return refs
            } ?? [:],
            shioriHeaders: firstEventRequest.map { request in
                selectedShioriHeaders(request.headers.compactMap { pair in
                    guard pair.count == 2, let key = pair[0], let value = pair[1] else { return nil }
                    return (key, value)
                })
            } ?? [:]
        )
    }

    // MARK: - Ourin 側

    static func ourinObservation(_ oracle: OracleCase) -> Observation {
        GhostRegistry.shared.clear()
        SSTPOwnershipRegistry.shared.removeAll()
        SstpSessionStore.shared.reset()
        ShioriStatusStore.shared.reset(to: "online")

        let encoding: String.Encoding = switch oracle.requestEncoding {
        case "cp932": .shiftJIS
        case "euc_jp": .japaneseEUC
        default: .utf8
        }
        let data = oracle.request.data(using: encoding) ?? Data(oracle.request.utf8)
        let bridge = RecordingShioriBridge(responses: oracle.shioriResponses)
        let none = Observation(status: nil, script: nil, headers: [:], shioriEvents: [], shioriReferences: [:], shioriHeaders: [:])

        // SstpTcpServer: CRLF CRLF が揃うまで読み続ける（揃わなければ応答しない）。
        guard data.range(of: Data([13, 10, 13, 10])) != nil else { return none }
        guard let text = EncodingNormalizer.decode(data, charset: EncodingAdapter.declaredCharset(in: data)) else {
            return none
        }
        // OurinExternalServer.handleRaw と同じ前処理。
        let request = SSTPParser.parseRequest(text: text)
        let wire: String
        if request.method.isEmpty {
            wire = SSTPResponse(version: "SSTP/1.4", statusCode: 400).toWireFormat()
        } else {
            let registry = FakeSstpRoutingRegistry()
            registry.ghostNames = ["OracleGhost", "Oracle", "OracleKero"]
            wire = SSTPDispatcher.dispatchExternal(
                request: request,
                securityLocalOnly: true,
                origin: request.headerValue("SecurityOrigin"),
                host: SpySstpDispatcherHost(),
                bridge: bridge,
                routingRegistry: registry,
                breakPolicy: FakeSstpBreakPolicy(busy: false, shouldSucceed: true)
            )
        }

        let head = wire.components(separatedBy: "\r\n\r\n").first ?? wire
        let lines = head.components(separatedBy: "\r\n")
        let statusParts = (lines.first ?? "").split(separator: " ")
        var pairs: [(String, String)] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon])
            var value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
            pairs.append((key, value))
        }
        let calls = bridge.calls.filter { $0.event != "OnTranslate" }
        return Observation(
            status: statusParts.count >= 2 ? Int(statusParts[1]) : nil,
            script: pairs.first { $0.0.caseInsensitiveCompare("Script") == .orderedSame }?.1,
            headers: responseHeaders(pairs),
            shioriEvents: calls.map { (method: $0.method, id: $0.event) },
            shioriReferences: calls.first.map(referenceMap) ?? [:],
            shioriHeaders: calls.first.map { selectedShioriHeaders($0.headers.map { ($0.key, $0.value) }) } ?? [:]
        )
    }

    /// Ourin が栞へ渡す ReferenceN。配列の添字に加え、欠番を保つためのヘッダ（ReferenceN）も反映する。
    static func referenceMap(_ call: RecordingShioriBridge.Call) -> [String: String] {
        var refs: [String: String] = [:]
        for (index, value) in call.references.enumerated() {
            refs["Reference\(index)"] = value
        }
        for (key, value) in call.headers where key.hasPrefix("Reference") {
            refs[key] = value
        }
        return refs
    }

    static func responseHeaders(_ pairs: [(String, String)]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in pairs {
            let lower = key.lowercased()
            if lower == "charset" || lower == "script" || lower == "x-ukatec-spec" { continue }
            result[key] = value
        }
        return result
    }

    static func selectedShioriHeaders(_ pairs: [(String, String)]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in pairs {
            let lower = key.lowercased()
            if ["sender", "securitylevel", "securityorigin", "sendertype"].contains(lower)
                || lower.hasPrefix("x-sstp-passthru-") {
                result[key] = value
            }
        }
        return result
    }
}

/// 栞へ届いた要求を記録し、イベント ID ごとに決めた SHIORI 応答を返す偽のブリッジ。
/// 決めていないイベントには、検証用 DLL と同じ 204 No Content を返す。
final class RecordingShioriBridge: ShioriBridge, @unchecked Sendable {
    struct Call {
        let event: String
        let references: [String]
        let headers: [String: String]
        let method: String
    }

    private let lock = NSLock()
    private let responses: [String: String]
    private var storedCalls: [Call] = []

    init(responses: [String: String]) {
        self.responses = responses
    }

    var calls: [Call] { lock.withLock { storedCalls } }

    func handleResponse(event: String, references: [String], headers: [String: String], method: String) -> String {
        lock.withLock {
            storedCalls.append(Call(event: event, references: references, headers: headers, method: method))
        }
        return responses[event] ?? "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\nSender: oracle\r\n\r\n"
    }
}

/// 環境変数 OURIN_ORACLE_DUMP にディレクトリを指定すると、各ケースの正解と Ourin の観測を JSON で書き出す。
/// tools/ssp-oracle/known_diffs.py が既知の差分一覧を作るのに使う。
enum SSPOracleDump {
    struct Entry<V: Encodable>: Encodable {
        let id: String
        let expected: V
        let actual: V
    }

    static func record<T: Encodable>(suite: String, id: String, expected: T, actual: T) {
        guard let dir = ProcessInfo.processInfo.environment["OURIN_ORACLE_DUMP"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(suite, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(Entry(id: id, expected: expected, actual: actual)) {
            try? data.write(to: url.appendingPathComponent("\(id).json"))
        }
    }
}
