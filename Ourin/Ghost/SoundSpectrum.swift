import Accelerate
import AVFoundation
import Foundation

// FFT・帯域表・ピークトラッカーの原実装: Ourin 3bf3db8d4cecc1a814a4ba8c7b40aead5c78d98d。
// \![sound,play,...,--spectrum=間隔] の OnSoundSpectrum（UKADOC 2.9.18〜2.9.33）。
//
// 再生中の波形を約85ミリ秒の窓で FFT し、ISO 標準数の中心周波数で分けた帯域ごとの音量レベル
// （-60dB を 0、0dB を 100）を一定間隔で通知する。複数チャンネルは平均した1本の音として帯域を解析し、
// 全体のレベルはチャンネルごとに求める。

/// ISO 標準数の中心周波数による帯域（5/10/15/31 帯域）。
enum SpectrumBands {
    static let supportedCounts = [0, 5, 10, 15, 31]

    private static let centers5: [Double] = [63, 250, 1000, 4000, 16000]
    private static let centers10: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    private static let centers15: [Double] = [25, 40, 63, 100, 160, 250, 400, 630, 1000, 1600, 2500, 4000, 6300, 10000, 16000]
    private static let centers31: [Double] = [
        20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250,
        1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500, 16000, 20000
    ]

    /// 指定の数に最も近い帯域数（0・5・10・15・31）。16 なら 15、20 なら 15、64 なら 31。
    static func nearestSupported(_ requested: Int) -> Int {
        let bounded = max(0, min(31, requested))
        return supportedCounts.min { abs($0 - bounded) < abs($1 - bounded) } ?? 10
    }

    static func centers(count: Int) -> [Double] {
        switch count {
        case 5: return centers5
        case 15: return centers15
        case 31: return centers31
        case 10: return centers10
        default: return []
        }
    }

    /// 帯域の範囲（Hz）。隣り合う中心周波数の幾何平均を境目とし、両端は外側へ同じ倍率で延ばす。
    static func ranges(count: Int) -> [(low: Double, high: Double)] {
        let c = centers(count: count)
        guard c.count >= 2 else { return [] }
        var edges: [Double] = [c[0] / (c[1] / c[0]).squareRoot()]
        for index in 1..<c.count { edges.append((c[index - 1] * c[index]).squareRoot()) }
        edges.append(c[c.count - 1] * (c[c.count - 1] / c[c.count - 2]).squareRoot())
        return (0..<c.count).map { (edges[$0], edges[$0 + 1]) }
    }
}

enum SpectrumAnalyzer {
    /// 解析窓の点数。サンプルレートに合わせて約 85 ミリ秒（44.1kHz・48kHz では 4096 点）。
    static func windowSize(sampleRate: Double) -> Int {
        var size = 256
        while Double(size) < sampleRate * 0.085 && size < 16_384 { size *= 2 }
        return size
    }

    /// 振幅（振幅 1.0 の正弦波を満点とする値）を 0〜100 のレベルへ。-60dB を 0、0dB を 100。
    static func level(amplitude: Double) -> Double {
        guard amplitude > 0 else { return 0 }
        let decibels = 20 * log10(amplitude)
        return max(0, min(100, (decibels + 60) / 60 * 100))
    }

    /// チャンネルごとの全体のレベル。窓全体の二乗平均から、正弦波の振幅に換算する。
    static func channelLevels(channels: [[Float]]) -> [Double] {
        channels.map { samples in
            guard !samples.isEmpty else { return 0 }
            var meanSquare: Float = 0
            vDSP_measqv(samples, 1, &meanSquare, vDSP_Length(samples.count))
            return level(amplitude: (2 * Double(meanSquare)).squareRoot())
        }
    }

    /// 帯域ごとのレベル。チャンネルは平均した 1 本の音として扱う。
    /// - Parameter channels: チャンネルごとのサンプル。窓の点数（`windowSize`）に揃えて渡す。
    static func bandLevels(channels: [[Float]], sampleRate: Double, bandCount: Int) -> [Double] {
        let ranges = SpectrumBands.ranges(count: bandCount)
        guard !ranges.isEmpty, let first = channels.first, first.count >= 2 else {
            return Array(repeating: 0, count: ranges.count)
        }
        let size = first.count
        let log2n = vDSP_Length(log2(Double(size)).rounded())
        guard size == 1 << Int(log2n), let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return Array(repeating: 0, count: ranges.count)
        }
        defer { vDSP_destroy_fftsetup(setup) }

        // 平均した 1 本の音に、ハン窓を掛ける。
        var mono = [Float](repeating: 0, count: size)
        for channel in channels where channel.count == size { vDSP_vadd(mono, 1, channel, 1, &mono, 1, vDSP_Length(size)) }
        var divisor = Float(channels.count)
        vDSP_vsdiv(mono, 1, &divisor, &mono, 1, vDSP_Length(size))
        var hann = [Float](repeating: 0, count: size)
        for index in 0..<size { hann[index] = 0.5 * (1 - cos(2 * Float.pi * Float(index) / Float(size))) }
        vDSP_vmul(mono, 1, hann, 1, &mono, 1, vDSP_Length(size))
        var windowEnergy: Float = 0
        vDSP_svesq(hann, 1, &windowEnergy, vDSP_Length(size))

        let half = size / 2
        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var power = [Double](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realPointer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!)
                mono.withUnsafeBufferPointer { pointer in
                    pointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                for bin in 1..<half {
                    // vDSP の実数 FFT は真の DFT の 2 倍の値を返す。
                    let re = Double(realPointer[bin]) / 2
                    let im = Double(imaginaryPointer[bin]) / 2
                    power[bin] = re * re + im * im
                }
            }
        }

        let nyquist = sampleRate / 2
        let binWidth = sampleRate / Double(size)
        return ranges.map { range in
            // ナイキスト周波数より上に範囲の半分以上がかかる帯域は 0。
            let covered = min(range.high, nyquist) - range.low
            guard covered > 0, covered >= (range.high - range.low) / 2 else { return 0 }
            var energy = 0.0
            for bin in 1..<half {
                let frequency = Double(bin) * binWidth
                if frequency >= range.low && frequency < range.high { energy += power[bin] }
            }
            // 片側スペクトルの合計エネルギー → 窓で補正した二乗平均 → 正弦波の振幅。
            let meanSquare = 2 * energy / Double(size) / Double(windowEnergy)
            return level(amplitude: (2 * meanSquare).squareRoot())
        }
    }
}

/// 値は上がるときは即座に反映し、下がるときは 100 から 0 まで 500 ミリ秒の速さで落とす。
/// ピークは、現在の値がピークを超えるたびに上げてホールド時間を数え直し、ホールド時間のあいだ動かず、
/// それを過ぎると 1 秒で 100 の速さで落ちる（途中で現在の値に追いつかれたら、そこからまた同じ動きを始める）。
struct SpectrumLevelTracker {
    static let fallPerSecond = 100.0 / 0.5
    static let peakFallPerSecond = 100.0

    var holdSeconds: Double
    private(set) var levels: [Double] = []
    private(set) var peaks: [Double] = []
    private var holdUntil: [Double] = []
    private var lastTime: Double?

    init(holdMilliseconds: Int = 500) {
        holdSeconds = Double(max(0, min(10_000, holdMilliseconds))) / 1000
    }

    mutating func update(measured: [Double], at time: Double) {
        let dt = lastTime.map { max(0, time - $0) } ?? 0
        lastTime = time
        if levels.count != measured.count {
            levels = Array(repeating: 0, count: measured.count)
            peaks = Array(repeating: 0, count: measured.count)
            holdUntil = Array(repeating: 0, count: measured.count)
        }
        for index in measured.indices {
            levels[index] = max(measured[index], levels[index] - Self.fallPerSecond * dt)
            if holdSeconds == 0 {
                peaks[index] = levels[index]
            } else if levels[index] >= peaks[index] {
                peaks[index] = levels[index]
                holdUntil[index] = time + holdSeconds
            } else if time > holdUntil[index] {
                peaks[index] = max(levels[index], peaks[index] - Self.peakFallPerSecond * dt)
            }
        }
    }

    mutating func reset() {
        levels = levels.map { _ in 0 }
        peaks = peaks.map { _ in 0 }
        lastTime = nil
    }
}

struct SpectrumReport: Equatable {
    var filename: String
    var bandCount: Int
    var channelLevels: [Int]
    var channelPeaks: [Int]
    var bandLevels: [Int]
    var bandPeaks: [Int]
    var positionMilliseconds: Int
    /// 周期的に測定された無音と、間引かない開始・終了通知を区別する。
    var isBoundary = false

    /// OnSoundSpectrum の ReferenceN。配列はバイト値1区切り。帯域なしのときは R4・R5 が空。
    var references: [String: String] {
        let separator = "\u{1}"
        func join(_ values: [Int]) -> String { values.map(String.init).joined(separator: separator) }
        return [
            "Reference0": filename,
            "Reference1": String(bandCount),
            "Reference2": join(channelLevels),
            "Reference3": join(channelPeaks),
            "Reference4": join(bandLevels),
            "Reference5": join(bandPeaks),
            "Reference6": String(positionMilliseconds)
        ]
    }
}

/// 1つの再生インスタンスの測定と通知。状態とコールバックはメインキューで扱う。
final class SoundSpectrumEngine {
    static let maximumChannels = 8

    static func boundedInterval(_ interval: Int) -> Int {
        interval <= 0 ? 0 : max(20, min(1000, interval))
    }

    let filename: String
    private let fileURL: URL?
    private let readsContainerAudio: Bool
    private let position: () -> TimeInterval
    private let isPlaying: () -> Bool
    private let volume: () -> Float
    private let channelCount: () -> Int?
    private let isBusy: () -> Bool
    private let report: (SpectrumReport) -> Void

    private(set) var interval: Int?
    private(set) var bandCount = 10
    private var skipBusy = false
    private var playbackStarted = false
    private var paused = false
    private var channelTracker = SpectrumLevelTracker()
    private var bandTracker = SpectrumLevelTracker()
    private var timer: DispatchSourceTimer?
    private var timerGeneration: UInt64 = 0
    private var triedOpeningSource = false
    private var file: AVAudioFile?
    private var fileBuffer: AVAudioPCMBuffer?
    private var containerPCM: SoundSpectrumContainerPCM?
    private var containerRead: Task<Void, Never>?
    private var lastReport: SpectrumReport?

    init(filename: String,
         fileURL: URL?,
         readsContainerAudio: Bool = false,
         position: @escaping () -> TimeInterval,
         isPlaying: @escaping () -> Bool,
         volume: @escaping () -> Float = { 1 },
         channelCount: @escaping () -> Int? = { nil },
         isBusy: @escaping () -> Bool = { false },
         report: @escaping (SpectrumReport) -> Void) {
        self.filename = filename
        self.fileURL = fileURL
        self.readsContainerAudio = readsContainerAudio
        self.position = position
        self.isPlaying = isPlaying
        self.volume = volume
        self.channelCount = channelCount
        self.isBusy = isBusy
        self.report = report
    }

    deinit {
        timer?.cancel()
        containerRead?.cancel()
    }

    func configure(_ options: SoundPlaybackOptions) {
        configure(interval: options.spectrum, bands: options.spectrumBands,
                  holdMilliseconds: options.spectrumHold, skipBusy: options.spectrumSkipBusy)
    }

    func configure(interval requestedInterval: Int?, bands: Int?, holdMilliseconds: Int?, skipBusy: Bool? = nil) {
        if let skipBusy { self.skipBusy = skipBusy }
        if let holdMilliseconds {
            channelTracker.holdSeconds = Double(max(0, min(10_000, holdMilliseconds))) / 1000
            bandTracker.holdSeconds = channelTracker.holdSeconds
        }
        let oldInterval = interval
        if let requestedInterval {
            let updated = Self.boundedInterval(requestedInterval)
            interval = updated == 0 ? nil : updated
        }
        if interval == nil {
            cancelTimer()
            if let bands { bandCount = SpectrumBands.nearestSupported(bands) }
            finishReporting()
            return
        }
        if let bands { bandCount = SpectrumBands.nearestSupported(bands) }
        if interval != oldInterval { cancelTimer() }
        startTimerIfNeeded()
    }

    func beginPlayback(paused: Bool = false) {
        guard !playbackStarted else { return }
        playbackStarted = true
        self.paused = paused
        startTimerIfNeeded()
    }

    func setPaused(_ paused: Bool) {
        self.paused = paused
        if paused {
            cancelTimer()
        } else {
            startTimerIfNeeded()
        }
    }

    func endPlayback() {
        playbackStarted = false
        paused = false
        cancelTimer()
        finishReporting()
    }

    private func cancelTimer() {
        timerGeneration &+= 1
        timer?.cancel()
        timer = nil
    }

    private func startTimerIfNeeded() {
        guard playbackStarted, !paused, let interval, timer == nil else { return }
        let generation = timerGeneration
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(interval), repeating: .milliseconds(interval), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, self.timerGeneration == generation else { return }
            self.tick()
        }
        self.timer = timer
        timer.resume()
        if isPlaying() { startReportingIfSupported() }
    }

    @discardableResult
    private func startReportingIfSupported() -> Bool {
        prepareSource()
        guard file != nil || containerPCM != nil || bandCount == 0 else { return false }
        guard lastReport == nil else { return true }
        let count = file.map { Int($0.processingFormat.channelCount) } ?? containerPCM?.channelCount
            ?? channelCount() ?? 1
        publish(zeroReport(channels: max(1, min(count, Self.maximumChannels)), bands: bandCount, position: 0))
        return false
    }

    private func finishReporting() {
        guard let lastReport else { return }
        self.lastReport = nil
        channelTracker.reset()
        bandTracker.reset()
        let terminalBands = file != nil || containerPCM != nil || bandCount == 0 ? bandCount : lastReport.bandCount
        deliver(zeroReport(channels: lastReport.channelLevels.count, bands: terminalBands,
                           position: lastReport.positionMilliseconds))
    }

    private func tick() {
        guard isPlaying(), startReportingIfSupported() else { return }
        let seconds = position()
        guard seconds.isFinite, seconds >= 0,
              let milliseconds = Int(exactly: (seconds * 1000).rounded()) else { return }
        let measured = measure(at: seconds)
        guard let measuredChannels = measured?.channels ?? (bandCount == 0
            ? Array(repeating: 0, count: lastReport?.channelLevels.count ?? 1)
            : nil) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        channelTracker.update(measured: measuredChannels, at: now)
        bandTracker.update(measured: measured?.bands ?? [], at: now)
        // 測定とホールドは続け、周期通知だけを間引く。終了位置には最後に配信した値を使う。
        guard !skipBusy || !isBusy() else { return }
        publish(SpectrumReport(
            filename: filename, bandCount: bandCount,
            channelLevels: channelTracker.levels.map { Int($0.rounded()) },
            channelPeaks: channelTracker.peaks.map { Int($0.rounded()) },
            bandLevels: bandTracker.levels.map { Int($0.rounded()) },
            bandPeaks: bandTracker.peaks.map { Int($0.rounded()) },
            positionMilliseconds: milliseconds
        ))
    }

    private func publish(_ payload: SpectrumReport) {
        lastReport = payload
        deliver(payload)
    }

    private func deliver(_ payload: SpectrumReport) {
        if Thread.isMainThread {
            report(payload)
        } else {
            DispatchQueue.main.async { [report] in report(payload) }
        }
    }

    private func zeroReport(channels: Int, bands: Int, position: Int) -> SpectrumReport {
        let channelZeros = Array(repeating: 0, count: channels)
        let bandZeros = Array(repeating: 0, count: bands)
        return SpectrumReport(
            filename: filename, bandCount: bands,
            channelLevels: channelZeros, channelPeaks: channelZeros,
            bandLevels: bandZeros, bandPeaks: bandZeros, positionMilliseconds: position,
            isBoundary: true
        )
    }

    private func prepareSource() {
        guard !triedOpeningSource, let fileURL, fileURL.isFileURL else { return }
        triedOpeningSource = true
        if let source = try? AVAudioFile(forReading: fileURL, commonFormat: .pcmFormatFloat32, interleaved: false),
           source.processingFormat.sampleRate > 0, (1...32).contains(source.processingFormat.channelCount),
           let buffer = AVAudioPCMBuffer(
            pcmFormat: source.processingFormat,
            frameCapacity: AVAudioFrameCount(SpectrumAnalyzer.windowSize(sampleRate: source.processingFormat.sampleRate))
           ), buffer.floatChannelData != nil {
            file = source
            fileBuffer = buffer
        } else if readsContainerAudio {
            // 動画コンテナのデコードはメインキューの再生を止めない。
            containerRead = Task.detached(priority: .utility) { [weak self] in
                let decoded = await SoundSpectrumContainerPCM.read(from: fileURL)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in self?.containerPCM = decoded }
            }
        }
    }

    private func measure(at seconds: TimeInterval) -> (channels: [Double], bands: [Double])? {
        let samples: [[Float]]
        let sampleRate: Double
        if let file, let fileBuffer {
            sampleRate = file.processingFormat.sampleRate
            guard let window = measureFile(file, buffer: fileBuffer, at: seconds) else { return nil }
            samples = window
        } else if let containerPCM {
            sampleRate = containerPCM.sampleRate
            guard let window = containerPCM.window(at: seconds) else { return nil }
            samples = window
        } else {
            return nil
        }
        let requestedVolume = volume()
        let gain = requestedVolume.isFinite ? max(0, min(1, requestedVolume)) : 0
        let scaled = gain == 1 ? samples : samples.map { channel in channel.map { $0 * gain } }
        let channels = SpectrumAnalyzer.channelLevels(channels: Array(scaled.prefix(Self.maximumChannels)))
        let bands = bandCount == 0 ? [] : SpectrumAnalyzer.bandLevels(channels: scaled, sampleRate: sampleRate, bandCount: bandCount)
        return (channels, bands)
    }

    private func measureFile(_ file: AVAudioFile, buffer: AVAudioPCMBuffer, at seconds: TimeInterval) -> [[Float]]? {
        let format = file.processingFormat
        let size = Int(buffer.frameCapacity)
        let channels = Int(format.channelCount)
        // 窓は現在位置で終わる。ファイルの先頭で不足する分は無音にする。
        guard let requestedEnd = AVAudioFramePosition(exactly: (seconds * format.sampleRate).rounded(.down)),
              requestedEnd >= 0, file.length >= 0 else { return nil }
        let end = min(requestedEnd, file.length)
        let start = max(0, end - AVAudioFramePosition(size))
        let available = AVAudioFrameCount(end - start)
        var window = Array(repeating: Array(repeating: Float.zero, count: size), count: channels)
        guard available > 0 else { return window }
        file.framePosition = start
        do { try file.read(into: buffer, frameCount: available) } catch { return nil }
        guard let data = buffer.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        for channel in 0..<channels {
            for index in 0..<frames { window[channel][size - frames + index] = data[channel][index] }
        }
        return window
    }
}

/// AVAudioFile で開けないローカル動画コンテナ向けの最初の音声トラック。
/// 独立した読み取りなのでプレイヤーの pan や出力デバイスへ影響しない。
struct SoundSpectrumContainerPCM {
    let sampleRate: Double
    let channelCount: Int
    private let interleaved: [Float]

    static func read(from url: URL) async -> Self? {
        guard url.isFileURL else { return nil }
        let asset = AVURLAsset(url: url)
        let track: AVAssetTrack?
        if #available(macOS 12.0, *) {
            track = (try? await asset.loadTracks(withMediaType: .audio))?.first
        } else {
            track = asset.tracks(withMediaType: .audio).first
        }
        guard let track, !Task.isCancelled, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let maxValues = 64 * 1024 * 1024 / MemoryLayout<Float>.stride
        var sampleRate: Double = 0
        var channels = 0
        var values: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            guard !Task.isCancelled,
                  let description = CMSampleBufferGetFormatDescription(sample),
                  let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  let data = CMSampleBufferGetDataBuffer(sample),
                  format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
                  format.mSampleRate.isFinite, format.mSampleRate > 0,
                  (1...32).contains(Int(format.mChannelsPerFrame)) else { return nil }
            let count = Int(format.mChannelsPerFrame)
            guard channels == 0 || (channels == count && sampleRate == format.mSampleRate) else { return nil }
            channels = count
            sampleRate = format.mSampleRate
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard timestamp.isFinite,
                  let frame = Int(exactly: (timestamp * sampleRate).rounded()),
                  frame >= 0, frame <= maxValues / channels else { return nil }
            let offset = frame * channels
            let bytes = CMBlockBufferGetDataLength(data)
            let bytesPerFrame = MemoryLayout<Float>.stride * channels
            guard bytes % bytesPerFrame == 0,
                  bytes / bytesPerFrame == CMSampleBufferGetNumSamples(sample) else { return nil }
            let sampleCount = bytes / MemoryLayout<Float>.stride
            guard sampleCount <= maxValues - offset else { return nil }
            let end = offset + sampleCount
            if end > values.count {
                values.append(contentsOf: repeatElement(Float.zero, count: end - values.count))
            }
            if sampleCount == 0 { continue }
            let status = values.withUnsafeMutableBufferPointer { buffer in
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes,
                                           destination: buffer.baseAddress!.advanced(by: offset))
            }
            guard status == kCMBlockBufferNoErr else { return nil }
        }
        guard reader.status == .completed, channels > 0, !values.isEmpty else { return nil }
        return Self(sampleRate: sampleRate, channelCount: channels, interleaved: values)
    }

    func window(at seconds: TimeInterval) -> [[Float]]? {
        let size = SpectrumAnalyzer.windowSize(sampleRate: sampleRate)
        guard let requestedEnd = Int(exactly: (seconds * sampleRate).rounded(.down)), requestedEnd >= 0 else { return nil }
        let end = min(requestedEnd, interleaved.count / channelCount)
        let start = max(0, end - size)
        var window = Array(repeating: Array(repeating: Float.zero, count: size), count: channelCount)
        for channel in 0..<channelCount {
            for frame in start..<end {
                window[channel][size - end + frame] = interleaved[frame * channelCount + channel]
            }
        }
        return window
    }
}
