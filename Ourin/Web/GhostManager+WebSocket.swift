import Foundation

// MARK: - \![execute,websocket] / \![send,websocket] / \![close,websocket] / \![cancel,websocket]
extension GhostManager {
    func executeWebSocket(params: [String]) {
        guard !didShutdown else { return }
        // WebSocket always runs asynchronously. Don't open any HTTP body/input files.
        let arguments = params.dropFirst().filter {
            let key = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(separator: "=").first
            return key != "--sync" && key != "--param-input-file" && key != "--http3"
        }
        let options = HTTPCommandOptions(arguments: arguments)
        guard let raw = params.first, let url = URL(string: raw), let host = url.host, !host.isEmpty,
              ["ws", "wss"].contains(url.scheme?.lowercased() ?? "") else {
            transferEvent(HTTPCommandKind.webSocket.event("Failure", options.customEventID), [options.asyncID, "", "invalid_url"])
            transferEvent(EventID.OnExecuteWebSocketError.rawValue, ["invalid_url", ""])
            return
        }
        let key = url.absoluteString
        if webSockets[key] != nil {
            transferEvent(HTTPCommandKind.webSocket.event("Failure", options.customEventID),
                          [options.asyncID, HTTPTransferInfo.publicURL(url), "downloading"])
            return
        }
        guard var request = makeHTTPRequest(url: url, method: "GET", options: options) else {
            transferEvent(HTTPCommandKind.webSocket.event("Failure", options.customEventID),
                          [options.asyncID, HTTPTransferInfo.publicURL(url), "paramerror"])
            return
        }
        if let value = options.webSocketProtocol, !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        }
        let connection = GhostWebSocket(owner: self, url: url, request: request, options: options)
        webSockets[key] = connection
        connection.connect()
    }

    func sendWebSocket(params: [String], binary: Bool) {
        guard params.count >= 2, let url = URL(string: params[0]) else { return }
        webSockets[url.absoluteString]?.send(params[1], binary: binary)
    }

    func closeWebSocket(params: [String]) {
        guard let raw = params.first, let url = URL(string: raw) else { return }
        webSockets[url.absoluteString]?.close(normal: true)
    }

    func cancelWebSocket(params: [String]) {
        guard let raw = params.first, let url = URL(string: raw) else { return }
        webSockets[url.absoluteString]?.close(normal: false)
    }
}

/// One logical connection can own several consecutive Upgrade attempts. Identity
/// checks prevent a late callback or retry from affecting a reopened URL.
final class GhostWebSocket {
    private weak var owner: GhostManager?
    private let url: URL
    private let request: URLRequest
    private let options: GhostManager.HTTPCommandOptions
    private var attempt: WebSocketAttempt?
    private var retry: DispatchWorkItem?
    private var attempts = 0
    private var opened = false
    private var active: Bool { owner?.webSockets[url.absoluteString] === self }
    private var base: [String] { [options.asyncID, HTTPTransferInfo.publicURL(url)] }

    init(owner: GhostManager, url: URL, request: URLRequest, options: GhostManager.HTTPCommandOptions) {
        self.owner = owner
        self.url = url
        self.request = request
        self.options = options
    }

    func connect() {
        guard active, owner?.didShutdown == false else { return }
        retry = nil
        let next = WebSocketAttempt(request: request, originalURL: url, timeout: options.timeout)
        attempt = next
        next.connection = self
        next.start()
    }

    private func event(_ suffix: String, _ refs: [String]) {
        let name = HTTPCommandKind.webSocket.event(suffix, options.customEventID)
        owner?.transferEvent(name, base + refs)
    }

    // Keep the existing Ourin-specific Send/Error/State events in addition to
    // UKADOC's Open, Receive, Reconnect, Failure and Close.
    private func state(_ value: String) {
        owner?.transferEvent(EventID.OnExecuteWebSocketState.rawValue, [value, base[1]])
    }

    func connected(_ current: WebSocketAttempt) {
        guard active, current === attempt else { return }
        let reconnect = opened
        opened = true
        attempts = 0
        if !reconnect {
            owner?.transferDiagnostics(current.info, kind: .webSocket, method: "GET", options: options)
        }
        guard active else { return }
        event(reconnect ? "Reconnect" : "Open", ["200"])
        state("open")
        receive(current)
    }

    func send(_ payload: String, binary: Bool) {
        guard let current = attempt else { return }
        let message: URLSessionWebSocketTask.Message
        if binary {
            guard let data = Data(base64Encoded: payload) else {
                owner?.transferEvent(EventID.OnExecuteWebSocketError.rawValue, ["invalid_base64", base[1]])
                return
            }
            message = .data(data)
        } else {
            message = .string(payload)
        }
        current.task?.send(message) { [weak self, weak current] error in
            DispatchQueue.main.async {
                guard let self, let current, self.active, self.attempt === current else { return }
                if error != nil {
                    self.owner?.transferEvent(EventID.OnExecuteWebSocketError.rawValue, ["send failed", self.base[1]])
                } else {
                    self.owner?.transferEvent(EventID.OnExecuteWebSocketSend.rawValue, [self.owner?.httpWireText(payload) ?? "", self.base[1], binary ? "binary" : ""])
                }
            }
        }
    }

    private func receive(_ current: WebSocketAttempt) {
        guard active, attempt === current else { return }
        current.task?.receive { [weak self, weak current] result in
            DispatchQueue.main.async {
                guard let self, let current, self.active, current === self.attempt else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text): self.event("Receive", ["1", self.owner?.httpWireText(text) ?? ""])
                    case .data(let bytes): self.event("Receive", ["2", bytes.base64EncodedString()])
                    @unknown default: break
                    }
                    self.receive(current)
                case .failure:
                    self.ended(current)
                }
            }
        }
    }

    func ended(_ current: WebSocketAttempt) {
        guard active, current === attempt else { return }
        if current.task?.closeCode == .normalClosure && opened {
            close(normal: true)
            return
        }
        attempt = nil
        current.cancel()
        if opened, attempts < 5 {
            attempts += 1
            let work = DispatchWorkItem { [weak self] in self?.connect() }
            retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(attempts), execute: work)
            return
        }
        owner?.webSockets.removeValue(forKey: url.absoluteString)
        if !opened {
            owner?.transferDiagnostics(current.info, kind: .webSocket, method: "GET", options: options)
        }
        let reason = opened ? "reconnect failed" : (current.info.errorMessage ?? "Upgrade failed")
        event("Failure", [reason])
        owner?.transferEvent(EventID.OnExecuteWebSocketError.rawValue, [reason, base[1]])
        state("error")
    }

    func close(normal: Bool) {
        guard active else { return }
        owner?.webSockets.removeValue(forKey: url.absoluteString)
        retry?.cancel()
        retry = nil
        if normal, let task = attempt?.task {
            task.cancel(with: .normalClosure, reason: nil)
        } else {
            attempt?.cancel()
        }
        attempt = nil
        if owner?.didShutdown == true {
            let name = HTTPCommandKind.webSocket.event("Close", options.customEventID)
            owner?.dispatchLocalEvent(event: name, references: base + ["userbreak"], notifyOnly: true)
            return
        }
        state(normal ? "closed" : "closing")
        event("Close", [normal ? "1000" : "userbreak"])
    }
}

final class WebSocketAttempt: HTTPTransferObserver, URLSessionWebSocketDelegate, @unchecked Sendable {
    weak var connection: GhostWebSocket?
    private(set) var task: URLSessionWebSocketTask?

    func start() {
        begin { session in
            let task = session.webSocketTask(with: request)
            self.task = task
            return task
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        received(webSocketTask.response as? HTTPURLResponse, status: 101)
        info.finished = Date()
        connection?.connected(self)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        connection?.ended(self)
    }

    override func didFinish() {
        connection?.ended(self)
        task = nil
    }
}
