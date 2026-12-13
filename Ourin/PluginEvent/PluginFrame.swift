import Foundation

/// PLUGIN/2.0M の SecurityLevel ヘッダ値
/// - local: アプリ内部で発生したイベント（既定）
/// - external: SSTP 経由など外部由来で中継されたイベント
enum PluginSecurityLevel: String {
    case local
    case external
}

/// PLUGIN/2.0M フレーム構築用構造体
struct PluginFrame {
    /// イベント ID
    var id: String
    /// Reference パラメータ群
    var references: [String] = []
    /// 送信時の文字コード（既定 UTF-8）
    var charset: String = "UTF-8"
    /// GET か NOTIFY かを示す
    var notify: Bool = false
    /// SecurityLevel ヘッダ値（既定 local。SSTP 中継等では external を指定）
    var securityLevel: PluginSecurityLevel = .local
    /// Sender ヘッダ値。ゴースト発ならゴースト名、ホスト発なら空欄（UKADOC PLUGIN/2.0）。
    var sender: String = PluginFrame.hostSender

    static let hostSender = ""
    static let protocolVersion = "PLUGIN/2.0"
    static let talkReasons: Set<String> = [
        "break", "communicate", "sstp-send", "owned",
        "remote", "notranslate", "plugin-script", "plugin-event"
    ]

    // A SHIORI Reference or script can include a literal line break. It must
    // never create a second header or terminate a PLUGIN frame.
    static func headerValue(_ value: String) -> String {
        guard value.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else { return value }
        return value.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\0", with: " ")
    }

    /// Preserve all six positions, including empty ones. Some plugins
    /// consume these as an ordered list instead of looking up each name.
    static func otherGhostTalkReferences(ghostName: String, baseName: String, reasons: String,
                                         eventID: String, script: String, refs: [String]) -> [String] {
        [ghostName, baseName, reasons, eventID, script, ListDelimiter.join(refs)]
    }

    /// SSP の Language ヘッダ（data/language/*/descript.txt の locale）と同じ英語名を返す。
    static func languageHeader(preferred: [String] = Locale.preferredLanguages) -> String {
        let code = (preferred.first ?? "ja").lowercased()
        if code.hasPrefix("ja") { return "Japanese" }
        if code.hasPrefix("zh-hant") || code.hasPrefix("zh-tw") || code.hasPrefix("zh-hk") { return "Chinese-Traditional" }
        if code.hasPrefix("zh") { return "Chinese-Simplified" }
        if code.hasPrefix("ko") { return "Hangeoul" }
        return "English"
    }

    /// 文字列フレームを組み立てる
    func build() -> String {
        var lines: [String] = []
        let method = notify ? "NOTIFY" : "GET"
        // SSP 本体（sp_plugin）の要求行は "GET PLUGIN/2.0" / "NOTIFY PLUGIN/2.0"。
        // 要求行を完全一致で判定するプラグインがあるため "2.0M" は付けない。
        lines.append("\(method) \(PluginFrame.protocolVersion)")
        lines.append("Charset: \(Self.headerValue(charset))")
        lines.append("ID: \(Self.headerValue(id))")
        lines.append("Sender: \(Self.headerValue(sender))")
        lines.append("SecurityLevel: \(securityLevel.rawValue)")
        lines.append("Language: \(PluginFrame.languageHeader())")
        for (i, ref) in references.enumerated() {
            lines.append("Reference\(i): \(Self.headerValue(ref))")
        }
        lines.append("")
        // CRLF 区切りで末尾にも CRLF
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}
