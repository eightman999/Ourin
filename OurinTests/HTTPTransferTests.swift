import Foundation
import Testing
@testable import Ourin

private final class TransferRuntime: GhostShioriRuntime {
    let kind: ShioriRuntimeKind = .native
    var isLoaded = true
    var resourceManager: ResourceManager?
    var events: [(id: String, refs: [String])] = []
    var ids: [String] { events.map(\.id) }

    func load(context: ShioriRuntimeLoadContext) -> Bool { true }

    func request(method: String, id: String, headers: [String: String], refs: [String],
                 timeout: TimeInterval) -> ShioriRuntimeResponse? {
        events.append((id, refs))
        return .init(ok: true, status: 204)
    }

    func unload() { isLoaded = false }
}

@MainActor
private final class TransferTest {
    let server: LoopbackTransferServer
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let ghost: GhostManager
    let runtime = TransferRuntime()
    var http: String { server.http }
    var ws: String { server.ws }

    init() async throws {
        server = try LoopbackTransferServer()
        ghost = GhostManager(ghostURL: root)
        ghost.shioriRuntime = runtime
        try await server.start()
    }

    func stop() {
        ghost.shutdown()
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    func wait(until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("Missing transfer callback, got \(runtime.ids)")
        throw URLError(.timedOut)
    }

    func received(_ name: String) async throws -> [String] {
        try await wait { self.runtime.ids.contains(name) }
        return try #require(runtime.events.last(where: { $0.id == name })?.refs)
    }
}

private func entries(_ fields: [String]) throws -> [String: String] {
    var result: [String: String] = [:]
    for field in fields.dropFirst(2) {
        let pair = field.components(separatedBy: "\u{1}")
        try #require(pair.count == 2)
        #expect(result[pair[0]] == nil)
        #expect(pair[1].rangeOfCharacter(from: .newlines) == nil)
        result[pair[0]] = pair[1]
    }
    return result
}

@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct HTTPTransferTests {
    @Test func externalScriptsCannotUseGhostTransfers() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = test.http + "/end"
        let commands = [
            "execute,http-get,\(url),--file=out", "execute,rss-get,\(url)",
            "execute,ical-post,\(url)", "execute,websocket,\(test.ws)/socket",
            "open,http,\(url)", "open,send,\(url),test", "update,http,\(url)"
        ]
        let script = commands.map { "\\![\($0)]" }.joined() + #"\![raise,OnExternalDone]"#
        test.ghost.runTranslatedScript(script, security: .external())
        _ = try await test.received("OnExternalDone")
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(test.server.requests.isEmpty)
        #expect(test.ghost.httpRequestRunners.isEmpty)
        #expect(test.ghost.webSockets.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: test.ghost.httpParameterRoot().appendingPathComponent("var/out").path))
    }

    @Test func boundedMemoryDoesNotReturnPartialDataOrCreateFiles() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        test.ghost.executeHTTP(subcommand: "http-get", params: [test.http + "/large", "--nofile", "--info", "--sync=OnLimit"])
        let refs = try await test.received("OnLimitFailure")
        #expect(refs[3].isEmpty && refs[4] == "fileio")
        #expect(test.runtime.ids == ["OnExecuteHTTPInfo", "OnLimitFailure"])
        #expect(test.ghost.pendingHTTPWaits.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: test.ghost.httpParameterRoot().appendingPathComponent("var").path))
    }

    @Test func encodedParametersReachThePeerInTheRequestedCharset() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let address = test.http + "/post"
        test.ghost.executeHTTP(subcommand: "http-post", params: [
            address, "--param-charset=Shift_JIS", "--param=a=1&b=あ", "--param=c=表 ソ&+", "--nofile"
        ])
        _ = try await test.received("OnExecuteHTTPComplete")
        let first = try #require(test.server.requests.first)
        #expect(first.hasSuffix("\r\n\r\na=1&b=%82%A0&c=%95%5C%20%83%5C%26%2B"))
        #expect(first.localizedCaseInsensitiveContains("application/x-www-form-urlencoded; charset=Shift_JIS"))
        test.ghost.executeHTTP(subcommand: "http-get", params: [
            address + "?x=y", "--param-charset=EUC-JP", "--param=q=あ", "--async=OnEUC", "--nofile"
        ])
        _ = try await test.received("OnEUC")
        #expect(test.server.requests.last?.hasPrefix("GET /post?x=y&q=%A4%A2 HTTP/") == true)
        let root = test.ghost.httpParameterRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("form.txt")
        try Data("text=%82%A0&y=%2B\r\n".utf8).write(to: input)
        test.ghost.executeHTTP(subcommand: "http-get", params: [
            address, "--param-input-file=form.txt", "--async=OnRaw", "--nofile"
        ])
        _ = try await test.received("OnRaw")
        #expect(test.server.requests.last?.hasPrefix("GET /post?text=%82%A0&y=%2B HTTP/") == true)
        for bad in ["x=%", "x=%0?", "x=abc#def", "x=a b"] {
            try Data(bad.utf8).write(to: input)
            test.runtime.events.removeAll()
            test.ghost.executeHTTP(subcommand: "http-get", params: [
                address, "--param-input-file=form.txt", "--info", "--sync=OnInvalid", "--nofile"
            ])
            let refs = try await test.received("OnInvalidFailure")
            #expect(refs[4] == "paramerror")
            #expect(test.runtime.ids == ["OnInvalidFailure"])
        }
        #expect(test.server.requests.count == 3)
    }

    @Test func multipartUsesRealDelimitersAndPreservesPreassembledBytes() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let type = "--content-type=multipart/form-data"
        let address = test.http + "/post"
        test.ghost.executeHTTP(subcommand: "http-post", params: [
            address, type, "--param=field=body=1", "--param=message=桜", "--nofile"
        ])
        _ = try await test.received("OnExecuteHTTPComplete")
        let raw = try #require(test.server.requests.first)
        let marker = try #require(raw.range(of: "multipart/form-data; boundary="))
        let delim = try #require(raw[marker.upperBound...].components(separatedBy: "\r\n").first)
        #expect(!delim.isEmpty)
        let form = ["--\(delim)", "Content-Disposition: form-data; name=\"field\"", "", "body=1",
                    "--\(delim)", "Content-Disposition: form-data; name=\"message\"", "", "桜",
                    "--\(delim)--", ""].joined(separator: "\r\n")
        #expect(raw.hasSuffix("\r\n\r\n" + form))
        let root = test.ghost.httpParameterRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("body")
        let url = try #require(URL(string: address))
        let options = [type, "--param-input-file=body"]
        let payload = Data("--frame-01\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\n".utf8)
            + Data([0x00, 0xff, 0x0d]) + Data("\r\n--frame-01--\r\n".utf8)
        try payload.write(to: input)
        let request = try #require(test.ghost.makeHTTPRequest(
            url: url, method: "POST", options: .init(arguments: options, parameterRoot: root)))
        #expect(request.httpBody == payload)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=frame-01")
        for bad in ["", "--\r\n", "--bad\nHeader\r\n", "--" + String(repeating: "a", count: 71) + "\r\n"] {
            try Data(bad.utf8).write(to: input)
            #expect(test.ghost.makeHTTPRequest(
                url: url, method: "POST", options: .init(arguments: options, parameterRoot: root)) == nil)
        }
    }

    @Test func optionsErrorsAndSafePaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown(); try? FileManager.default.removeItem(at: root) }
        let base = manager.httpParameterRoot()
        let url = URL(string: "http://127.0.0.1/example")!
        let options = GhostManager.HTTPCommandOptions(arguments: [
            "--sync=OnOld", "--async=token", "--info", "--http3", "--keep-error-body", "--timeout=nan",
            "--header=Bad: x\r\nInjected: 1", "--websocket-protocol=ua"
        ])
        #expect(options.info && options.http3 && options.keepErrorBody)
        #expect(!options.waitForCompletion && options.asyncID == "token")
        #expect(options.headers.isEmpty)
        #expect(options.customEventID == nil)
        #expect(options.webSocketProtocol == "ua")
        #expect(options.timeout == nil)
        let request = try #require(manager.makeHTTPRequest(url: url, method: "GET", options: options))
        if #available(macOS 11.3, *) { #expect(!request.assumesHTTP3Capable) }
        for name in ["/tmp/foo", "..", "../out", "..\\out", "child/../../../out", "test\nname"] {
            #expect(manager.httpOutputURL(fileName: name, sourceURL: url) == nil)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try Data("test".utf8).write(to: root.appendingPathComponent("input"))
        try fm.createSymbolicLink(at: base.appendingPathComponent("var"), withDestinationURL: root)
        let bad = GhostManager.HTTPCommandOptions(arguments: ["--param-input-file=var/input"], parameterRoot: base)
        #expect(bad.parameterInputFileError == "path_outside_ghost")
        #expect(bad.parameterInputData == nil)
        #expect(manager.httpOutputURL(fileName: "input", sourceURL: url) == nil)
    }

    @Test func noBodyAndSuccessExceptions() {
        for code in [200, 202, 203] {
            #expect(GhostManager.retainBody(method: "GET", status: code, keepError: false))
        }
        for code in [100, 204, 301, 304, 307, 401] {
            #expect(!GhostManager.retainBody(method: "POST", status: code, keepError: true))
        }
        for code in [201, 206, 404, 500] {
            #expect(!GhostManager.retainBody(method: "GET", status: code, keepError: false))
            #expect(GhostManager.retainBody(method: "GET", status: code, keepError: true))
            #expect(!GhostManager.retainBody(method: "HEAD", status: code, keepError: true))
        }
    }

    @Test func infoUsesFinalURLNoCredentialsAndFixedNames() throws {
        var info = HTTPTransferInfo(originalURL: URL(string: "https://example.invalid/start")!)
        info.redirects = [URL(string: "https://example.invalid/middle")!, URL(string: "https://user:pass@example.invalid/end")!]
        info.error = URLError(.serverCertificateUntrusted)
        info.finished = info.started.addingTimeInterval(0.187)
        let ssl = try #require(info.sslReferences(id: "OnDemo"))
        #expect(ssl.count == 10)
        #expect(ssl[2] == "sslverify")
        let values = try entries(info.references(id: "OnDemo", method: "GET"))
        #expect(values["num_redirects"] == "2")
        #expect(values["url_effective"] == "https://example.invalid/end")
        #expect(values["redirect_url_2"] == values["url_effective"])
        #expect(values["time_total"] == "0.187")
        #expect(values["errormsg"]?.contains("certificate") == true)
        #expect(values["response_code"] == nil)
        info.redirects.append(URL(string: "http://example.invalid/end")!)
        #expect(info.sslReferences(id: "OnDemo") == nil)
        for kind in [HTTPCommandKind.http, .iCal, .rss, .webSocket] {
            let id = kind.event("Info", "OnDemo")
            #expect(id == kind.event("Info", nil))
            #expect(EventID(rawValue: id) != nil)
            #expect(EventReferenceTable.specs[kind.event("SSLInfo", "OnDemo")]?.references.count == 10)
        }
    }

    @Test func streamHandlesFragmentedUTF8ShiftJISAndSSE() throws {
        for encoding in [String.Encoding.utf8, .shiftJIS] {
            let stream = HTTPStreamDecoder(encoding: encoding, format: nil)
            let bytes = try #require("一\r\n二".data(using: encoding))
            let output = bytes.flatMap { stream.consume(Data([$0]), mimeType: nil) } + stream.finish()
            #expect(output.joined() == "一\r\n二")
        }
        let decoder = HTTPStreamDecoder(encoding: .utf8, format: nil)
        let bytes = ":ping\r\nevent: type\r\ndata: 一\r\ndata: 二\r\n\r\ndata: 三\n\n".utf8
        let parts = bytes.flatMap { decoder.consume(Data([$0]), mimeType: "text/event-stream") }
        #expect(parts == ["一\n二", "三"])
        let ndjson = HTTPStreamDecoder(encoding: .utf8, format: "text")
        #expect(ndjson.consume(Data("one\r\ntwo".utf8), mimeType: nil) == ["one"])
        #expect(ndjson.finish() == ["two"])
    }

    @Test func redirectedRequestReturnsOrderedPrivateMetadataAndResumesScript() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let other = GhostManager(ghostURL: test.root.appendingPathComponent("other"))
        let listener = TransferRuntime()
        other.shioriRuntime = listener
        let token = EventBridge.shared.register(runtime: listener, ghostManager: other)
        defer { EventBridge.shared.unregister(token); other.shutdown() }
        let url = test.http + "/start"
        test.ghost.runScript(#"\![execute,http-get,\#(url),--sync=OnData,--param=private=value,--info,--http3,--nofile,--progress-notify]\![raise,OnAfter]"#)
        _ = try await test.received("OnAfter")
        let ids = test.runtime.ids.filter { $0.hasPrefix("OnData") || $0.hasPrefix("OnExecute") || $0 == "OnAfter" }
        #expect(ids == ["OnDataProgress", "OnExecuteHTTPInfo", "OnData", "OnAfter"])
        #expect(listener.ids.allSatisfy { !ids.contains($0) })
        #expect(test.ghost.pendingHTTPWaits.isEmpty)
        let fields = try await test.received("OnExecuteHTTPInfo")
        #expect(fields.prefix(2) == ["OnData", url])
        #expect(!fields.joined().contains("private"))
        let values = try entries(fields)
        #expect(values["response_code"] == "200")
        #expect(values["num_redirects"] == "1")
        #expect(values["url_effective"] == test.http + "/end")
        #expect(values["redirect_url_1"] == test.http + "/end")
        #expect(values["content_type"] == "text/plain; charset=utf-8")
        #expect(values["size_download"] == String("本文\r\n結果".utf8.count))
        #expect(values["time_total"]?.split(separator: ".").last?.count == 3)
        let done = try await test.received("OnData")
        #expect(done.prefix(6) == ["get", "OnData", url, "本文\u{1}結果", "200", "cookie=local"])
        #expect(done.last?.lowercased().contains("x-ourin: test") == true)
        #expect(test.server.requests.first?.contains("/start?private=value") == true)
    }

    @Test func errorsOnlyDeliverTheirBodyWhenRequested() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = test.http + "/fail"
        for sync in ["async", "sync"] {
            for keep in [false, true] {
                test.runtime.events.removeAll()
                let args = [url, "--\(sync)=OnTest", "--info", "--nofile", "--progress-notify"] + (keep ? ["--keep-error-body"] : [])
                test.ghost.executeHTTP(subcommand: "http-get", params: args)
                let fields = try await test.received("OnTestFailure")
                #expect(fields.prefix(5) == ["get", "OnTest", url, keep ? "未取得\u{1}詳細" : "", "404"])
                #expect(fields.last?.lowercased().contains("x-ourin: test") == true)
                #expect(!test.runtime.ids.contains("OnTest"))
                #expect(test.runtime.ids.contains("OnTestProgress") == keep)
                #expect(test.runtime.ids.suffix(2) == ["OnExecuteHTTPInfo", "OnTestFailure"])
                #expect(test.ghost.pendingHTTPWaits.isEmpty)
            }
        }
    }

    @Test func fileReplacedOnlyWhenThereIsABodyToRetain() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let file = test.ghost.httpParameterRoot().appendingPathComponent("var/sub/cache.txt")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("prior".utf8).write(to: file)
        for (method, path, keep, complete, expected) in [
            ("get", "/fail", false, false, "prior"),
            ("head", "/end", true, true, "prior"),
            ("get", "/empty", true, false, "prior"),
            ("get", "/deny", true, false, "prior"),
            ("post", "/fail", true, false, "未取得\r\n詳細"),
            ("get", "/accepted", false, true, "本文\r\n結果")
        ] {
            test.runtime.events.removeAll()
            test.ghost.executeHTTP(subcommand: "http-" + method, params:
                [test.http + path, "--file=sub/cache.txt", "--info"] + (keep ? ["--keep-error-body"] : []))
            let refs = try await test.received(complete ? "OnExecuteHTTPComplete" : "OnExecuteHTTPFailure")
            #expect(refs[3] == file.path)
            let content = try String(contentsOf: file, encoding: .utf8)
            #expect(content == expected)
            if method == "head" || path == "/empty" {
                let keys = try entries(try await test.received("OnExecuteHTTPInfo"))
                #expect(keys["size_download"] == nil && keys["speed_download"] == nil)
            }
        }
    }

    @Test func invalidDuplicateTimeoutAndShutdownNeverLeakLateResponses() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        test.ghost.executeHTTP(subcommand: "http-get", params: ["file:///not-http", "--info"])
        #expect(test.runtime.ids == ["OnExecuteHTTPFailure"])
        let url = test.http + "/hold"
        test.ghost.executeHTTP(subcommand: "http-get", params: [url, "--timeout=1", "--sync=OnSlow", "--info", "--nofile"])
        test.ghost.executeRSS(subcommand: "rss-get", params: [url, "--info"])
        let duplicate = try await test.received("OnExecuteRSSFailure")
        #expect(duplicate[4] == "downloading")
        #expect(!test.runtime.ids.contains("OnExecuteRSS_Info"))
        let timeout = try await test.received("OnSlowFailure")
        #expect(timeout[4] == "timeout")
        let keys = try entries(try await test.received("OnExecuteHTTPInfo"))
        let seconds = try #require(Double(keys["time_total"] ?? ""))
        #expect(seconds < 1.95)
        #expect(test.ghost.pendingHTTPWaits.isEmpty)
        test.runtime.events.removeAll()
        test.ghost.executeHTTP(subcommand: "http-get", params: [url, "--sync=OnAborted", "--info", "--nofile"])
        test.ghost.shutdown()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(test.ghost.httpRequestRunners.isEmpty && test.ghost.pendingHTTPWaits.isEmpty)
        #expect(!test.runtime.ids.contains("OnExecuteHTTPInfo"))
        #expect(!test.runtime.ids.contains("OnAbortedFailure"))
    }

    @Test func rssICalendarAndParseFailureThroughSakuraScript() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        test.ghost.runScript(#"\![execute,rss-get,\#(test.http)/rss,--info,--sync=OnFeed,--limit=1]\![execute,ical-post,\#(test.http)/ical,--param=id=test,--info,--progress-notify,--sync=OnPlan]\![execute,ical-get,\#(test.http)/bad,--sync,--info]\![raise,OnFinished]"#)
        _ = try await test.received("OnFinished")
        let ids = test.runtime.ids.filter { $0.hasPrefix("OnExecute") || ["OnPlan", "OnPlanProgress", "OnFeed", "OnFinished"].contains($0) }
        #expect(ids == ["OnExecuteRSS_Info", "OnFeed", "OnPlanProgress", "OnExecuteICal_Info", "OnPlan",
                        "OnExecuteICal_Info", "OnExecuteICalFailure", "OnFinished"])
        let feed = try await test.received("OnFeed")
        #expect(feed.count == 1 && feed.first?.hasPrefix("新\u{1}") == true)
        let plan = try await test.received("OnPlan")
        #expect(plan.count == 2 && plan.last?.contains("年末") == true)
        #expect(test.server.requests.contains { $0.hasPrefix("POST /ical ") && $0.hasSuffix("id=test") })
        let failure = try await test.received("OnExecuteICalFailure")
        #expect(failure[4] == "parse")
    }

    @Test func streamUsesEventBoundariesAndKeepsSyncUntilDone() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        test.ghost.runScript(#"\![execute,http-get,\#(test.http)/stream,--streaming,--sync=OnRead,--info]\![raise,OnDone]"#)
        _ = try await test.received("OnDone")
        let rows = test.runtime.events.filter { $0.id == "OnReadStreaming" }
        #expect(rows.map { $0.refs[4] } == ["一\u{1}二", "終"])
        #expect(test.runtime.ids.contains("OnExecuteHTTPInfo"))
        #expect(test.ghost.httpStreamingTasks.isEmpty && test.ghost.pendingHTTPWaits.isEmpty)
    }
}

@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct WebSocketTransferTests {
    @Test func upgradeHeadersTextBinarySendAndCancel() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = test.ws + "/socket"
        test.ghost.runScript(#"\![execute,websocket,\#(url),--info,--async=OnSocket,--websocket-protocol=ourin]"#)
        try await test.wait { test.runtime.ids.filter { $0 == "OnSocket" }.count == 2 }
        let info = try entries(try await test.received("OnExecuteWebSocket_Info"))
        #expect(info["response_code"] == "101")
        for key in ["size_download", "speed_download", "content_type", "content_encoding"] { #expect(info[key] == nil) }
        let opened = try await test.received("OnSocketOpen")
        #expect(opened == ["OnSocket", url, "200"])
        #expect(test.runtime.ids.filter { $0 == "OnSocketOpen" || $0.hasSuffix("_Info") } == ["OnExecuteWebSocket_Info", "OnSocketOpen"])
        let data = test.runtime.events.filter { $0.id == "OnSocket" }
        #expect(data.map(\.refs) == [["OnSocket", url, "1", "一\u{1}二"], ["OnSocket", url, "2", "/wA="]])
        #expect(test.server.requests.first?.lowercased().contains("sec-websocket-protocol: ourin") == true)
        test.ghost.sendWebSocket(params: [url, "test"], binary: false)
        _ = try await test.received("OnExecuteWebSocketSend")
        test.ghost.cancelWebSocket(params: [url])
        let closed = try await test.received("OnSocketClose")
        #expect(closed == ["OnSocket", url, "userbreak"])
        #expect(test.ghost.webSockets.isEmpty)
    }

    @Test func failedUpgradeFiresInfoThenFailureWithoutClose() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = test.ws + "/fail"
        test.ghost.executeWebSocket(params: [url, "--info", "--async=OnSocket"])
        let refs = try await test.received("OnSocketFailure")
        #expect(refs.prefix(2) == ["OnSocket", url])
        #expect(test.runtime.ids.filter { $0.hasSuffix("_Info") || $0.hasPrefix("OnSocket") } == ["OnExecuteWebSocket_Info", "OnSocketFailure"])
        #expect(test.ghost.webSockets.isEmpty)
    }

    @Test func oneUpgradeReportAcrossReconnects() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = test.ws + "/retry"
        test.ghost.executeWebSocket(params: [url, "--info", "--async=retry"])
        let refs = try await test.received("OnExecuteWebSocketReconnect")
        #expect(refs == ["retry", url, "200"])
        #expect(test.runtime.ids.filter { $0 == "OnExecuteWebSocketOpen" }.count == 1)
        #expect(test.runtime.ids.filter { $0 == "OnExecuteWebSocket_Info" }.count == 1)
        test.ghost.closeWebSocket(params: [url])
        let closed = try await test.received("OnExecuteWebSocketClose")
        #expect(closed == ["retry", url, "1000"])
    }

    @Test func serverCloseIsNormalAndFinal() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = test.ws + "/server-close"
        test.ghost.executeWebSocket(params: [url])
        let refs = try await test.received("OnExecuteWebSocketClose")
        #expect(refs == ["", url, "1000"])
        #expect(!test.runtime.ids.contains("OnExecuteWebSocket_Info"))
        #expect(test.ghost.webSockets.isEmpty)
    }
}

/// Exercise URLSession's default server-trust handling on a loopback-only
/// endpoint. The temporary certificate is never installed or trusted.
@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct UntrustedTransferTests {
    @Test func failedTLSStillDescribesThePeerBeforeFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        peer.currentDirectoryURL = root
        peer.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        peer.arguments = ["-I", "-B", "-c", #"""
        import os, socket, ssl, subprocess, time
        os.umask(0o077)
        subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048',
            '-nodes', '-keyout', 'test.key', '-out', 'test.crt', '-days', '1',
            '-subj', '/O=Ourin Test/CN=localhost'], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        tls=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain('test.crt', 'test.key')
        with socket.socket() as server:
            server.bind(('127.0.0.1',0))
            server.listen(6)
            server.settimeout(5)
            with open('port','w') as f: f.write(str(server.getsockname()[1]))
            until=time.monotonic()+20
            while time.monotonic()<until:
                try: conn,_=server.accept()
                except socket.timeout: break
                with conn:
                    conn.settimeout(3)
                    try:
                        with tls.wrap_socket(conn,server_side=True) as secure:
                            if secure.recv(64): open('unexpected','w').close()
                    except OSError: pass
        """#]
        try peer.run()
        defer {
            if peer.isRunning { peer.terminate() }
            peer.waitUntilExit()
        }
        let portFile = root.appendingPathComponent("port")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: portFile.path) && peer.isRunning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let port = try #require(UInt16(String(contentsOf: portFile, encoding: .utf8)))
        let test = try await TransferTest()
        defer { test.stop() }
        for (scheme, id, prefix) in [("https", "OnSecure", "OnExecuteHTTP"), ("wss", "OnSecureSocket", "OnExecuteWebSocket_")] {
            let url = "\(scheme)://127.0.0.1:\(port)/test"
            let params = [url, "--async=" + id, "--info", "--nofile", "--timeout=3"]
            if scheme == "wss" { test.ghost.executeWebSocket(params: params) }
            else { test.ghost.executeHTTP(subcommand: "http-get", params: params) }
            let failed = try await test.received(id + "Failure")
            let ids = test.runtime.ids
            #expect(ids.prefix(3) == [prefix + "SSLInfo", prefix + "Info", id + "Failure"])
            let tls = try #require(test.runtime.events.first(where: { $0.id == prefix + "SSLInfo" })?.refs)
            try #require(tls.count == 10)
            #expect(tls.prefix(3) == [id, url, "sslverify"])
            #expect(tls[5].contains("/CN=localhost"))
            #expect(tls[9].contains("localhost"))
            let info = try entries(try await test.received(prefix + "Info"))
            #expect(info["response_code"] == nil)
            #expect(info["errormsg"]?.contains("certificate") == true)
            if scheme == "https" { #expect(failed[4] == "sslverify") }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("unexpected").path))
            test.runtime.events.removeAll()
        }
    }
}

/// Opt-in smoke test of a real, trusted TLS connection, independent of the
/// hermetic tests above. No user-provided URL, cookie, ghost or script.
@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct HTTPSPublicEndpointTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_VERIFY_SITE_TLS"] == "1"))
    func ourinSiteNegotiatesTLSAndReportsTransferMetrics() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = "https://furinlab.com/ourin/"
        test.ghost.executeHTTP(subcommand: "http-get", params:
            [url, "--async=OnOurinTLS", "--http3", "--info", "--timeout=15", "--nofile"])
        for _ in 0..<200 where test.ghost.httpRequestRunners.count > 0 {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try #require(test.runtime.ids == ["OnExecuteHTTPSSLInfo", "OnExecuteHTTPInfo", "OnOurinTLS"])
        let tls = try await test.received("OnExecuteHTTPSSLInfo")
        try #require(tls.count == 10)
        #expect(tls.prefix(3) == ["OnOurinTLS", url, "200"])
        #expect(!tls[3].isEmpty && !tls[4].isEmpty && !tls[5].isEmpty && !tls[9].isEmpty)
        let info = try entries(try await test.received("OnExecuteHTTPInfo"))
        let version = try #require(info["http_version"])
        let protocolVersion = try #require(info["ssl_version"])
        #expect(["1.1", "2", "3"].contains(version))
        #expect(info["response_code"] == "200")
        #expect(info["remote_port"] != nil)
        #expect(info["time_appconnect"] != nil)
        #expect((Int(info["size_download"] ?? "") ?? 0) > 0)
        print("Ourin public TLS GET passed HTTP/\(version), \(protocolVersion), \(tls[4])")
    }
}

/// Optional Upgrade-only check using a public WSS test endpoint. No outbound
/// application frame, credential, cookies or user-configured ghost is used.
@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct WSSPublicEndpointTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_VERIFY_SOCKET_TLS"] == "1"))
    func successfulSecureUpgradeNotifiesSSLInfoAndInfoOnceBeforeOpen() async throws {
        let test = try await TransferTest()
        defer { test.stop() }
        let url = "wss://echo.websocket.org/"
        let prefix = "OnExecuteWebSocket_"
        test.ghost.executeWebSocket(params: [url, "--async=OnSocket", "--info", "--timeout=15"])
        for _ in 0..<200 where !test.runtime.ids.contains("OnSocketOpen") && !test.runtime.ids.contains("OnSocketFailure") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        test.ghost.closeWebSocket(params: [url])
        let ids = test.runtime.ids.filter { [prefix + "SSLInfo", prefix + "Info", "OnSocketOpen",
                                             "OnSocketFailure", "OnSocketClose"].contains($0) }
        try #require(ids == [prefix + "SSLInfo", prefix + "Info", "OnSocketOpen", "OnSocketClose"])
        let tls = try await test.received(prefix + "SSLInfo")
        try #require(tls.count == 10)
        #expect(tls.prefix(3) == ["OnSocket", url, "101"])
        #expect(!tls[5].isEmpty && !tls[8].isEmpty && !tls[9].isEmpty)
        let info = try entries(try await test.received(prefix + "Info"))
        #expect(info["response_code"] == "101")
        let opened = try await test.received("OnSocketOpen")
        #expect(opened == ["OnSocket", url, "200"])
        #expect(!test.runtime.ids.contains("OnExecuteWebSocketSend"))
        print("Ourin public WSS Upgrade 101. TLS cipher available at open: \(!tls[4].isEmpty)")
    }
}
