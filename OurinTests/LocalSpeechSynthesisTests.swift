import AVFoundation
import Foundation
import CFNetwork
import Testing
@testable import Ourin

/// No socket is opened, even for an unexpected URL or redirect.
private final class SpeechFixture: URLProtocol {
    static let wave = Data([82, 73, 70, 70, 38, 0, 0, 0, 87, 65, 86, 69,
                            102, 109, 116, 32, 16, 0, 0, 0, 1, 0, 1, 0,
                            64, 31, 0, 0, 128, 62, 0, 0, 2, 0, 16, 0,
                            100, 97, 116, 97, 2, 0, 0, 0, 0, 0])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let status = url.port == 5001 ? 302 : 200
        var headers = ["Content-Type": "audio/wav"]
        if status == 302 { headers["Location"] = "http://127.0.0.1:5000/voice" }
        if url.port == 5002 { headers["Content-Length"] = String(LocalSpeechDownload.maxBytes + 1) }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: url.port == 5003 ? Data("bad response".utf8) : Self.wave)
        if url.port == 5004 {
            client?.urlProtocol(self, didLoad: Data(count: LocalSpeechDownload.maxBytes))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
struct LocalSpeechSynthesisTests {
    private let text = "桜 + A&B? #= %20"
    private let openAI = LocalSpeechSettings(provider: .openAI, port: "8088", model: "local", voice: "test")
    private let bert = LocalSpeechSettings(provider: .styleBert, port: "5000", model: "2", voice: "A+B")

    @Test func nativeIsDefaultAndOnlyValidSelectionsPersist() throws {
        let suite = "Ourin.LocalSpeech." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(LocalSpeechSettings.load(from: defaults).provider == .native)
        #expect(LocalSpeechSettings().request(text: text, speed: 1) == nil)
        var invalid = bert
        for value in ["0", "", " 5000", "5000/path", "65536", "localhost:8088"] {
            invalid.port = value
            #expect(invalid.request(text: text, speed: 1) == nil)
        }
        invalid.apply(to: defaults)
        #expect(LocalSpeechSettings.load(from: defaults).provider == .native)
        openAI.apply(to: defaults)
        #expect(LocalSpeechSettings.load(from: defaults) == openAI)
        LocalSpeechSettings().apply(to: defaults)
        #expect(LocalSpeechSettings.load(from: defaults).provider == .native)
    }

    @Test func openAISendsWAVJSONAndDirectSpeedWithoutCredentials() throws {
        let request = try #require(openAI.request(text: text, speed: 1.5))
        #expect(request.url?.absoluteString == "http://127.0.0.1:8088/v1/audio/speech")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let data = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json.count == 5)
        #expect(json["speed"] as? Double == 1.5)
        #expect(json["input"] as? String == text)
        #expect(json["voice"] as? String == "test")
        #expect(json["model"] as? String == "local")
        #expect(json["response_format"] as? String == "wav")
    }

    @Test func styleBertUsesInverseLengthAndFormSafeQuery() throws {
        for speed in [0.5, 1, 2] {
            let request = try #require(bert.request(text: text, speed: speed))
            let url = try #require(request.url)
            #expect(url.host == "127.0.0.1")
            #expect(url.path == "/voice")
            #expect(url.port == 5000)
            #expect(request.httpMethod == "POST")
            #expect(request.httpBody == nil)
            #expect(!url.absoluteString.contains("+"))
            let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            #expect(query == ["model_id": "2", "style": "A+B", "text": text, "length": String(1 / speed)])
        }
        #expect(bert.request(text: text, speed: .nan) == nil)
        #expect(bert.request(text: text, speed: 0) == nil)
        #expect(bert.request(text: String(repeating: "桜", count: 4000), speed: 1) == nil)
    }

    @Test func transportIsPrivateBoundedAndRejectsRedirectsOrNonWAV() async throws {
        let config = LocalSpeechDownload.configuration()
        #expect(config.urlCredentialStorage == nil)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCache == nil)
        #expect(config.timeoutIntervalForResource == 30)
        #expect(config.connectionProxyDictionary?[kCFNetworkProxiesHTTPEnable as String] as? Int == 0)
        for port in 5000...5004 {
            var settings = bert
            settings.port = String(port)
            let request = try #require(settings.request(text: text, speed: 1))
            let result = await withCheckedContinuation { continuation in
                _ = LocalSpeechDownload(request: request, fixture: SpeechFixture.self) { data in
                    continuation.resume(returning: data)
                }
            }
            #expect(result == (port == 5000 ? SpeechFixture.wave : nil))
        }
    }

    @Test func cancellationDropsPendingAudio() async throws {
        let request = try #require(openAI.request(text: text, speed: 1))
        var delivered = false
        let download = LocalSpeechDownload(request: request, fixture: SpeechFixture.self) { _ in delivered = true }
        download.cancel()
        await Task.yield()
        #expect(!delivered)
    }
}

/// Real URLSession and AVAudioPlayer. Only a loopback peer and synthetic digital
/// silence are used. No microphone, user defaults, credentials or sound settings.
@MainActor
@Suite(.serialized)
struct LocalSpeechLoopbackTests {
    private static func silentWave() -> Data {
        // Mono, signed 16-bit little-endian PCM, 8 kHz, 250 ms.
        let samples = Data(count: 2_000 * 2)
        var data = Data("RIFF".utf8)
        func appendLength(_ count: Int) {
            withUnsafeBytes(of: UInt32(count).littleEndian) { data.append(contentsOf: $0) }
        }
        appendLength(36 + samples.count)
        data.append(Data("WAVEfmt ".utf8))
        appendLength(16)
        data.append(contentsOf: [1, 0, 1, 0])
        appendLength(8_000)
        appendLength(16_000)
        data.append(contentsOf: [2, 0, 16, 0])
        data.append(Data("data".utf8))
        appendLength(samples.count)
        data.append(samples)
        return data
    }

    private func wait(until done: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while !done() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test func bothPostsPlayInOrderAndStopInterruptsTheSecondAndDropsTheThird() async throws {
        let peer = try LoopbackTransferServer()
        let synthesis = LocalSpeechSynthesis()
        defer { synthesis.stop(); peer.stop() }
        peer.speechResponse = Self.silentWave()
        try await peer.start()
        let port = String(try #require(URL(string: peer.http)?.port))
        let first = LocalSpeechSettings(provider: .openAI, port: port, model: "fixture", voice: "test")
        let second = LocalSpeechSettings(provider: .styleBert, port: port, model: "1", voice: "Calm+B")
        let sentence = "桜 + A&B? #= %20"
        let one = try #require(first.request(text: sentence, speed: 1.5))
        let two = try #require(second.request(text: sentence, speed: 2))
        let three = try #require(first.request(text: "must stay queued", speed: 1))

        var starts: [Int] = []
        var firstPlayer: AVAudioPlayer?
        var interrupted = false
        synthesis.onPlaybackStarted = { [weak synthesis] audio in
            guard let synthesis else { return }
            starts.append(peer.requests.count)
            #expect(audio.isPlaying)
            #expect(abs(audio.duration - 0.25) < 0.001)
            if starts.count == 1 {
                firstPlayer = audio
            } else if starts.count == 2 {
                #expect(firstPlayer?.isPlaying == false)
                // Stop synchronously inside the playback callback, without a race
                // against a guessed timer or the end of the WAV.
                synthesis.stop()
                interrupted = !audio.isPlaying && !synthesis.isBusy
            }
        }
        synthesis.enqueue(one)
        synthesis.enqueue(two)
        synthesis.enqueue(three)
        try await wait { !synthesis.isBusy }
        #expect(starts == [1, 2])
        #expect(interrupted)
        try #require(peer.requests.count == 2)
        for post in peer.requests {
            let headers = post.components(separatedBy: "\r\n\r\n")[0].lowercased()
            #expect(headers.contains("\r\nhost: 127.0.0.1:\(port)"))
            #expect(!headers.contains("\r\nauthorization:"))
            #expect(!headers.contains("\r\ncookie:"))
        }
        let openAI = peer.requests[0].components(separatedBy: "\r\n\r\n")
        try #require(openAI.count == 2)
        #expect(openAI[0].hasPrefix("POST /v1/audio/speech HTTP/1.1\r\n"))
        #expect(openAI[0].lowercased().contains("content-type: application/json"))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(openAI[1].utf8)) as? [String: Any])
        #expect(json["model"] as? String == "fixture")
        #expect(json["voice"] as? String == "test")
        #expect(json["response_format"] as? String == "wav")
        #expect(json["input"] as? String == sentence)
        #expect(json["speed"] as? Double == 1.5)

        let bert = peer.requests[1]
        #expect(bert.hasPrefix("POST /voice?"))
        #expect(bert.hasSuffix("\r\n\r\n"))
        let target = try #require(bert.split(separator: " ").dropFirst().first)
        #expect(!target.contains("+"))
        let items = try #require(URLComponents(string: String(target))?.queryItems)
        #expect(items.count == 4)
        #expect(items.contains(URLQueryItem(name: "text", value: sentence)))
        #expect(items.contains(URLQueryItem(name: "model_id", value: "1")))
        #expect(items.contains(URLQueryItem(name: "style", value: "Calm+B")))
        #expect(items.contains(URLQueryItem(name: "length", value: "0.5")))
    }

    @Test func stopDuringAnOutstandingPostClearsTheEntireQueue() async throws {
        let peer = try LoopbackTransferServer()
        let synthesis = LocalSpeechSynthesis()
        defer { synthesis.stop(); peer.stop() }
        peer.speechResponse = Self.silentWave()
        peer.holdSpeechResponse = true
        try await peer.start()
        let port = String(try #require(URL(string: peer.http)?.port))
        let settings = LocalSpeechSettings(provider: .openAI, port: port, model: "fixture", voice: "test")
        let request = try #require(settings.request(text: "waiting", speed: 1))
        synthesis.onPlaybackStarted = { _ in Issue.record("An unanswered POST cannot start playback") }
        synthesis.enqueue(request)
        synthesis.enqueue(request)
        try await wait { !peer.requests.isEmpty }
        #expect(synthesis.isBusy)
        synthesis.stop()
        #expect(!synthesis.isBusy)
        #expect(peer.requests.count == 1)
    }
}
