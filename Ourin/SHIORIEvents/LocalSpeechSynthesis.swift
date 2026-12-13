import AVFoundation
import CFNetwork
import Foundation

/// The only persistent setting for the opt-in backends. Never accept a URL,
/// credential, proxy or endpoint override from a ghost.
struct LocalSpeechSettings: Codable, Equatable {
    enum Provider: String, Codable { case native, openAI, styleBert }
    var provider: Provider = .native
    var port = ""
    var model = ""
    var voice = ""

    private static let key = "OurinLocalSpeech.v1"
    static let changed = Notification.Name("OurinLocalSpeechChanged")

    var isValid: Bool {
        guard provider != .native else { return true }
        guard let number = UInt16(port), number > 0, String(number) == port else { return false }
        func validName(_ value: String) -> Bool {
            (1...256).contains(value.utf8.count) && value.rangeOfCharacter(from: .controlCharacters) == nil
                && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard validName(model), validName(voice) else { return false }
        if provider == .styleBert {
            guard let id = UInt32(model), String(id) == model else { return false }
        }
        return true
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(Self.self, from: data),
              settings.isValid else { return Self() }
        return settings
    }

    func apply(to defaults: UserDefaults = .standard) {
        guard isValid else { return }
        if provider == .native {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key)
        }
        if defaults === UserDefaults.standard {
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }

    func request(text: String, speed: Double) -> URLRequest? {
        guard provider != .native, isValid, !text.isEmpty, text.utf8.count <= 16_384,
              speed.isFinite, SpeechRate.range.contains(speed) else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        var body: Data?
        switch provider {
        case .native: return nil
        case .openAI:
            components.path = "/v1/audio/speech"
            guard text.count <= 4096 else { return nil }
            let fields: [String: Any] = ["input": text, "model": model, "voice": voice,
                                         "response_format": "wav", "speed": speed]
            guard let json = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
            body = json
        case .styleBert:
            components.path = "/voice"
            components.queryItems = [URLQueryItem(name: "text", value: text),
                                     URLQueryItem(name: "model_id", value: model),
                                     URLQueryItem(name: "style", value: voice),
                                     URLQueryItem(name: "length", value: String(1 / speed))]
            // FastAPI treats a literal '+' as a space in form-style queries.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url, url.absoluteString.utf8.count <= 8192 else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("audio/wav", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }
}

/// A single bounded transfer. Keep all callbacks on the same queue as playback.
/// The server may include the text in error messages. Never log URLs, data or errors.
final class LocalSpeechDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let maxBytes = 8 * 1024 * 1024
    private var session: URLSession?
    private var completion: ((Data?) -> Void)?
    private var bytes = Data()
    private var accepted = false

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesSOCKSEnable as String: 0,
            kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
            kCFNetworkProxiesProxyAutoDiscoveryEnable as String: 0
        ]
        return config
    }

    init(request: URLRequest, fixture: URLProtocol.Type? = nil, completion: @escaping (Data?) -> Void) {
        self.completion = completion
        super.init()
        let config = Self.configuration()
        if let fixture { config.protocolClasses = [fixture] }
        guard let url = request.url, url.scheme == "http", url.host == "127.0.0.1",
              url.user == nil, url.password == nil, url.port != nil,
              ["/voice", "/v1/audio/speech"].contains(url.path), request.httpMethod == "POST" else {
            DispatchQueue.main.async { [weak self] in self?.finish(nil) }
            return
        }
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        self.session = session
        session.dataTask(with: request).resume()
    }

    func cancel() {
        completion = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func finish(_ data: Data?) {
        let callback = completion
        cancel()
        callback?(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        accepted = (response as? HTTPURLResponse)?.statusCode == 200
            && response.url == dataTask.originalRequest?.url
            && response.expectedContentLength <= Int64(Self.maxBytes)
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard accepted, data.count <= Self.maxBytes - bytes.count else {
            finish(nil)
            return
        }
        bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard accepted, error == nil, bytes.count > 12, bytes.starts(with: "RIFF".utf8),
              bytes[8..<12].elementsEqual("WAVE".utf8) else { finish(nil); return }
        finish(bytes)
    }
}

/// One FIFO per ghost. A script interruption cancels both synthesis and sound.
final class LocalSpeechSynthesis: NSObject, AVAudioPlayerDelegate {
    private var queue: [URLRequest] = []
    private var download: LocalSpeechDownload?
    private var player: AVAudioPlayer?
    private var deadline: Timer?
    /// A drained queue also occurs on failure. Only signal a successful play().
    var onPlaybackStarted: ((AVAudioPlayer) -> Void)?
    var isBusy: Bool { download != nil || player != nil || !queue.isEmpty }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(stop),
                                               name: LocalSpeechSettings.changed, object: nil)
    }

    func enqueue(_ request: URLRequest) {
        guard queue.count < 32 else { return }
        queue.append(request)
        advance()
    }

    private func advance() {
        guard download == nil, player == nil, !queue.isEmpty else { return }
        download = LocalSpeechDownload(request: queue.removeFirst()) { [weak self] data in
            guard let self else { return }
            self.download = nil
            guard let data, let audio = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue),
                  audio.duration.isFinite, audio.duration > 0, audio.duration <= 120 else {
                self.advance()
                return
            }
            audio.delegate = self
            self.player = audio
            guard audio.play() else { self.finished(audio); return }
            self.deadline = Timer.scheduledTimer(withTimeInterval: audio.duration + 2, repeats: false) { [weak self, weak audio] _ in
                if let audio { self?.finished(audio) }
            }
            self.onPlaybackStarted?(audio)
        }
    }

    @objc func stop() {
        queue.removeAll()
        download?.cancel()
        download = nil
        deadline?.invalidate()
        deadline = nil
        player?.delegate = nil
        player?.stop()
        player = nil
    }

    private func finished(_ audio: AVAudioPlayer) {
        guard player === audio else { return }
        deadline?.invalidate()
        deadline = nil
        audio.delegate = nil
        audio.stop()
        player = nil
        advance()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in self?.finished(player) }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async { [weak self] in self?.finished(player) }
    }

    deinit { stop() }
}
