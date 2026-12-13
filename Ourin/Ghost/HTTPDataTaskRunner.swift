import Foundation
import Security

/// One ephemeral session per transfer. Delegate callbacks and ghost teardown use
/// the same serial queue. Authentication always remains under system policy.
class HTTPTransferObserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let request: URLRequest
    var info: HTTPTransferInfo
    private let timeout: TimeInterval?
    private var deadline: DispatchWorkItem?
    private var session: URLSession?

    init(request: URLRequest, originalURL: URL, timeout: TimeInterval?) {
        self.request = request
        self.info = HTTPTransferInfo(originalURL: originalURL)
        self.timeout = timeout
    }

    func begin(_ makeTask: (URLSession) -> URLSessionTask) {
        guard session == nil else { return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        self.session = session
        let task = makeTask(session)
        info.started = Date()
        // --timeout applies until a response arrives, including connection retries.
        // The body may continue to arrive after that time.
        if let timeout, timeout > 0 {
            let work = DispatchWorkItem { [weak self, weak task] in
                guard let self, self.info.firstByte == nil, self.session != nil else { return }
                self.info.error = URLError(.timedOut)
                task?.cancel()
            }
            deadline = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        }
        task.resume()
    }

    func received(_ response: HTTPURLResponse?, status: Int? = nil) {
        deadline?.cancel()
        deadline = nil
        info.firstByte = Date()
        info.response = response
        info.status = status ?? response?.statusCode
    }

    func cancel() {
        deadline?.cancel()
        deadline = nil
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            info.certificate = HTTPCertificateInfo(trust: trust)
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else {
            completionHandler(nil)
            return
        }
        var next = request
        if let previous = response.url {
            if previous.host?.lowercased() != url.host?.lowercased() ||
                previous.scheme?.lowercased() != url.scheme?.lowercased() || previous.port != url.port {
                for key in ["Authorization", "Cookie", "Proxy-Authorization"] {
                    next.setValue(nil, forHTTPHeaderField: key)
                }
                info.certificate = nil
            }
        }
        if #available(macOS 11.3, *), self.request.assumesHTTP3Capable {
            next.assumesHTTP3Capable = false
            HTTP3Preference.apply(to: &next)
        }
        info.redirects.append(url)
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        info.metrics = metrics
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        deadline?.cancel()
        deadline = nil
        info.finished = Date()
        info.error = info.error ?? error
        if info.response == nil, let response = task.response as? HTTPURLResponse {
            info.response = response
            info.status = response.statusCode
        }
        if info.redirects.isEmpty { HTTP3Preference.record(request, httpVersion: info.httpVersion) }
        session.finishTasksAndInvalidate()
        self.session = nil
        didFinish()
    }

    func didFinish() {}
}

final class HTTPDataTaskRunner: HTTPTransferObserver, URLSessionDataDelegate, @unchecked Sendable {
    /// Discarding a body still counts bytes for --info. Streaming is unbounded in
    /// time, so it must never accumulate the whole response in RAM.
    enum BodyMode {
        case discard, stream, memory(limit: Int), file
    }

    private let bodyMode: (Int) -> BodyMode
    private let onData: (Data, Data, HTTPURLResponse) -> Void
    private let onComplete: (Data, HTTPTransferInfo, Bool) -> Void
    private var mode = BodyMode.discard
    private var buffer = Data()
    private var temporaryURL: URL?
    private var spool: FileHandle?
    private var storageError = false
    private(set) var task: URLSessionDataTask?

    init(request: URLRequest, originalURL: URL, timeout: TimeInterval?, bodyMode: @escaping (Int) -> BodyMode,
         onData: @escaping (Data, Data, HTTPURLResponse) -> Void,
         onComplete: @escaping (Data, HTTPTransferInfo, Bool) -> Void) {
        self.bodyMode = bodyMode
        self.onData = onData
        self.onComplete = onComplete
        super.init(request: request, originalURL: originalURL, timeout: timeout)
    }

    func start() {
        begin { session in
            let task = session.dataTask(with: request)
            self.task = task
            return task
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let response = response as? HTTPURLResponse
        received(response)
        if let response { mode = bodyMode(response.statusCode) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let response = info.response, !storageError else { return }
        info.receivedBytes += Int64(data.count)
        do {
            switch mode {
            case .discard: return
            case .stream: break
            case .memory(let limit):
                guard data.count <= limit - buffer.count else { throw CocoaError(.fileReadTooLarge) }
                buffer.append(data)
            case .file:
                if spool == nil {
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try Data().write(to: file, options: .withoutOverwriting)
                    temporaryURL = file
                    spool = try FileHandle(forWritingTo: file)
                }
                try spool?.write(contentsOf: data)
            }
            onData(data, buffer, response)
        } catch {
            storageError = true
            dataTask.cancel()
        }
    }

    override func didFinish() {
        defer {
            if let temporaryURL { try? FileManager.default.removeItem(at: temporaryURL) }
            task = nil
        }
        do {
            try spool?.close()
            if let temporaryURL, !storageError, info.error == nil {
                buffer = try Data(contentsOf: temporaryURL, options: .mappedIfSafe)
            }
        } catch {
            storageError = true
        }
        onComplete(buffer, info, storageError)
    }
}
