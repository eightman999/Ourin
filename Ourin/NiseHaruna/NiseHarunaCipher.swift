import Foundation

/// 偽春菜期（phase 28.08 以降）の配布物が使う暗号化。
///
/// Delphi の乱数列（`seed = seed * 0x08088405 + 1`、上位 8 ビット）との XOR で、
/// 種は「ファイルサイズ × 倍率」。ヘッダーもチェックサムもなく、同じ操作で暗号化もできる。
/// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §7.1
enum NiseHarunaCipher {
    /// 種に掛ける倍率。読む側がファイルの置き場所と拡張子で使い分ける。
    enum Kind: UInt32, Equatable {
        /// `data/*.dat`、`data/*.dap`
        case data = 1
        /// 拡張子が `.db` で始まる画像。phase 35 の `sakura.dll` だけが扱う（実物は未確認）。
        case legacyImage = 2
        /// `profile/*.dat`
        case profile = 3
        /// `.ddt`、`.ddp`、`.ddw`（プラグインと人格フォルダの上書き）
        case override = 4
    }

    /// 復号と暗号化の両方を行う。
    static func transform(_ data: Data, kind: Kind) -> Data {
        var seed = UInt32(truncatingIfNeeded: data.count) &* kind.rawValue
        var output = Data(count: data.count)
        output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                for index in 0..<input.count {
                    seed = seed &* 0x0808_8405 &+ 1
                    out[index] = input[index] ^ UInt8(truncatingIfNeeded: seed >> 24)
                }
            }
        }
        return output
    }

    /// 配布物の中の相対パスから暗号化の種別を決める。`nil` は平文。
    ///
    /// 元の本体は拡張子の大文字と小文字を区別する。ここでも小文字の拡張子だけを暗号化として扱う。
    static func kind(forRelativePath path: String) -> Kind? {
        let components = path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/").map(String.init)
        guard let name = components.last, let dot = name.lastIndex(of: ".") else { return nil }
        let ext = String(name[name.index(after: dot)...])
        let stem = String(name[..<dot])
        let directory = components.dropLast().last?.lowercased()

        switch ext {
        case "dap":
            return .data
        case "ddt", "ddp", "ddw":
            return .override
        case "dat":
            if directory == "profile" { return .profile }
            return isPlainDataFile(stem: stem) ? nil : .data
        default:
            return ext.hasPrefix("db") && ext.count == 3 ? .legacyImage : nil
        }
    }

    /// `data/` に置かれるが暗号化されない `.dat`。
    /// `surface*r.dat`（ウィンドウの形）、`surface*s.dat`（当たり判定）、
    /// `surface*a.dat`（アニメーション）、`surface*f.dat`（オフセット）、`runonce.dat`。
    private static func isPlainDataFile(stem: String) -> Bool {
        if stem == "runonce" { return true }
        guard stem.hasPrefix("surface"), let last = stem.last else { return false }
        return stem.count > "surface".count && "rsaf".contains(last)
    }
}

/// 偽春菜期のテキスト。Shift_JIS（CP932）で、行は CR・LF・CRLF のどれでも区切れる。
enum NiseHarunaText {
    static let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringConvertWindowsCodepageToEncoding(932)
    ))

    /// Delphi の `TStrings.LoadFromStream` と同じ規則で行に分ける。
    /// 最初の NUL で打ち切り、末尾の改行は空行を作らない。
    static func lines(_ data: Data) -> [String] {
        var result: [String] = []
        var line = Data()
        var index = data.startIndex
        let end = data.firstIndex(of: 0) ?? data.endIndex
        func flush() {
            result.append(String(data: line, encoding: encoding)
                ?? String(decoding: line, as: UTF8.self))
            line.removeAll(keepingCapacity: true)
        }
        while index < end {
            let byte = data[index]
            if byte == 0x0D || byte == 0x0A {
                flush()
                index = data.index(after: index)
                if byte == 0x0D, index < end, data[index] == 0x0A {
                    index = data.index(after: index)
                }
            } else {
                line.append(byte)
                index = data.index(after: index)
            }
        }
        if !line.isEmpty { flush() }
        return result
    }

    /// 先頭行が識別行 `[SAKURA]` なら取り除く。
    static func droppingSignature(_ lines: [String]) -> [String] {
        lines.first == "[SAKURA]" ? Array(lines.dropFirst()) : lines
    }
}
