import Foundation

extension GhostManager {
    /// These commands can write local files, read a parameter file, or use
    /// sockets owned by the ghost. Keep the caller's security context until
    /// the SakuraScript command is classified, before playback is deferred.
    static func isTransferCommand(_ args: [String]) -> Bool {
        guard args.count >= 2 else { return false }
        let name = args[1].lowercased()
        switch args[0].lowercased() {
        case "execute":
            return name.hasPrefix("http-") || name.hasPrefix("rss-") ||
                name.hasPrefix("ical-") || name == "websocket"
        case "open": return name == "http" || name == "send"
        case "update": return name == "http"
        case "send": return name == "websocket" || name == "websocket-binary"
        case "close", "cancel": return name == "websocket" || name == "http"
        default: return false
        }
    }
    /// HTTP/RSS/iCal/WebSocket コマンドのオプション。`parseCommandArguments` は一般コマンド用に
    /// 単一値へ正規化するため、HTTP の複数 `--param` / `--header` はここで保持する。
    struct HTTPCommandOptions {
        let positionals: [String]
        let asyncID: String
        let customEventID: String?
        let waitForCompletion: Bool
        let noFile: Bool
        let noFileEncoding: String.Encoding
        let fileName: String?
        let cookie: String
        let headers: [(String, String)]
        let parameters: [String]
        let parameterInputData: Data?
        let parameterInputFileError: String?
        let parameterEncoding: String.Encoding
        let body: String?
        let contentType: String?
        let timeout: TimeInterval?
        let progressNotify: Bool
        let noCache: Bool
        let streaming: Bool
        let streamFormat: String?
        let http3: Bool
        let info: Bool
        let keepErrorBody: Bool
        let webSocketProtocol: String?

        init(arguments: [String], parameterRoot: URL? = nil) {
            var positionals: [String] = []
            var asyncID = ""
            var customEventID: String?
            var waitForCompletion = false
            var noFile = false
            var noFileEncoding: String.Encoding = .utf8
            var fileName: String?
            var cookie = ""
            var headers: [(String, String)] = []
            var parameters: [String] = []
            var parameterInputData: Data?
            var parameterInputFileError: String?
            var parameterEncoding: String.Encoding = .utf8
            var body: String?
            var contentType: String?
            var timeout: TimeInterval?
            var progressNotify = false
            var noCache = false
            var streaming = false
            var streamFormat: String?
            var http3 = false
            var info = false
            var keepErrorBody = false
            var webSocketProtocol: String?

            for argument in arguments {
                let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.contains(where: { $0.isNewline || $0 == "\0" }) || trimmed.hasPrefix("--body=") else { continue }
                guard trimmed.hasPrefix("--") else {
                    if !trimmed.isEmpty { positionals.append(trimmed) }
                    continue
                }

                let option = String(trimmed.dropFirst(2))
                let separator = option.firstIndex(of: "=")
                let key = String(option[..<(separator ?? option.endIndex)]).lowercased()
                let value = separator.map { String(option[option.index(after: $0)...]) }

                switch key {
                case "async", "sync":
                    asyncID = value ?? ""
                    waitForCompletion = key == "sync"
                    customEventID = asyncID.hasPrefix("On") ? asyncID : nil
                case "nofile":
                    noFile = true
                    if let value, !value.isEmpty { noFileEncoding = Self.encoding(for: value) }
                case "file":
                    fileName = value
                case "cookie":
                    cookie = value ?? ""
                case "header":
                    if let pair = value, let header = Self.header(from: pair) { headers.append(header) }
                case "authorization", "accept", "accept-language", "user-agent":
                    if let value { headers.append((key, value)) }
                case "param":
                    if let value { parameters.append(value) }
                case "param-input-file":
                    guard let value, !value.isEmpty else {
                        parameterInputFileError = "missing_path"
                        break
                    }
                    guard let parameterRoot else {
                        parameterInputFileError = "missing_parameter_root"
                        break
                    }
                    let path = value.replacingOccurrences(of: "\\", with: "/")
                    let candidate = path.hasPrefix("/")
                        ? URL(fileURLWithPath: path) : parameterRoot.appendingPathComponent(path)
                    let normalized = candidate.standardizedFileURL.resolvingSymlinksInPath()
                    let root = parameterRoot.standardizedFileURL.resolvingSymlinksInPath()
                    let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
                    guard normalized.path.hasPrefix(rootPrefix) else {
                        parameterInputFileError = "path_outside_ghost"
                        break
                    }
                    do {
                        guard try normalized.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                            parameterInputFileError = "file_not_found"
                            break
                        }
                        parameterInputData = try Data(contentsOf: normalized)
                    } catch {
                        parameterInputFileError = "file_not_found"
                    }
                case "param-charset":
                    if let value { parameterEncoding = Self.encoding(for: value) }
                case "body":
                    body = value
                case "content-type":
                    contentType = value
                case "timeout":
                    timeout = value.flatMap(TimeInterval.init).flatMap { $0.isFinite ? min(max($0, 0), 300) : nil }
                case "progress-notify":
                    progressNotify = true
                case "no-cache":
                    noCache = true
                case "streaming":
                    streaming = true
                    streamFormat = value?.lowercased()
                case "http3": http3 = true
                case "info": info = true
                case "keep-error-body": keepErrorBody = true
                case "websocket-protocol": webSocketProtocol = value
                default:
                    break
                }
            }

            self.positionals = positionals
            self.asyncID = asyncID
            self.customEventID = customEventID
            self.waitForCompletion = waitForCompletion
            self.noFile = noFile
            self.noFileEncoding = noFileEncoding
            self.fileName = fileName
            self.cookie = cookie
            self.headers = headers
            self.parameters = parameters
            self.parameterInputData = parameterInputData
            self.parameterInputFileError = parameterInputFileError
            self.parameterEncoding = parameterEncoding
            self.body = body
            self.contentType = contentType
            self.timeout = timeout
            self.progressNotify = progressNotify
            self.noCache = noCache
            self.streaming = streaming
            self.streamFormat = streamFormat
            self.http3 = http3
            self.info = info
            self.keepErrorBody = keepErrorBody
            self.webSocketProtocol = webSocketProtocol
        }

        private static func header(from raw: String) -> (String, String)? {
            guard let separator = raw.firstIndex(of: ":") else { return nil }
            let key = String(raw[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(raw[raw.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { return nil }
            return (key, value)
        }

        private static func encoding(for raw: String) -> String.Encoding {
            switch raw.lowercased().replacingOccurrences(of: "-", with: "_") {
            case "shift_jis", "sjis", "cp932", "windows_31j", "ms932": return .shiftJIS
            case "euc_jp", "eucjp": return .japaneseEUC
            case "utf8", "utf_8": return .utf8
            default: return .utf8
            }
        }
    }

    func httpMethod(for subcommand: String, prefix: String) -> String {
        let suffix = String(subcommand.dropFirst(prefix.count)).uppercased()
        let supported = Set(["GET", "POST", "HEAD", "PUT", "DELETE", "PATCH", "OPTIONS"])
        return supported.contains(suffix) ? suffix : "GET"
    }

    func httpParameterRoot() -> URL {
        ghostURL
            .appendingPathComponent("ghost", isDirectory: true)
            .appendingPathComponent("master", isDirectory: true)
            .standardizedFileURL
    }

    /// An invalid parameter must fail before opening a connection. Sending the
    /// unmodified URL or an empty POST can change the meaning of the request.
    func makeHTTPRequest(url: URL, method: String, options: HTTPCommandOptions) -> URLRequest? {
        let parameters = options.parameters + options.positionals
        guard options.parameterInputFileError == nil,
              options.parameterInputData == nil || (parameters.isEmpty && options.body == nil) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        if let timeout = options.timeout, timeout > 0 { request.timeoutInterval = max(60, timeout) }
        if options.noCache { request.setValue("no-cache", forHTTPHeaderField: "Cache-Control") }
        if !options.cookie.isEmpty { request.setValue(options.cookie, forHTTPHeaderField: "Cookie") }

        if ["GET", "HEAD", "DELETE", "OPTIONS"].contains(method) {
            let query: String?
            if let data = options.parameterInputData {
                query = String(data: data, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                query = Self.formQuery(parameters, encoding: options.parameterEncoding)
            }
            guard let query else { return nil }
            if !query.isEmpty {
                guard let target = Self.appendingQuery(query, to: url) else { return nil }
                request.url = target
            }
        } else {
            let mime = options.contentType?.components(separatedBy: ";").first?
                .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            var type = options.contentType
            if mime == "multipart/form-data" {
                guard let form = Self.multipartForm(parameters: parameters, options: options) else { return nil }
                type = "multipart/form-data; boundary=\(form.boundary)"
                request.httpBody = form.body
            } else if let data = options.parameterInputData {
                request.httpBody = data
            } else if let body = options.body {
                guard let data = body.data(using: options.parameterEncoding) else { return nil }
                request.httpBody = data
            } else if !parameters.isEmpty {
                if mime.isEmpty || mime == "application/x-www-form-urlencoded" {
                    guard let query = Self.formQuery(parameters, encoding: options.parameterEncoding) else { return nil }
                    request.httpBody = Data(query.utf8)
                } else {
                    guard let data = parameters.joined(separator: "\r\n").data(using: options.parameterEncoding) else { return nil }
                    request.httpBody = data
                }
            }
            if let type, !type.isEmpty {
                request.setValue(type, forHTTPHeaderField: "Content-Type")
            } else if request.httpBody != nil {
                let encoding = options.parameterEncoding
                let charset = encoding == .shiftJIS ? "Shift_JIS" : (encoding == .japaneseEUC ? "EUC-JP" : "utf-8")
                request.setValue("application/x-www-form-urlencoded; charset=\(charset)", forHTTPHeaderField: "Content-Type")
            }
        }
        for (key, value) in options.headers { request.setValue(value, forHTTPHeaderField: key) }
        if options.http3 { HTTP3Preference.apply(to: &request) }
        return request
    }

    /// Check the syntax of each escape, not whether the bytes decode as UTF-8.
    /// Pre-encoded Shift_JIS queries such as q=%82%A0 are valid too.
    private static func appendingQuery(_ query: String, to url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var digits = 0
        for scalar in query.unicodeScalars {
            if digits > 0 {
                guard scalar.isASCII, scalar.properties.isASCIIHexDigit else { return nil }
                digits -= 1
            } else if scalar == "%" {
                digits = 2
            } else if !scalar.isASCII || !CharacterSet.urlQueryAllowed.contains(scalar) { return nil }
        }
        guard digits == 0 else { return nil }
        if let existing = components.percentEncodedQuery, !existing.isEmpty {
            components.percentEncodedQuery = existing + "&" + query
        } else {
            components.percentEncodedQuery = query
        }
        return components.url
    }

    private static func formQuery(_ parameters: [String], encoding: String.Encoding) -> String? {
        let hex = Array("0123456789ABCDEF".utf8)
        var output = [UInt8]()
        // UKADOC also shows legacy --param=a=1&b=2. Bare ampersands inside
        // one value remain data unless every component is a field assignment.
        for parameter in parameters {
            let fields = parameter.split(separator: "&", omittingEmptySubsequences: false)
            let assignments = fields.allSatisfy { $0.contains("=") } ? fields : [parameter[...]]
            for field in assignments {
                if !output.isEmpty { output.append(UInt8(ascii: "&")) }
                for (i, part) in field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).enumerated() {
                    if i != 0 { output.append(UInt8(ascii: "=")) }
                    guard let bytes = String(part).data(using: encoding) else { return nil }
                    for b in bytes {
                        switch b {
                        case 48...57, 65...90, 97...122, 45, 46, 95, 126: output.append(b)
                        default:
                            output.append(UInt8(ascii: "%"))
                            output.append(hex[Int(b >> 4)])
                            output.append(hex[Int(b & 15)])
                        }
                    }
                }
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func multipartForm(parameters: [String], options: HTTPCommandOptions) -> (body: Data, boundary: String)? {
        guard options.body == nil else { return nil }
        if let input = options.parameterInputData {
            // The first delimiter of a preassembled input file defines the
            // Content-Type. Copy the bytes verbatim, including binary parts.
            let line = input.prefix(74)
            guard input.starts(with: "--".utf8), let crlf = line.range(of: Data("\r\n".utf8)),
                  let boundary = String(data: line[2..<crlf.lowerBound], encoding: .ascii),
                  !boundary.isEmpty, boundary.utf8.count <= 70,
                  boundary.allSatisfy({ $0.isLetter || $0.isNumber || "'._+-".contains($0) }) else { return nil }
            return (input, boundary)
        }
        let boundary = "Ourin-" + UUID().uuidString
        var data = Data()
        for field in parameters {
            guard let equal = field.firstIndex(of: "="), equal != field.startIndex else { return nil }
            let name = String(field[..<equal]).replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            guard !name.contains(where: { $0.isNewline || $0 == "\0" }),
                  let nameBytes = name.data(using: options.parameterEncoding),
                  let value = field[field.index(after: equal)...].data(using: options.parameterEncoding) else { return nil }
            data.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"".utf8)
            data.append(nameBytes)
            data.append(contentsOf: "\"\r\n\r\n".utf8)
            data.append(value)
            data.append(contentsOf: "\r\n".utf8)
        }
        data.append(contentsOf: "--\(boundary)--\r\n".utf8)
        return (data, boundary)
    }
}
