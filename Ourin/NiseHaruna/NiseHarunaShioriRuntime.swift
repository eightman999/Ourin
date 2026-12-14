import AppKit
import Foundation

/// 偽春菜期の本体（`sakura.exe`）の役を務める SHIORI 実行系。
///
/// Ourin のイベントを、当時の本体が台本（`script.dat`）から引いていたキーへ変換する。
/// ランダムトークと応答は `NiseHarunaSentenceGenerator`（`shiori.dll` の Swift 実装）が作る。
/// プロセスの中で動き、DLL は呼ばない。
/// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §6、§9
final class NiseHarunaShioriRuntime: GhostShioriRuntime {
    let kind: ShioriRuntimeKind = .niseHaruna
    var resourceManager: ResourceManager?

    /// ランダムトークの頻度（元の設定 `aitalkseed`。既定 3、範囲 0〜3）。
    /// 分が変わるたびに `MaiRandom(値) == 0` なら話す。0 で話さない。
    var talkSeed = 3
    /// 試験で差し替える。
    var now: () -> Date = Date.init
    /// 一様な乱数（0 以上 n 未満）。台本の `countN` などに使う。
    var chance: (Int) -> Int = { $0 > 0 ? Int.random(in: 0..<$0) : 0 }
    /// 0 以上 1 以下の乱数。本体の判定（`MaiRandom`）に使う。
    var unit: () -> Double = { Double.random(in: 0...1) }

    private let lock = NSLock()
    private var script: NiseHarunaScriptTable?
    private var generator: NiseHarunaSentenceGenerator?
    private var surfaces: Set<Int> = []
    private var names = (ghost: "偽春菜", sakura: "さくら", kero: "うにゅう")
    private let friendName = "ぷちこ"
    /// 台本の `%by`・`%bm`・`%bd`。元の本体は起動のたびに乱数で決める。
    private var birth = (year: 1900, month: 1, day: 1)
    /// 台本の `%c`（呼び名）、`%0`（姓）、`%1`（名）。元の本体は設定画面で入力させる。
    var userCallName = NSFullUserName()
    var userFamilyName = ""
    var userGivenName = NSFullUserName()
    var screenSize: () -> CGSize = { NSScreen.main?.frame.size ?? CGSize(width: 1024, height: 768) }
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var headStrokes = 0
    private var bustStrokes = 0
    private var lastUptimeHour = 0
    /// phase 35 の本体の定型句（会話の応答の前・後・該当なし、話題の語に続ける一言）。利用者の手元の `sakura.exe` から読む。
    private var communicatePhrases: (prefix: String, suffix: String, fallback: String, topicLead: String)?
    /// ニュース（`news.dat` の行）と予定（`timing.dat` の行）。
    private var news: [String] = []
    private var schedule: [String] = []
    /// 話題の語。ニュースと SSTP GIVE の文から拾い、新しい 8 個だけ残す。
    private var topics: [String] = []
    /// 配布物に「初回起動は済んだ」と記録されているか（`profile/mainform.dat` の `firstboot,0`）。
    private var firstBootDone = false

    /// 取り込み後に変わる状態。配布物の写しは書き換えず、ゴーストの `profile/` に置く。
    private struct State: Codable {
        /// 次に読むニュースの行番号。
        var newsCounter = 0
        /// 実行済みの予定の台本（同じ台本の行は二度と実行しない）。
        var firedSchedules: [String] = []
    }
    private var state = State()
    private var stateURL: URL?

    var isLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return script != nil
    }

    /// 文生成が使えるか（`shiori.dll` が既知の版で、辞書が読めたか）。
    var canGenerateSentences: Bool {
        lock.lock(); defer { lock.unlock() }
        return generator != nil
    }

    @discardableResult
    func load(context: ShioriRuntimeLoadContext) -> Bool {
        guard let root = NiseHarunaGhostInstaller.distributionRoot(inGhost: context.ghostURL),
              let distribution = NiseHarunaDistribution(root: root),
              let table = try? distribution.scriptTable() else { return false }
        var sentences: NiseHarunaSentenceGenerator?
        do {
            sentences = try distribution.sentenceGenerator()
            let names = NiseHarunaGhostInstaller.names(of: distribution)
            sentences?.names = [names.sakura, names.kero, friendName].map(NiseHarunaSentenceGenerator.encode)
        } catch {
            // 未知の版の DLL や辞書の欠落。台本だけで動かす。
            Log.info("[NiseHaruna] Sentence generation unavailable: \(error)")
        }
        lock.lock()
        script = table
        generator = sentences
        surfaces = Set(distribution.surfaceIDs())
        names = NiseHarunaGhostInstaller.names(of: distribution)
        birth = (1900 + chance(100), chance(12) + 1, chance(30) + 1)
        lastUptimeHour = Int(uptime() / 3600)
        headStrokes = 0
        bustStrokes = 0
        communicatePhrases = Self.communicatePhrases(of: distribution)
        news = Self.newsLines(of: distribution)
        schedule = Self.textLines(of: distribution, "data/timing.dat")
        topics = []
        firstBootDone = (try? distribution.contents(of: "profile/mainform.dat"))
            .map { NiseHarunaProfile(data: $0).value(forKey: "firstboot") == "0" } ?? false
        stateURL = context.ghostRoot.appendingPathComponent("profile/niseharuna.json")
        state = stateURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        lock.unlock()
        return true
    }

    func unload() {
        lock.lock()
        script = nil
        generator = nil
        lock.unlock()
    }

    func request(method: String, id: String, headers: [String: String], refs: [String],
                 timeout: TimeInterval) -> ShioriRuntimeResponse? {
        lock.lock(); defer { lock.unlock() }
        guard script != nil else { return nil }
        // 胸をなでた回数は、話せるかどうかに関係なく毎秒 2 ずつ減る。
        if id == "OnSecondChange" { bustStrokes = max(0, bustStrokes - 2) }
        // SSTP GIVE の文書は話題の語を拾うだけで、何も話さない。
        if let document = headers["Document"], !document.isEmpty {
            collectTopics(from: document)
            return ShioriRuntimeResponse(ok: true, status: 204)
        }
        // 当時の本体に通知だけの呼び出しはない。値を返すものだけ扱う。
        guard method.uppercased() == "GET", let value = respond(to: id, refs: refs), !value.isEmpty else {
            return ShioriRuntimeResponse(ok: true, status: 204)
        }
        return ShioriRuntimeResponse(ok: true, status: 200, value: value)
    }

    // MARK: - イベントから台本へ

    private func respond(to event: String, refs: [String]) -> String? {
        func ref(_ index: Int) -> String { index < refs.count ? refs[index] : "" }
        switch event {
        case "OnFirstBoot":
            // 元の本体は、設定に「初回起動は済んだ」と書かれていなければ、起動の台本を `#firstboot` で置き換える。
            guard !firstBootDone, let first = getScript("#firstboot") else { return nil }
            return Self.showPartner + render("\\t\\c" + first)
        case "OnBoot":
            // 元の本体は相方を常に出している。Ourin は台本で触れるまで相方の窓を作らないので、先に出す。
            return bootScript().map { Self.showPartner + render($0) }
        case "OnClose":
            return closeScript().map(render)
        case "OnChoiceSelect":
            // 選択肢の ID は台本のキーそのもの（`#headattack copy` など）。
            // 空の ID は閉じるだけ、`http://` で始まる ID はブラウザーで開く。
            if ref(0) == Self.closeChoiceID { return "\\0\\b[-1]\\1\\b[-1]\\e" }
            if ref(0).hasPrefix("http://") || ref(0).hasPrefix("https://") {
                return "\\![open,browser,\(ref(0))]\\e"
            }
            return scriptValue(ref(0))
        case "OnChoiceTimeout":
            return scriptValue("#timeout alternate")
        case "OnHourTimeSignal":
            return scriptValue("#timemessage \(hour())")
        case "OnMinuteChange":
            // Reference3 が 1 のときだけ話してよい。
            guard ref(3) == "1" else { return nil }
            return minuteChanged()
        case "OnAITalk":
            return randomTalk()
        case "OnMouseMove":
            return stroke(region: ref(4))
        case "OnMouseDoubleClick":
            // 本体を左ボタンでダブルクリック。顔の上なら反応、それ以外はメニュー。
            guard ref(3) == "0" || ref(3).isEmpty, ref(5) == "0" || ref(5).isEmpty else { return nil }
            if ref(4) == "Face" { return scriptValue("#faceattack") }
            guard let menu = getScript("#mainmenu") else { return nil }
            return render((getScript("#mainmenu header") ?? "") + menu)
        case "OnCommunicate":
            return communicate(ref(1))
        default:
            return nil
        }
    }

    /// 相方（スコープ 1）をサーフェス 10 で出し、スコープを本体に戻す。
    static let showPartner = "\\1\\s[10]\\0"

    /// 起動と終了の台本は時刻で分かれる。
    static func timeBand(hour: Int) -> String {
        switch hour {
        case 20...23: return "early night"
        case 0...3: return "night"
        case 4...6: return "early morning"
        case 7...9: return "morning"
        default: return "etc"
        }
    }

    private func hour() -> Int {
        Calendar.current.component(.hour, from: now())
    }

    /// 本体の乱数 `MaiRandom(n) = Round(random() × (n − 1))`。両端の値は出にくい。
    private func maiRandom(_ bound: Int) -> Int {
        Int((unit() * Double(bound - 1)).rounded(.toNearestOrEven))
    }

    /// 起動の台本（変換前）。
    ///
    /// `MaiRandom(4)` が 3 ならバイオリズムの台本、それ以外は時間帯の台本。
    /// 夜中（0〜3 時）と早朝（4〜6 時）を除き、前に時刻か日付の一言（`#o'clock` か `#date`）と空行が付く。
    private func bootScript() -> String? {
        let band = Self.timeBand(hour: hour())
        let biorhythm = maiRandom(4) == 3
        let key = biorhythm ? "#bootup biorhythm check" : "#bootup " + band
        guard biorhythm || (band != "night" && band != "early morning") else { return getScript(key) }
        // 元の本体と同じく、前置きを先に作ってから本文を引く（乱数を引く順が変わる）。
        let preamble = getScript(maiRandom(2) == 0 ? "#o'clock" : "#date") ?? ""
        guard let body = getScript(key) else { return nil }
        return preamble + "\\n\\n" + body
    }

    /// 終了の台本（変換前）。時間帯の台本の後ろに、必ず `#terminate plus` が続く。
    private func closeScript() -> String? {
        guard let main = getScript("#terminate " + Self.timeBand(hour: hour())) else { return nil }
        return main + (getScript("#terminate plus") ?? "")
    }

    /// 分が変わったとき。予定、経過時間の台本、ニュース、ランダムトークの順に調べ、最初に当たったものだけを行う。
    private func minuteChanged() -> String? {
        let date = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: now())
        let minute = date.minute ?? 0
        if let scheduled = scheduledScript(date) { return scheduled }

        // 起動してからではなく、機械を起動してからの時間（時間単位）が変わったとき。
        let uptimeHour = Int(uptime() / 3600)
        if uptimeHour != lastUptimeHour {
            lastUptimeHour = uptimeHour
            // 毎正時の台本（`#timemessage`）と重なるときは出さない。
            if minute != 0 {
                let length: String
                switch uptimeHour {
                case ...3: length = "shortshort"
                case 4...6: length = "short"
                case 7...9: length = "middle"
                case 10...19: length = "long"
                default: length = "verylong"
                }
                if let body = getScript("#extimemessage " + length) {
                    return render((getScript("#extimemessage header") ?? "") + body)
                }
            }
        }
        // 15・30・45 分はニュースの番。尽きていれば黙る（ランダムトークには回らない）。
        if minute > 0, minute % 15 == 0 { return nextNews() }
        guard talkSeed > 0, maiRandom(talkSeed) == 0 else { return nil }
        // 半々で、たまっている話題の語から始める。
        if maiRandom(2) == 1, !topics.isEmpty {
            return topicTalk(topics[min(max(chance(topics.count), 0), topics.count - 1)])
        }
        return randomTalk()
    }

    /// `timing.dat` の予定。1 行は `年,月,日,時,分,台本` で、5 つの数の絶対値が今と一致した行を実行する
    /// （−1 は「任意」ではなく 1 として扱われる。元の実装のまま）。同じ台本の行は以後実行しない。
    private func scheduledScript(_ date: DateComponents) -> String? {
        let current = [date.year, date.month, date.day, date.hour, date.minute].map { $0 ?? 0 }
        for line in schedule {
            let fields = line.split(separator: ",", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 6, !state.firedSchedules.contains(fields[5]) else { continue }
            let values = fields.prefix(5).map { Int($0.trimmingCharacters(in: .whitespaces)).map(abs) }
            guard values.elementsEqual(current.map(Optional.some)) else { continue }
            state.firedSchedules.append(fields[5])
            saveState()
            return render("\\v" + expandMeta(fields[5]))
        }
        return nil
    }

    /// ニュースを 1 行、順番に 1 回ずつ読む。読んだ文からは話題の語を拾う。
    private func nextNews() -> String? {
        var index = state.newsCounter
        while index < news.count, news[index].isEmpty { index += 1 }
        guard index < news.count else { return nil }
        state.newsCounter = index + 1
        saveState()
        let text = expandMeta(news[index])
        collectTopics(from: text)
        // phase 35 の台本供給側は、先頭に \v（前面に出す）を付ける。
        let front = generator?.program.version == .phase3752 ? "" : "\\v"
        return render("\\t\\c" + front + text)
    }

    /// 文を行に分け、行ごとに辞書の語を拾って話題の語に足す。新しい 8 個だけ残す。
    private func collectTopics(from text: String) {
        guard let sentences = generator else { return }
        var found: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let matched = sentences.matchWord(NiseHarunaSentenceGenerator.encode(String(line)))
            for word in Self.words(inMatchList: matched) where !found.contains(word) { found.append(word) }
        }
        topics += found
        if topics.count > 8 { topics.removeFirst(topics.count - 8) }
    }

    /// `getmatchword` の戻りから語を取り出す。phase 35 はカンマ区切り、phase 37.52 は `語`＋バイト値 1＋`品詞行`＋CRLF。
    private static func words(inMatchList bytes: [UInt8]) -> [String] {
        if bytes.contains(0x01) {
            return NiseHarunaSentenceGenerator.decode(bytes).components(separatedBy: "\r\n")
                .compactMap { $0.split(separator: "\u{1}").first.map(String.init) }
        }
        return NiseHarunaSentenceGenerator.decode(bytes).split(separator: ",").map(String.init)
    }

    /// 話題の語から始めるランダムトーク。phase 35 は語と一言を前に付ける。
    private func topicTalk(_ word: String) -> String? {
        guard var sentences = generator else { return nil }
        let text = (try? sentences.generate(from: NiseHarunaSentenceGenerator.encode(word)))
            .map(NiseHarunaSentenceGenerator.decode)
        generator = sentences
        guard let text else { return nil }
        let lead = sentences.program.version == .phase35 ? communicatePhrases.map { word + $0.topicLead } : nil
        return render((lead ?? "") + text)
    }

    private func saveState() {
        guard let stateURL, let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }

    /// 復号したテキストの行（識別行は除く）。ファイルがなければ空。
    private static func textLines(of distribution: NiseHarunaDistribution, _ path: String,
                                  decoding: NiseHarunaDistribution.Decoding = .automatic) -> [String] {
        guard let data = try? distribution.contents(of: path, decoding: decoding) else { return [] }
        return NiseHarunaText.droppingSignature(NiseHarunaText.lines(data))
    }

    /// ニュースは `news.dat`、`news.ddt`、`news.txt` の順に読み、後のものが前のものを置き換える。
    private static func newsLines(of distribution: NiseHarunaDistribution) -> [String] {
        var lines = textLines(of: distribution, "data/news.dat")
        for (path, decoding) in [("data/news.ddt", NiseHarunaDistribution.Decoding.automatic), ("data/news.txt", .plain)]
        where distribution.resolve(path) != nil {
            lines = textLines(of: distribution, path, decoding: decoding)
        }
        return lines
    }

    /// 頭と胸は、矩形の中での移動回数で反応する。矩形を外れても数は戻らない。
    private func stroke(region: String) -> String? {
        switch region {
        case "Head":
            headStrokes += 1
            guard headStrokes == 0x30 else { return nil }
            headStrokes = 0
            return scriptValue("#headattack")
        case "Bust":
            bustStrokes += 1
            if bustStrokes == 0x30 { return scriptValue("#bustattackhalf") }
            guard bustStrokes > 0x80 else { return nil }
            bustStrokes = 0
            return scriptValue("#bustattack")
        default:
            return nil
        }
    }

    private func randomTalk() -> String? {
        generatedTalk()
    }

    /// 文生成の結果を、今の SakuraScript に直したもの。
    private func generatedTalk() -> String? {
        guard var sentences = generator else { return nil }
        let text = (try? sentences.generate()).map(NiseHarunaSentenceGenerator.decode)
        generator = sentences
        return text.map(render)
    }

    /// phase 35 の `sakura.exe` と、その中の会話の定型句の位置。台詞は同梱せず、手元の本体から読む。
    private static let phase35Executable = (
        sha256: "ea9b51ee50682a0d04b806cd1d8230c3463293cb69ab3e72ecd6ee1207a4a142",
        prefix: UInt32(0x45341C), suffix: UInt32(0x453430), fallback: UInt32(0x453444),
        topicLead: UInt32(0x450FB8)
    )

    private static func communicatePhrases(of distribution: NiseHarunaDistribution)
        -> (prefix: String, suffix: String, fallback: String, topicLead: String)? {
        guard let data = try? distribution.contents(of: "sakura.exe", decoding: .plain),
              NiseHarunaSentenceProgram.sha256(data) == phase35Executable.sha256,
              let image = NiseHarunaPEImage(data: data),
              let prefix = image.longString(at: phase35Executable.prefix),
              let suffix = image.longString(at: phase35Executable.suffix),
              let fallback = image.longString(at: phase35Executable.fallback),
              let topicLead = image.longString(at: phase35Executable.topicLead) else { return nil }
        let decode = NiseHarunaSentenceGenerator.decode
        return (decode(prefix), decode(suffix), decode(fallback), decode(topicLead))
    }

    /// 会話。phase 37.52 は文全体を `getresponse` に渡す。
    /// phase 35 は行ごとに辞書の語を探し、最初に見つかった語を定型句ではさんで返す（なければ別の定型句）。
    private func communicate(_ sentence: String) -> String? {
        if let sentences = generator, sentences.program.version == .phase35, let phrases = communicatePhrases {
            var words: [String] = []
            for line in sentence.split(whereSeparator: \.isNewline) {
                let matched = sentences.matchWord(NiseHarunaSentenceGenerator.encode(String(line)))
                for word in NiseHarunaSentenceGenerator.decode(matched).split(separator: ",") where !words.contains(String(word)) {
                    words.append(String(word))
                }
            }
            return render(words.first.map { phrases.prefix + $0 + phrases.suffix } ?? phrases.fallback)
        }
        guard var sentences = generator, sentences.program.version == .phase3752 else { return nil }
        // 元実装の不具合で応答の先頭に内部の一覧が残る分岐は、表示が壊れるので直した側を使う。
        sentences.reproducesResponseQuirks = false
        guard let bytes = try? sentences.response(to: NiseHarunaSentenceGenerator.encode(sentence)) else { return nil }
        let text = NiseHarunaSentenceGenerator.decode(bytes)
        generator = sentences
        return text == "\\e" ? nil : render(text)
    }

    // MARK: - 台本とメタ文字列

    /// 台本を引き、メタ文字列を展開する（元の本体の `GetScript`）。
    private func getScript(_ key: String, depth: Int = 0) -> String? {
        guard let value = script?.value(forKey: key, random: chance) else { return nil }
        return expandMeta(value, depth: depth)
    }

    /// 台本を引いて、今の SakuraScript に直したもの。
    private func scriptValue(_ key: String) -> String? {
        getScript(key).map(render)
    }

    private func render(_ source: String) -> String {
        Self.translate(source, environment: .init(
            surfaces: surfaces,
            script: { [unowned self] key in self.getScript(key) },
            talk: { [unowned self] in self.generatedTalk() }
        ))
    }

    /// `%` で始まる語を置き換える。元の本体と同じ順に、1 語ずつ全体を置換していく
    /// （長い語が先に来る並びなので `%dms` が `%d` より、`%ms` が `%m` より先に効く）。
    private func expandMeta(_ text: String, depth: Int = 0) -> String {
        // 冗談の「経過時間」（`%et`）の乱数。元の本体は `%` の有無にかかわらず、展開のたびに最初に引く。
        let jokeNumber = chance(48)
        let jokeUnit = chance(4)
        guard text.contains("%") else { return text }
        var result = text
        /// `make` は出現ごとに呼ぶ（辞書の語は毎回引き直す）。`nil` ならその語は置き換えない。
        func pass(_ token: String, _ make: () -> String?) {
            var searchFrom = result.startIndex
            for _ in 0..<256 {
                guard let range = result.range(of: token, range: searchFrom..<result.endIndex),
                      let replacement = make() else { return }
                let offset = result.distance(from: result.startIndex, to: range.lowerBound)
                result.replaceSubrange(range, with: replacement)
                // 元の実装は先頭から探し直す。置換後の文字列に同じ語が含まれると終わらないので、置換した位置から続ける。
                searchFrom = result.index(result.startIndex, offsetBy: offset + replacement.count)
            }
        }
        func word(_ kinds: String) -> String? {
            // 文生成が使えないときは空にする（残すと後ろの %m や %d の置換に巻き込まれる）。
            guard var sentences = generator else { return "" }
            defer { generator = sentences }
            return (try? sentences.word(kinds: Array(kinds.utf8))).map(NiseHarunaSentenceGenerator.decode)
        }
        /// 元の本体は日時・生年月日・冗談の数を、桁数が奇数なら前に半角空白を足してから埋め込む。
        /// 空白は表示されないが、`%` の直後に `%m` が来たときに `%0`（姓）と読み違えないために要る。
        func padded(_ value: Int) -> String {
            let text = String(value)
            return text.utf8.count % 2 == 1 ? " " + text : text
        }
        let date = Calendar.current.dateComponents([.month, .day, .hour, .minute, .second], from: now())
        let screen = screenSize()
        let joke = padded(jokeNumber) + ["msec", "時間", "年", "ジゴワット"][min(max(jokeUnit, 0), 3)]

        pass("%screensizemessage") {
            guard depth < 4 else { return "" }
            let width = Int(screen.width)
            let key = width < 801 ? "verysmallscreen" : (width < 1200 ? "smallscreen" : "largescreen")
            return getScript("#firstboot " + key, depth: depth + 1) ?? ""
        }
        pass("%ntpdiffsecond") { "0" }          // 時計合わせは行わない
        pass("%handlename2ch") { "" }
        pass("%screenwidth") { String(Int(screen.width)) }
        pass("%screenheight") { String(Int(screen.height)) }
        // 元の実装は %selfname を先に置き換えるので、%selfname2 は「名前＋2」になる（そのまま再現）。
        pass("%selfname") { names.ghost }
        pass("%keroname") { names.kero }
        pass("%friendname") { friendName }
        pass("%enemyname") { "" }
        pass("%songname") { "" }
        pass("%exh") { String(Int(uptime() / 3600)) }
        pass("%dms") {
            guard var sentences = generator else { return "" }
            defer { generator = sentences }
            return (try? sentences.dms()).map(NiseHarunaSentenceGenerator.decode)
        }
        for kind in ["mc", "mh", "mp", "mt", "me", "ms", "mz"] {
            pass("%" + kind) { word("\\" + kind) }
        }
        pass("%m?") { word("\\m") }
        pass("%o") { padded(date.month ?? 1) }
        pass("%d") { padded(date.day ?? 1) }
        pass("%h") { padded(date.hour ?? 0) }
        pass("%m") { padded(date.minute ?? 0) }
        pass("%s") { padded(date.second ?? 0) }
        pass("%by") { padded(birth.year) }
        pass("%bm") { padded(birth.month) }
        pass("%bd") { padded(birth.day) }
        pass("%c") { userCallName }
        pass("%0") { userFamilyName }
        pass("%1") { userGivenName }
        pass("%et") { joke }
        return result
    }

    // MARK: - 当時のタグを今の SakuraScript へ

    /// `translate` が台本の外から必要とするもの。
    struct TranslationEnvironment {
        /// 画像のあるサーフェス番号。
        var surfaces: Set<Int> = []
        /// キーから台本（メタ文字列は展開済み）を引く。
        var script: (String) -> String? = { _ in nil }
        /// ランダムトーク 1 つ（変換済み）。
        var talk: () -> String? = { nil }
    }

    /// 選択肢の ID が空のとき（押すと閉じるだけ）に使う目印。
    static let closeChoiceID = "niseharuna:close"

    /// 当時の本体の解釈に合わせて、台本を今の SakuraScript に書き直す。
    /// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §6.6
    ///
    /// - 台本は必ず本体側から始まる。
    /// - タグの外の半角空白は無視される（`\ ` が空白 1 つ）。
    /// - `\sN` は 1 桁。相方が話している間は相方のサーフェス N+10 で、画像がなければ 10。本体は画像がなければ 0。
    /// - `\qN[ID][題]` は覚えておくだけで、`\z` で本体側のバルーンに 1 行ずつ並べる。
    /// - `\j[キー]` と `\a` は、残りを捨てて別の台本に置き換える。`\j[http://…]` はブラウザーで開く。
    /// - `\0`〜`\3`、`\8`、`\9`、`\l` は当時だけの機能（状態表示、時計合わせ、音、壁紙、記録の複写）なので捨てる。
    ///   今の `\0`・`\1` と意味が違う。
    /// - 知らないタグは文字として出る。
    static func translate(_ source: String, environment: TranslationEnvironment = .init(), depth: Int = 0) -> String {
        let chars = Array(source)
        var output = "\\0"
        var partner = false
        var choices: [Int: (id: String, title: String)] = [:]
        var choiceCount = 0
        var index = 0

        /// `[…]` を読む。先頭の 1 文字は確かめずに飛ばし、`]` までを返す（元の実装と同じ）。
        func bracket() -> String {
            index += 1
            var content = ""
            while index < chars.count {
                let character = chars[index]
                index += 1
                if character == "]" { break }
                content.append(character)
            }
            return content
        }
        func digit() -> Int {
            guard index < chars.count else { return 0 }
            defer { index += 1 }
            return chars[index].isASCII ? (chars[index].wholeNumberValue ?? 0) : 0
        }
        func quoted(_ text: String) -> String {
            text.contains(",") || text.contains("\"")
                ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text
        }
        func flushChoices() {
            guard choiceCount > 0 else { return }
            // 選択肢は話し手にかかわらず本体側のバルーンに並ぶ。
            if partner { output += "\\0" }
            for number in 0..<choiceCount {
                guard let choice = choices[number], !choice.title.isEmpty else { continue }
                output += "\\q[\(quoted(choice.title)),\(quoted(choice.id.isEmpty ? closeChoiceID : choice.id))]\\n"
            }
            if partner { output += "\\1" }
            choices = [:]
            choiceCount = 0
        }
        /// 別の台本に置き換える。新しい台本の開始なので、両方のバルーンを消してから続ける。
        func replaced(by script: String?) -> String {
            guard let script else { return output + "\\e" }
            return output + "\\1\\c\\0\\c" + script
        }

        while index < chars.count {
            let character = chars[index]
            guard character == "\\", index + 1 < chars.count else {
                index += 1
                if character == "\\" {
                    output += "\\\\"
                } else if character != " " {
                    output.append(character)
                }
                continue
            }
            let tag = chars[index + 1]
            index += 2
            switch tag {
            case "h":
                partner = false
                output += "\\0"
            case "u":
                partner = true
                output += "\\1"
            case "s":
                var surface = digit()
                if partner {
                    if surface < 10 { surface += 10 }
                    if !environment.surfaces.contains(surface) { surface = 10 }
                } else if !environment.surfaces.contains(surface) {
                    surface = 0
                }
                output += "\\s[\(surface)]"
            case "w":
                let ticks = digit()
                if ticks > 0 { output += "\\w\(ticks)" }
            case "n", "c", "t", "*", "-", "v":
                output += "\\" + String(tag)
            case "x":
                // 押されるまで待ち、続きは両方のバルーンを消して本体側から始める。
                output += "\\x\\1\\c\\0\\c"
                partner = false
            case "q":
                let number = digit()
                let id = bracket()
                let title = bracket()
                choices[number] = (id, title)
                choiceCount = number + 1
            case "z":
                flushChoices()
            case "e":
                flushChoices()
                return output + "\\e"
            case "j":
                let target = bracket()
                if target.hasPrefix("http://") || target.hasPrefix("https://") {
                    output += "\\![open,browser,\(quoted(target))]"
                } else {
                    let next = depth < 8 ? environment.script(target) : nil
                    return replaced(by: next.map { translate($0, environment: environment, depth: depth + 1) })
                }
            case "a":
                return replaced(by: environment.talk())
            case "0", "1", "2", "l":
                break
            case "3", "8", "9":
                _ = bracket()
            case " ":
                output += " "
            case "\\":
                output += "\\\\"
            default:
                output += "\\\\" + String(tag)
            }
        }
        flushChoices()
        return output + "\\e"
    }
}
