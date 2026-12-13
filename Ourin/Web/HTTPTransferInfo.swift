import CFNetwork
import Foundation
import Security

/// --http3 asks URLSession to try QUIC without a cached Alt-Svc record. URLSession
/// races TCP itself. A POST must never be replayed here to force a fallback.
enum HTTP3Preference {
    private static var tcpOnly = Set<String>()

    private static func key(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", let host = url.host else { return nil }
        return "\(host.lowercased()):\(url.port ?? 443)"
    }

    static func apply(to request: inout URLRequest) {
        guard #available(macOS 11.3, *), let url = request.url, let server = key(url),
              !tcpOnly.contains(server), let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let routes = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
              routes.count == 1, routes[0][kCFProxyTypeKey as String] as? String == kCFProxyTypeNone as String
        else { return }
        request.assumesHTTP3Capable = true
    }

    static func record(_ request: URLRequest, httpVersion: String?) {
        guard #available(macOS 11.3, *), request.assumesHTTP3Capable, let url = request.url,
              let server = key(url), httpVersion == "1.1" || httpVersion == "2" else { return }
        tcpOnly.insert(server)
    }
}

/// One snapshot per attempted transfer, including failed handshakes. Keep the
/// original URL separate from URLRequest.url, which also contains --param.
struct HTTPTransferInfo {
    let originalURL: URL
    var redirects = [URL]()
    var certificate: HTTPCertificateInfo?
    var metrics: URLSessionTaskMetrics?
    var started = Date()
    var finished: Date?
    var receivedBytes: Int64 = 0
    var status: Int?
    var firstByte: Date?
    var response: HTTPURLResponse?
    var error: Error?

    private var finalURL: URL { redirects.last ?? originalURL }
    private var transaction: URLSessionTaskTransactionMetrics? {
        guard let last = metrics?.transactionMetrics.last else { return nil }
        // If the last redirect failed before a new transaction had started,
        // the metrics may still describe the redirecting host.
        if !redirects.isEmpty, last.request.url?.host?.lowercased() != finalURL.host?.lowercased() { return nil }
        return last
    }

    static func safe(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\u{1}", with: " ").replacingOccurrences(of: "\0", with: "")
    }

    static func publicURL(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        parts.user = nil
        parts.password = nil
        return safe(parts.string ?? "")
    }

    var original: String { Self.publicURL(originalURL) }

    var httpVersion: String? {
        switch transaction?.networkProtocolName?.lowercased() {
        case "http/1.1": return "1.1"
        case "h2", "http/2", "http/2.0": return "2"
        case "h3", "http/3", "http/3.0": return "3"
        case let name? where name.hasPrefix("h3-"): return "3"
        default: return nil
        }
    }

    private var tlsVersion: String? {
        switch transaction?.negotiatedTLSProtocolVersion {
        case .TLSv10: return "TLSv1"
        case .TLSv11: return "TLSv1.1"
        case .TLSv12: return "TLSv1.2"
        case .TLSv13: return "TLSv1.3"
        default: return nil
        }
    }

    var failure: String? {
        guard let error else { return nil }
        switch (error as? URLError)?.code {
        case .timedOut: return "timeout"
        case .httpTooManyRedirects: return "toomanyredirect"
        case .cancelled: return "artificial"
        case .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: return "sslverify"
        default: return "error"
        }
    }

    /// Never forward URLSession's userInfo (it may contain credentials or the request query).
    var errorMessage: String? {
        guard let error else { return nil }
        switch (error as? URLError)?.code {
        case .serverCertificateHasBadDate: return "TLS certificate verification failed (expired)."
        case .serverCertificateNotYetValid: return "TLS certificate verification failed (not yet valid)."
        case .serverCertificateHasUnknownRoot: return "TLS certificate verification failed (unknown root)."
        case .serverCertificateUntrusted: return "TLS certificate verification failed (untrusted certificate)."
        case .secureConnectionFailed: return "TLS handshake failed."
        case .cannotFindHost, .dnsLookupFailed: return "DNS lookup failed."
        case .cannotConnectToHost: return "Connection failed."
        case .timedOut: return "Connection timed out."
        case .httpTooManyRedirects: return "Too many redirects."
        case .cancelled: return "Transfer cancelled."
        default: return "Transfer failed (\((error as NSError).code))."
        }
    }

    func sslReferences(id: String) -> [String]? {
        guard ["https", "wss"].contains(finalURL.scheme?.lowercased() ?? ""),
              certificate != nil || tlsVersion != nil || status != nil || failure == "sslverify" else { return nil }
        let code = failure == "sslverify" ? "sslverify" : status.map(String.init) ?? "0"
        return [id, original, code] + HTTPCertificateInfo.fields(
            certificate: certificate, cipherSuite: transaction?.negotiatedTLSCipherSuite?.rawValue
        )
    }

    func references(id: String, method: String, webSocket: Bool = false) -> [String] {
        let last = transaction
        let begin = metrics?.taskInterval.start ?? started
        let end = metrics?.taskInterval.end ?? finished ?? Date()
        let duration = max(0, end.timeIntervalSince(begin))
        var output = [id, original]

        func add(_ key: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            output.append(key + "\u{1}" + Self.safe(value))
        }
        func time(_ key: String, _ date: Date?) {
            guard let date else { return }
            let seconds = min(duration, max(0, date.timeIntervalSince(begin)))
            add(key, String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), seconds))
        }

        add("response_code", status.map(String.init))
        add("http_version", httpVersion)
        add("url_effective", Self.publicURL(finalURL))
        add("num_redirects", String(redirects.count))
        for (index, url) in redirects.enumerated() { add("redirect_url_\(index + 1)", Self.publicURL(url)) }

        if !webSocket, let response {
            add("content_type", response.value(forHTTPHeaderField: "Content-Type"))
            if method != "HEAD", status != 204, status != 304 {
                let rawSize = last?.countOfResponseBodyBytesReceived ?? 0
                let bytes = rawSize > 0 ? rawSize : receivedBytes
                if let coding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased(),
                   ["gzip", "br", "deflate"].contains(coding), bytes > 0, error == nil {
                    add("content_encoding", coding)
                }
                add("size_download", String(bytes))
                if duration > 0 {
                    add("speed_download", String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"),
                                                 (Double(bytes) / duration).rounded(.down)))
                }
            }
        }

        add("remote_ip", last?.remoteAddress)
        add("remote_port", (last?.remotePort).map(String.init))
        add("ssl_version", tlsVersion)
        let reuse = last?.isReusedConnection == true ? begin : nil
        time("time_namelookup", last?.domainLookupEndDate ?? reuse)
        time("time_connect", last?.secureConnectionStartDate ?? last?.connectEndDate ?? reuse)
        if tlsVersion != nil { time("time_appconnect", last?.secureConnectionEndDate ?? reuse) }
        time("time_starttransfer", last?.responseStartDate ?? firstByte)
        time("time_total", end)
        add("errormsg", errorMessage)
        return output
    }
}
