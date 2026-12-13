import Foundation

enum HTTPCommandKind: String {
    case http = "HTTP", rss = "RSS", iCal = "ICal", webSocket = "WebSocket"

    var prefix: String { "OnExecute" + rawValue }

    func event(_ suffix: String, _ customID: String?) -> String {
        if suffix == "Info" || suffix == "SSLInfo" {
            return prefix + (self == .http ? "" : "_") + suffix
        }
        guard let customID else { return prefix + suffix }
        return customID + (suffix == "Complete" || suffix == "Receive" ? "" : suffix)
    }
}

extension GhostManager {
    func executeHTTP(subcommand: String, params: [String]) {
        startHTTP(.http, method: httpMethod(for: subcommand, prefix: "http-"), params: params)
    }

    func executeHTTPStreaming(subcommand: String, params: [String]) {
        startHTTP(.http, method: httpMethod(for: subcommand, prefix: "http-stream-"), params: params, stream: true)
    }

    func executeRSS(subcommand: String, params: [String]) {
        startHTTP(.rss, method: subcommand == "rss-post" ? "POST" : "GET", params: params)
    }

    func executeICal(subcommand: String, params: [String]) {
        startHTTP(.iCal, method: subcommand == "ical-post" ? "POST" : "GET", params: params)
    }

    /// The response, cookies and timing data belong only to the requesting ghost.
    func transferEvent(_ name: String, _ refs: [String]) {
        guard !didShutdown else { return }
        dispatchLocalEvent(event: name, references: refs, notifyOnly: false, preserveFollowingPlayback: true)
    }

    func transferDiagnostics(_ info: HTTPTransferInfo, kind: HTTPCommandKind, method: String, options: HTTPCommandOptions) {
        if let fields = info.sslReferences(id: options.asyncID) {
            transferEvent(kind.event("SSLInfo", nil), fields)
        }
        if options.info {
            transferEvent(kind.event("Info", nil), info.references(id: options.asyncID, method: method, webSocket: kind == .webSocket))
        }
    }

    private func startHTTP(_ kind: HTTPCommandKind, method: String, params: [String], stream: Bool = false) {
        guard !didShutdown else { return }
        let arguments = Array(params.dropFirst())
        let options = HTTPCommandOptions(arguments: arguments, parameterRoot: httpParameterRoot())
        let streaming = kind == .http && (stream || options.streaming)
        let raw = params.first ?? ""
        let url = URL(string: raw)
        let original = url.map(HTTPTransferInfo.publicURL) ?? ""
        let common = [method.lowercased(), options.asyncID, original]
        let failed = kind.event("Failure", options.customEventID)

        guard let url, let host = url.host, !host.isEmpty, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              options.parameterInputFileError == nil else {
            transferEvent(failed, common + ["", "paramerror", "", ""])
            return
        }
        let key = url.absoluteString
        guard httpRequestRunners[key] == nil else {
            transferEvent(failed, common + ["", "downloading", "", ""])
            return
        }
        let file = !streaming && (kind == .http ? !options.noFile : options.fileName != nil)
        let output = file ? httpOutputURL(fileName: options.fileName, sourceURL: url) : nil
        guard !file || output != nil else {
            transferEvent(failed, common + ["", "fileio", "", ""])
            return
        }
        guard let request = makeHTTPRequest(url: url, method: method, options: options) else {
            transferEvent(failed, common + ["", "paramerror", "", ""])
            return
        }
        let taskID = UUID()
        let decoder = HTTPStreamDecoder(encoding: options.noFileEncoding, format: options.streamFormat)
        let runner = HTTPDataTaskRunner(request: request, originalURL: url, timeout: options.timeout, bodyMode: { status in
            guard Self.retainBody(method: method, status: status, keepError: options.keepErrorBody) else { return .discard }
            if streaming && Self.success(status) { return .stream }
            if kind != .http { return .memory(limit: 16 * 1024 * 1024) }
            if output != nil { return .file }
            return .memory(limit: 128 * 1024)
        }, onData: { [weak self] chunk, accumulated, response in
            guard let self, !self.didShutdown else { return }
            if streaming && Self.success(response.statusCode) {
                let parts = decoder.consume(chunk, mimeType: response.mimeType)
                for part in parts {
                    let refs = self.responseFields(response, url: url, data: "", result: self.httpWireText(part))
                    self.transferEvent(kind.event("Streaming", options.customEventID), common + refs)
                }
            } else if options.progressNotify && kind != .rss && !streaming {
                let body = kind == .http ? self.httpEventData(options: options, data: accumulated, outputURL: output) : output?.path ?? ""
                let refs = self.responseFields(response, url: url, data: body, result: String(response.statusCode))
                self.transferEvent(kind.event("Progress", options.customEventID), common + refs)
            }
        }, onComplete: { [weak self] data, info, storageError in
            guard let self, !self.didShutdown else { return }
            self.httpRequestRunners.removeValue(forKey: key)
            self.httpStreamingTasks.removeValue(forKey: key)
            defer { self.pendingHTTPWaits.remove(taskID) }

            let status = info.status ?? 0
            let success = Self.success(status)
            let response = info.response
            if streaming && success && info.error == nil {
                for part in decoder.finish() {
                    let refs = self.responseFields(response, url: url, data: "", result: self.httpWireText(part))
                    self.transferEvent(kind.event("Streaming", options.customEventID), common + refs)
                }
            }
            self.transferDiagnostics(info, kind: kind, method: method, options: options)
            guard !self.didShutdown else { return }
            func result(_ name: String, _ code: String, _ value: String? = nil) {
                let body = value ?? output?.path ?? ""
                self.transferEvent(name, common + self.responseFields(response, url: url, data: body, result: code))
            }

            if storageError { result(failed, "fileio"); return }
            if let failure = info.failure { result(failed, failure); return }
            guard status > 0 else { result(failed, "error"); return }
            let retained = Self.retainBody(method: method, status: status, keepError: options.keepErrorBody)
            if let output, retained {
                do {
                    try self.writeHTTPData(data, to: output)
                } catch {
                    result(failed, "fileio")
                    return
                }
            }
            let body = kind == .http && retained ? self.httpEventData(options: options, data: data, outputURL: output) : nil
            guard success else {
                result(failed, String(status), body)
                return
            }
            guard !streaming else { return }
            let complete = kind.event("Complete", options.customEventID)
            do {
                switch kind {
                case .http:
                    result(complete, String(status), body)
                case .rss:
                    let items = try RSSFeedParser().parse(data, arguments: arguments)
                    self.transferEvent(complete, items.isEmpty ? ["no update"] : items.map { self.sanitizeRSSWireValue($0.wireValue) })
                case .iCal:
                    self.transferEvent(complete, try ICalendarFeedParser().parse(data, arguments: arguments))
                case .webSocket:
                    break
                }
            } catch {
                result(failed, "parse")
            }
        })
        httpRequestRunners[key] = runner
        if options.waitForCompletion {
            pendingHTTPWaits.insert(taskID)
            playbackQueue.append(.waitForHTTP(taskID))
        }
        runner.start()
        if streaming { httpStreamingTasks[key] = runner.task }
    }

    private static func success(_ status: Int) -> Bool { [200, 202, 203].contains(status) }

    static func retainBody(method: String, status: Int, keepError: Bool) -> Bool {
        guard method != "HEAD", status >= 200, status != 204, status != 304, status != 401,
              !(300..<400).contains(status) else { return false }
        return success(status) || keepError
    }

    private func responseFields(_ response: HTTPURLResponse?, url: URL, data: String, result: String) -> [String] {
        [data, result, httpResponseCookie(response, url: response?.url ?? url), httpResponseHeaders(response)]
    }

    /// \![cancel,http,URL] stops both a stream and a regular transfer. Its own
    /// completion releases --sync and reports an interrupted transfer.
    func cancelHTTPStreaming(params: [String]) {
        guard let rawURL = params.first, let key = URL(string: rawURL)?.absoluteString else { return }
        httpStreamingTasks.removeValue(forKey: key)?.cancel()
        httpRequestRunners[key]?.cancel()
    }

    func cancelAllHTTPRequests() {
        for runner in httpRequestRunners.values { runner.cancel() }
        httpRequestRunners.removeAll()
        httpStreamingTasks.removeAll()
        pendingHTTPWaits.removeAll()
    }

    /// Constrain --file and server-supplied names to the requesting ghost's var
    /// directory, including when an existing intermediate directory is a link.
    func httpOutputURL(fileName: String?, sourceURL: URL) -> URL? {
        let fallback = sourceURL.lastPathComponent
        let supplied = fileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = supplied.isEmpty ? (fallback.isEmpty || fallback == "/" ? "index.html" : fallback) : supplied
        let relative = name.replacingOccurrences(of: "\\", with: "/")
        let components = relative.components(separatedBy: "/")
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") && !$0.contains(where: \.isNewline) }) else { return nil }
        var candidate = ghostURL.standardizedFileURL
        for part in ["ghost", "master", "var"] + components {
            candidate.appendPathComponent(part)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil { return nil }
        }
        return candidate
    }

    private func writeHTTPData(_ data: Data, to output: URL) throws {
        let root = httpParameterRoot().appendingPathComponent("var", isDirectory: true)
        let name = String(output.path.dropFirst(root.path.count + 1))
        guard httpOutputURL(fileName: name, sourceURL: output)?.path == output.path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: output, options: .atomic)
    }

    private func httpEventData(options: HTTPCommandOptions, data: Data, outputURL: URL?) -> String {
        guard options.noFile else { return outputURL?.path ?? "" }
        let decoded = String(data: data, encoding: options.noFileEncoding)
            ?? String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
        return httpWireText(decoded)
    }

    func httpWireText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: "\u{1}")
            .replacingOccurrences(of: "\r", with: "\u{1}")
            .replacingOccurrences(of: "\n", with: "\u{1}")
    }

    private func httpResponseHeaders(_ response: HTTPURLResponse?) -> String {
        guard let response else { return "" }
        return response.allHeaderFields
            .map { HTTPTransferInfo.safe("\($0.key): \($0.value)") }
            .sorted()
            .joined(separator: "\u{1}")
    }

    private func httpResponseCookie(_ response: HTTPURLResponse?, url: URL) -> String {
        guard let response else { return "" }
        let rawHeaders = response.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            result[String(describing: pair.key)] = String(describing: pair.value)
        }
        guard let setCookie = rawHeaders.first(where: { $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame })?.value else {
            return ""
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": setCookie], for: url)
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    func sanitizeRSSWireValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
