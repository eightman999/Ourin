import Foundation

/// 偽春菜期の台本の表。`piro.dll` の `getscript` と同じ規則で引く。
///
/// ```
/// #キー          `#` で始まる行がキー
/// 値             次の行から、空行か `#` の行の手前までを区切りなしでつないだものが値
/// #別のキー
/// count3         値が `count` と数字なら、キーの後ろに 0〜2 の乱数を付けて引き直す
/// ```
/// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §7.3
struct NiseHarunaScriptTable: Equatable {
    private(set) var lines: [String]

    init(lines: [String] = []) {
        self.lines = lines
    }

    /// 1 ファイル分の内容から表を作る。先頭の `[SAKURA]` は取り除く。
    init(data: Data) {
        self.lines = NiseHarunaText.droppingSignature(NiseHarunaText.lines(data))
    }

    /// 末尾に足す。`script0.dat`〜`script7.dat` と、プラグインの定義がこの順で入る。
    mutating func append(_ data: Data) {
        lines.append(contentsOf: NiseHarunaText.droppingSignature(NiseHarunaText.lines(data)))
    }

    /// 先頭に足す。人格フォルダの上書きが既存の台本より優先される。
    mutating func prepend(_ data: Data) {
        lines.insert(contentsOf: NiseHarunaText.droppingSignature(NiseHarunaText.lines(data)), at: 0)
    }

    /// 台本を引く。`key` は `#` を含めて渡す。
    ///
    /// - Parameter random: 上限 n を受けて 0..<n の整数を返す。元の実装は Delphi の `Random(n)`。
    /// - Returns: 見つからない場合と値が空の場合は `nil`。
    func value(forKey key: String, random: (Int) -> Int = { $0 > 0 ? Int.random(in: 0..<$0) : 0 }) -> String? {
        var key = key
        var triedFallback = false
        // `count` で引き直すたびにキーが伸びるので、表が有限なら必ず止まる。
        while true {
            var found: String?
            var redirected = false
            switch lookup(key) {
            case .aborted:
                return nil
            case .missing:
                break
            case .value(let value):
                // 値が `count` で始まり、Shift_JIS で 8 バイト以下なら N 択。
                if value.hasPrefix("count"), Self.byteCount(value) <= 8 {
                    // 数字でなければ、元の実装は例外になって何も返さない。
                    guard let choices = Self.delphiInt(String(value.dropFirst(5))) else { return nil }
                    key += String(choices > 0 ? random(choices) : 0)
                    redirected = true
                } else {
                    found = value
                }
            }
            // ` etc` を付けた後は 1 回引いたら必ず終わる。そこで `count` に当たっても引き直さない。
            if triedFallback || found != nil {
                return found.flatMap { $0.isEmpty ? nil : $0 }
            }
            if !redirected {
                key += " etc"
                triedFallback = true
            }
        }
    }

    private enum Lookup {
        case missing
        /// キーが最後の行にある。元の実装は範囲外の行を読んで例外になり、何も返さない。
        case aborted
        case value(String)
    }

    /// 最初に一致したキーの値。キーは完全一致で、大文字と小文字を区別する。
    private func lookup(_ key: String) -> Lookup {
        guard key.hasPrefix("#"), let index = lines.firstIndex(of: key) else { return .missing }
        // キーの直後の行は、空行でも `#` の行でも無条件に値へ入る（元の実装のとおり）。
        guard index + 1 < lines.count else { return .aborted }
        var value = lines[index + 1]
        var next = index + 2
        while next < lines.count {
            let line = lines[next]
            if line.isEmpty || line.hasPrefix("#") { break }
            value += line
            next += 1
        }
        return .value(value)
    }

    private static func byteCount(_ text: String) -> Int {
        text.data(using: NiseHarunaText.encoding)?.count ?? text.utf8.count
    }

    /// Delphi の `StrToInt` と同じ範囲を受ける。先頭の空白、符号、`$`・`0x` の 16 進。
    private static func delphiInt(_ text: String) -> Int? {
        var body = Substring(text.drop { $0 == " " })
        var negative = false
        if body.hasPrefix("-") { negative = true; body = body.dropFirst() }
        else if body.hasPrefix("+") { body = body.dropFirst() }
        let value: Int?
        if body.hasPrefix("$") { value = Int(body.dropFirst(), radix: 16) }
        else if body.lowercased().hasPrefix("0x") { value = Int(body.dropFirst(2), radix: 16) }
        else { value = body.allSatisfy(\.isASCII) ? Int(body) : nil }
        guard let value, body.first != "-", body.first != "+" else { return nil }
        return negative ? -value : value
    }

    /// 表にあるキーの一覧（出現順、重複あり）。診断用。
    var keys: [String] {
        lines.filter { $0.hasPrefix("#") }
    }
}

/// `キー,値` の行でできた設定ファイル（`descript.txt`、`profile/*.dat`、`runonce.dat`）。
struct NiseHarunaProfile: Equatable {
    private(set) var lines: [String]

    init(data: Data) {
        self.lines = NiseHarunaText.droppingSignature(NiseHarunaText.lines(data))
    }

    /// 最初に見つかった行の値。行をカンマで分けた 2 番目の欄を返す。3 番目以降の欄は含めない。
    func value(forKey key: String) -> String? {
        for line in lines {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            if fields.first.map(String.init) == key, fields.count > 1 {
                return String(fields[1])
            }
        }
        return nil
    }

    var keys: [String] {
        lines.compactMap { $0.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) }
    }
}
