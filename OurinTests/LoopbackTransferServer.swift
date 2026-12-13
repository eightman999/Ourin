import CryptoKit
import Foundation
import Network

/// A test-only HTTP/1.1 peer. The listener has an ephemeral port and never binds
/// a LAN interface. No DNS, proxy, Internet service or user ghost is required.
final class LoopbackTransferServer: @unchecked Sendable {
    private let listener: NWListener
    private var connections: [NWConnection] = []
    private(set) var requests: [String] = []
    /// Set only by local speech tests. A nil response keeps the existing HTTP fixtures unchanged.
    var speechResponse: Data?
    var holdSpeechResponse = false
    private var error: NWError?
    private var ready = false
    var http: String { "http://127.0.0.1:\(listener.port!.rawValue)" }
    var ws: String { "ws://127.0.0.1:\(listener.port!.rawValue)" }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    @MainActor func start() async throws {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.ready = true
            case .failed(let error): self?.error = error
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.connections.append(connection)
            connection.start(queue: .main)
            self.read(connection)
        }
        listener.start(queue: .main)
        for _ in 0..<200 {
            if let error { throw error }
            if ready { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw URLError(.timedOut)
    }

    func stop() {
        listener.cancel()
        for connection in connections { connection.cancel() }
        connections.removeAll()
    }

    private func read(_ connection: NWConnection, prefix: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, eof, error in
            guard let self, let data, error == nil else { connection.cancel(); return }
            let input = prefix + data
            guard input.count < 64 * 1024 else { connection.cancel(); return }
            guard let end = input.range(of: Data("\r\n\r\n".utf8)) else {
                if !eof { self.read(connection, prefix: input) }
                return
            }
            let headers = String(decoding: input[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let length = Int(self.header("Content-Length", headers) ?? "0") ?? 0
            // Content-Length counts bytes. A split in a UTF-8 scalar is not a replacement character.
            guard input.count - end.upperBound >= length else {
                if !eof { self.read(connection, prefix: input) }
                return
            }
            let request = String(decoding: input, as: UTF8.self)
            self.requests.append(request)
            guard let path = request.split(separator: " ").dropFirst().first else { return }
            self.reply(connection, path: String(path.split(separator: "?")[0]), headers: headers)
        }
    }

    private func header(_ key: String, _ headers: [String]) -> String? {
        headers.dropFirst().first { $0.lowercased().hasPrefix(key.lowercased() + ":") }?
            .dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
    }

    private func reply(_ connection: NWConnection, path: String, headers: [String]) {
        if (path == "/v1/audio/speech" || path == "/voice"), let audio = speechResponse {
            guard !holdSpeechResponse else { return }
            let header = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: audio/wav\r\nContent-Length: \(audio.count)\r\n\r\n"
            connection.send(content: Data(header.utf8) + audio, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        var status = "200 OK"
        var extra = ""
        var body = "本文\r\n結果"
        var type = "text/plain; charset=utf-8"
        switch path {
        case "/hold": return
        case "/start":
            status = "302 Found"
            extra = "Location: /end\r\n"
            body = ""
        case "/fail":
            status = "404 Not Found"
            body = "未取得\r\n詳細"
        case "/deny":
            status = "401 Unauthorized"
        case "/large":
            body = String(repeating: "X", count: 128 * 1024 + 1)
        case "/empty":
            status = "204 No Content"; body = ""
        case "/accepted":
            status = "202 Accepted"
        case "/rss":
            body = """
            <rss version="2.0"><channel>
            <item><title>古</title><pubDate>Mon, 14 Dec 2026 02:00:00 GMT</pubDate></item>
            <item><title>新</title><pubDate>Tue, 15 Dec 2026 02:00:00 GMT</pubDate></item>
            </channel></rss>
            """
            type = "application/rss+xml"
        case "/ical":
            body = "BEGIN:VCALENDAR\r\nX-WR-CALNAME:Test\r\nBEGIN:VEVENT\r\nUID:id\r\nDTSTART;VALUE=DATE:20261231\r\nSUMMARY:年末\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
            type = "text/calendar"
        case "/stream":
            body = "data: 一\r\ndata: 二\r\n\r\ndata: 終\n\n"
            type = "text/event-stream"
        case "/socket", "/retry", "/server-close":
            guard let key = header("Sec-WebSocket-Key", headers) else { connection.cancel(); return }
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let accept = Data(digest).base64EncodedString()
            let proto = header("Sec-WebSocket-Protocol", headers).map { "Sec-WebSocket-Protocol: \($0)\r\n" } ?? ""
            let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\(proto)\r\n"
            let text = Data("一\r\n二".utf8)
            let frames = Data([0x81, UInt8(text.count)]) + text + Data([0x82, 2, 0xff, 0])
            let disconnect = path == "/retry" && requests.filter { $0.hasPrefix("GET /retry ") }.count == 1
            connection.send(content: Data(upgrade.utf8) + frames, completion: .contentProcessed { _ in
                if disconnect || path == "/server-close" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) {
                        if disconnect { connection.cancel() }
                        else { connection.send(content: Data([0x88, 2, 3, 232]), completion: .idempotent) }
                    }
                }
            })
            return
        default: break
        }
        let payload = Data(body.utf8)
        let packet = "HTTP/1.1 \(status)\r\n\(extra)Connection: close\r\nContent-Type: \(type)\r\nContent-Length: \(payload.count)\r\nX-Ourin: test\r\nSet-Cookie: cookie=local; Path=/\r\n\r\n"
        let head = headers.first?.hasPrefix("HEAD ") == true
        connection.send(content: Data(packet.utf8) + (head ? Data() : payload), completion: .contentProcessed { _ in connection.cancel() })
    }
}
