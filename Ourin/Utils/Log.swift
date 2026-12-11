import Foundation

enum Log {
    /// 詳細ログ。既定はオフで、`defaults write <bundle id> OurinVerboseLogging -bool true` で有効にする。
    /// 1フレームに数万タグを流すゴースト（SSP_DOOM 等）では、タグごとの NSLog が
    /// 再生時間の大半を占めるため、常時オンにはしない。
    static var verbose: Bool { LogSettings.shared.verbose }

    /// デバッグ出力が実際にどこかへ書かれるか。false の間は `debug` の引数を評価しない。
    static var debugEnabled: Bool { LogSettings.shared.verbose || LogSettings.shared.fileLogging }

    static func info(_ message: String) {
        NSLog("%@", message)
        LogFileSink.shared.write(level: "INFO", message: message)
    }

    /// 文字列補間は出力先がある時だけ評価する。
    static func debug(_ message: @autoclosure () -> String) {
        let settings = LogSettings.shared
        let verbose = settings.verbose
        guard verbose || settings.fileLogging else { return }
        let text = message()
        if verbose { NSLog("%@", text) }
        LogFileSink.shared.write(level: "DEBUG", message: text)
    }

    static func error(_ message: String) {
        NSLog("%@", message)
        LogFileSink.shared.write(level: "ERROR", message: message)
    }
}

/// ログ関連の UserDefaults を保持する。`UserDefaults` の参照は呼び出しごとに
/// 辞書検索とロックを伴うため、変更通知で更新する値を読む。
final class LogSettings {
    static let shared = LogSettings()

    private let lock = NSLock()
    private var cachedVerbose = false
    private var cachedFileLogging = false
    private var observer: NSObjectProtocol?

    var verbose: Bool { lock.withLock { cachedVerbose } }
    var fileLogging: Bool { lock.withLock { cachedFileLogging } }

    private init() {
        reload()
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.reload()
        }
    }

    func reload() {
        let defaults = UserDefaults.standard
        let verbose = defaults.bool(forKey: "OurinVerboseLogging")
        let fileLogging = defaults.bool(forKey: "OurinEnableFileLogging")
        lock.withLock {
            cachedVerbose = verbose
            cachedFileLogging = fileLogging
        }
    }
}

/// "OurinEnableFileLogging" が有効な場合に、ログをファイルへ追記するシンク。
/// 遅延 FileHandle を保持し、スレッド安全にアクセスする。
final class LogFileSink {
    static let shared = LogFileSink()

    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var resolvedPath: String?

    private init() {}

    /// "OurinEnableFileLogging" が true の場合のみファイルへ追記する。
    /// パスは "OurinLogOutputPath"、未設定時は既定の ~/Library/Logs/Ourin/ourin.log を使う。
    func write(level: String, message: String) {
        guard LogSettings.shared.fileLogging else { return }

        lock.lock()
        defer { lock.unlock() }

        guard let handle = resolvedFileHandle() else { return }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] [\(level)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        handle.seekToEndOfFile()
        handle.write(data)
    }

    /// "OurinLogOutputPath" 未設定時のデフォルトパス（~/Library/Logs/Ourin/ourin.log 相当）。
    static var defaultLogPath: String {
        NSHomeDirectory() + "/Library/Logs/Ourin/ourin.log"
    }

    /// 設定に応じたログファイルパスを解決する（テストからも参照できるよう公開）。
    static func currentLogPath() -> String {
        let saved = UserDefaults.standard.string(forKey: "OurinLogOutputPath")
        if let saved, !saved.isEmpty { return saved }
        return defaultLogPath
    }

    /// テストや設定変更時にキャッシュされた FileHandle を破棄する。
    func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        fileHandle?.closeFile()
        fileHandle = nil
        resolvedPath = nil
    }

    private func resolvedFileHandle() -> FileHandle? {
        let path = LogFileSink.currentLogPath()

        if let handle = fileHandle, resolvedPath == path {
            return handle
        }

        // パスが変わった場合は既存ハンドルを閉じて開き直す
        fileHandle?.closeFile()
        fileHandle = nil
        resolvedPath = nil

        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            fileHandle = handle
            resolvedPath = path
            return handle
        } catch {
            NSLog("LogFileSink: failed to open log file at \(path): \(error.localizedDescription)")
            return nil
        }
    }
}
