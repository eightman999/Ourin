import Foundation

/// 偽春菜の乱数源。`shiori.dll` は `mai.dll` の `random()`（0 以上 1 以下の実数）と `randomize()` を使う。
protocol NiseHarunaRandomSource {
    mutating func nextUnit() -> Double
    mutating func reseed(_ seed: UInt32)
}

/// `mai.dll` と同じ 1998 年版 MT19937（種の展開は 69069 の乗算、未初期化時の種は 4357、
/// 実数化は `y / 4294967295.0`）。
struct NiseHarunaMersenneTwister: NiseHarunaRandomSource {
    private static let count = 624
    private static let period = 397
    private var state = [UInt32](repeating: 0, count: 624)
    private var index = 624

    init(seed: UInt32 = 4357) {
        reseed(seed)
    }

    mutating func reseed(_ seed: UInt32) {
        state[0] = seed
        for position in 1..<Self.count { state[position] = 69069 &* state[position - 1] }
        index = Self.count
    }

    mutating func nextUnit() -> Double {
        if index >= Self.count {
            for position in 0..<Self.count {
                let mixed = (state[position] & 0x8000_0000) | (state[(position + 1) % Self.count] & 0x7FFF_FFFF)
                state[position] = state[(position + Self.period) % Self.count] ^ (mixed >> 1)
                    ^ (mixed & 1 != 0 ? 0x9908_B0DF : 0)
            }
            index = 0
        }
        var value = state[index]
        index += 1
        value ^= value >> 11
        value ^= (value << 7) & 0x9D2C_5680
        value ^= (value << 15) & 0xEFC6_0000
        value ^= value >> 18
        return Double(value) / 4294967295.0
    }
}

/// 偽春菜 `shiori.dll`（偽 AI）のランダムトーク文生成。
///
/// 文型は `NiseHarunaSentenceProgram`（利用者の手元の DLL から読み出したもの）、
/// 語は連想辞書 `ai0.dat`〜`ai9.dat`、差し込む台詞断片は `ais.dat` から取る。
/// 元実装の文字列処理はバイト単位（`Copy`・`Pos`・`Right`）なので、ここでも文字列は
/// すべて CP932 のバイト列で扱う。
struct NiseHarunaSentenceGenerator {
    typealias Bytes = [UInt8]

    enum GenerationError: Error, Equatable {
        /// 辞書が小さすぎて起点語を選べない。
        case dictionaryTooSmall
        /// 指定した品詞の語が辞書にない（元実装では無限ループになる）。
        case noMatchingWord
        /// 指定した文型番号は欠番。
        case templateUnavailable(Int)
        /// 応答（`getresponse`・`getimpression`）はこの版にない。
        case responseUnavailable
    }

    private struct Record {
        var name: Bytes = []
        var tag: Bytes = []
        var flag: Bytes = []
        /// 辞書の 2・3・4・6 行目（連想先の一覧）。
        var lists: [[Bytes]] = [[], [], [], []]

        mutating func setList(_ index: Int, _ line: Bytes) {
            lists[index] = split(line).filter { $0 != name && $0 != [0x2D] }
        }
    }

    private enum Value {
        case bytes(Bytes)
        case int(Int)

        var count: Int {
            switch self {
            case .bytes(let bytes): return bytes.count
            case .int(let number): return number
            }
        }
    }

    private enum Signal {
        case none, continueLoop, retry
    }

    /// 大文字小文字を区別しない比較の鍵。CP932 として読めなければバイト列のまま比べる。
    private enum Folded: Hashable {
        case text(String)
        case raw(Bytes)

        init(_ bytes: Bytes) {
            if let text = String(data: Data(bytes), encoding: NiseHarunaText.encoding) {
                self = .text(text.lowercased())
            } else {
                self = .raw(bytes)
            }
        }
    }

    let program: NiseHarunaSentenceProgram
    var random: any NiseHarunaRandomSource
    /// 名前（さくら側・うにゅう側・3 人目）。
    var names: [Bytes]
    var hour: () -> Int
    /// 起点語を決めた直後に入れ直す種（元実装は `GetTickCount`）。`nil` なら入れ直さない。
    var tick: (() -> UInt32)?
    /// 最後に生成した文の文型番号。
    private(set) var lastTemplate = -1

    private let dictionary: [Bytes]
    private let index: [Bytes: Int]
    /// 無作為抽出の対象になる語数（最後の 1 語は対象外）。
    private let recordCount: Int
    private let secondary: [Bytes]
    private let secondaryIndex: [Bytes: Int]
    private let ais: [Bytes]
    /// `aiw.dat` の語尾の一覧（phase 37.52 の文末の分類に使う）。
    var endings = NiseHarunaSentenceEndings()
    /// `getresponse` の、元実装の不具合と見られる挙動も再現する（既定）。
    /// `false` にすると、応答の先頭に内部の一致語一覧が残らない。
    var reproducesResponseQuirks = true

    // 1 文を作る間だけ使う状態。
    private var record = Record()
    private var chainWords: [Bytes] = []
    private var chainTags: [Bytes] = []
    private var chainFlags: [Bytes] = []
    private var chainPosition = -1
    private var sentence: Bytes = []
    private var flag = 1
    private var locals: [Int: Value] = [:]
    private var randoms: [UInt32: Int] = [:]
    private var parentLocals: [Int: Int] = [:]
    private var registerVariable = 0

    /// - Parameters:
    ///   - dictionary: `ai0.dat`〜`ai9.dat` を順に連結した行（復号済み、識別行は除く）。
    ///   - ais: `ais.dat` の行。
    ///   - secondary: phase 37.52 の `ai10.dat` の行。
    init(
        program: NiseHarunaSentenceProgram,
        dictionary: [Bytes],
        ais: [Bytes],
        secondary: [Bytes] = [],
        random: any NiseHarunaRandomSource = NiseHarunaMersenneTwister(),
        names: [String] = ["さくら", "うにゅう", "ぷちこ"],
        hour: @escaping () -> Int = { Calendar.current.component(.hour, from: Date()) },
        tick: (() -> UInt32)? = { UInt32(truncatingIfNeeded: Int(ProcessInfo.processInfo.systemUptime * 1000)) }
    ) {
        self.program = program
        self.dictionary = dictionary
        self.ais = ais
        self.secondary = secondary
        self.random = random
        self.names = names.map(Self.encode)
        self.hour = hour
        self.tick = tick
        self.index = Self.makeIndex(dictionary)
        self.secondaryIndex = Self.makeIndex(secondary)
        self.recordCount = dictionary.count / 17 - 1
    }

    /// 連想辞書は 17 行で 1 語。見出し行の先頭 1 バイトは印なので落として引く。
    private static func makeIndex(_ lines: [Bytes]) -> [Bytes: Int] {
        var index: [Bytes: Int] = [:]
        for position in stride(from: 0, to: lines.count - 1, by: 17) {
            let name = Bytes(lines[position].dropFirst())
            if index[name] == nil { index[name] = position }
        }
        return index
    }

    /// 復号済みのファイルを行（バイト列）に分ける。末尾の改行は行を作らず、識別行 `[SAKURA]` は捨てる。
    static func lines(_ data: Data) -> [Bytes] {
        var result: [Bytes] = []
        var line: Bytes = []
        var pendingCR = false
        var open = false
        for byte in data {
            if pendingCR {
                pendingCR = false
                if byte == 0x0A { continue }
            }
            if byte == 0x0D || byte == 0x0A {
                result.append(line)
                line = []
                open = false
                pendingCR = byte == 0x0D
            } else {
                line.append(byte)
                open = true
            }
        }
        if open { result.append(line) }
        if result.first == Array("[SAKURA]".utf8) { result.removeFirst() }
        return result
    }

    static func encode(_ text: String) -> Bytes {
        Bytes(text.data(using: NiseHarunaText.encoding, allowLossyConversion: true) ?? Data())
    }

    static func decode(_ bytes: Bytes) -> String {
        String(data: Data(bytes), encoding: NiseHarunaText.encoding) ?? String(decoding: bytes, as: UTF8.self)
    }

    // MARK: 乱数

    /// `Round(random() * (n - 1))`。Delphi の `Round` は偶数丸め。
    private mutating func randInt(_ bound: Int) -> Int {
        Int((random.nextUnit() * Double(bound - 1)).rounded(.toNearestOrEven))
    }

    // MARK: 連想列を作って文にする

    /// 文を 1 つ作る。`word` が空なら辞書から起点語を無作為に選ぶ。
    /// - Parameter template: 文型番号を固定する（検証用）。
    mutating func generate(from word: Bytes = [], template: Int? = nil) throws -> Bytes {
        try buildChain(from: word)
        let result = try buildSentence(template: template)
        return Self.escapingSpaces(result)
    }

    /// 半角の空白を `\` と空白の 2 文字にする（バイト単位）。
    private static func escapingSpaces(_ text: Bytes) -> Bytes {
        var escaped: Bytes = []
        escaped.reserveCapacity(text.count)
        for byte in text {
            if byte == 0x20 { escaped.append(0x5C) }
            escaped.append(byte)
        }
        return escaped
    }

    /// 起点語から連想の列を作る。`word` が空なら辞書から起点語を無作為に選ぶ。
    private mutating func buildChain(from word: Bytes) throws {
        guard recordCount >= 1 else { throw GenerationError.dictionaryTooSmall }
        record = Record()
        chainWords = []
        chainTags = []
        chainFlags = []
        chainPosition = -1

        var current: Bytes
        if !word.isEmpty {
            current = word
            if program.version == .phase3752 {
                // 起点語が与えられたら、まず ai10.dat で引く。
                if let tick { random.reseed(tick()) }
                if let position = secondaryIndex[current] {
                    record.name = current
                    record.tag = line(secondary, position + 1)
                    if record.tag.first == 0x3D {
                        if let target = secondaryIndex[Bytes(record.tag.dropFirst())] {
                            record.tag = line(secondary, target + 1)
                            loadLists(secondary, target)
                        }
                    } else {
                        loadLists(secondary, position)
                    }
                    chainWords.append(record.name)
                    chainTags.append(record.tag)
                    chainFlags.append([])
                    current = walk(skippingSeen: false)
                }
            }
        } else {
            current = Bytes(dictionary[randInt(recordCount) * 17].dropFirst())
        }
        if let tick { random.reseed(tick()) }

        var done = false
        while !done {
            if let position = index[current] {
                record.name = current
                record.tag = line(dictionary, position + 1)
                if record.tag.first == 0x3D {
                    // 「=参照」は 1 段だけ解決する。
                    if let target = index[Bytes(record.tag.dropFirst())] {
                        record.tag = line(dictionary, target + 1)
                        loadLists(dictionary, target)
                    }
                } else {
                    loadLists(dictionary, position)
                }
            } else {
                done = true
                record.tag = Self.unknownNounTag
            }
            if !current.isEmpty, !seen(current) {
                chainWords.append(current)
                chainTags.append(record.tag)
                chainFlags.append(record.flag)
            } else {
                done = true
            }
            if !done {
                current = walk(skippingSeen: true)
            }
            if current.isEmpty { done = true }
        }
    }

    /// `generate` の文字列版。
    mutating func generateString(from word: String = "", template: Int? = nil) throws -> String {
        Self.decode(try generate(from: Self.encode(word), template: template))
    }

    private func seen(_ word: Bytes) -> Bool {
        let key = Folded(word)
        return chainWords.contains { Folded($0) == key }
    }

    /// 4 本の連想先一覧を、無作為に選んだ 1 本目から順に最大 2 周まわして次の語を探す。
    private mutating func walk(skippingSeen: Bool) -> Bytes {
        var cursor = randInt(4)
        let start = cursor
        var wrapped = false
        var current: Bytes
        repeat {
            let list = record.lists[cursor % 4]
            current = list.isEmpty ? [] : list[min(max(randInt(list.count), 0), list.count - 1)]
            cursor += 1
            if cursor >= 8 { cursor = 0 }
            if cursor == start { wrapped = true }
        } while !((!current.isEmpty && !(skippingSeen && seen(current))) || wrapped)
        return current
    }

    private func line(_ lines: [Bytes], _ position: Int) -> Bytes {
        position >= 0 && position < lines.count ? lines[position] : []
    }

    private mutating func loadLists(_ lines: [Bytes], _ position: Int) {
        record.setList(0, line(lines, position + 2))
        record.setList(1, line(lines, position + 3))
        record.setList(2, line(lines, position + 4))
        record.flag = line(lines, position + 5)
        record.setList(3, line(lines, position + 6))
    }

    // MARK: 語の取得

    private static func matches(_ kinds: [Bytes], _ tag: Bytes) -> Bool {
        kinds.contains { pos($0, tag) > 0 }
    }

    private mutating func take(_ position: Int) -> (Bytes, Bytes) {
        let result = (chainWords[position], chainTags[position])
        chainWords.remove(at: position)
        chainTags.remove(at: position)
        chainFlags.remove(at: position)
        chainPosition = min(position, chainTags.count - 1)
        return result
    }

    /// 連想列から品詞（部分一致）の合う語を取り、なければ辞書から無作為に引く。
    private mutating func getWord(_ kindList: Bytes) throws -> (Bytes, Bytes) {
        let kinds = split(kindList)
        if program.version == .phase3752 {
            // 位置を覚えず、連想列の先頭から最初に合う語を取る。
            if let position = chainTags.firstIndex(where: { Self.matches(kinds, $0) }) {
                return take(position)
            }
            return try randomWord(kinds)
        }
        if chainPosition < 0, !chainTags.isEmpty {
            var best = -1
            for position in chainTags.indices {
                for kind in kinds where pos(kind, chainTags[position]) > 0 {
                    let liked = chainFlags[position] == Self.likeFlag
                    if best == -1 || liked {
                        best = position
                        if liked { break }
                    }
                }
            }
            if best >= 0 { return take(best) }
        }
        if chainPosition >= 0, !chainTags.isEmpty {
            let center = chainPosition
            if Self.matches(kinds, chainTags[center]) { return take(center) }
            var distance = 1
            while true {
                var misses = 0
                let low = center - distance
                if low >= 0 {
                    if Self.matches(kinds, chainTags[low]) { return take(low) }
                } else {
                    misses += 1
                }
                let high = center + distance
                if chainTags.count - 1 >= high {
                    if Self.matches(kinds, chainTags[high]) { return take(high) }
                } else {
                    misses += 1
                }
                distance += 1
                if misses >= 2 { break }
            }
        }
        return try randomWord(kinds)
    }

    /// 辞書から無作為に引く。使用済みの語は除外しない。
    private mutating func randomWord(_ kinds: [Bytes]) throws -> (Bytes, Bytes) {
        for _ in 0..<1_000_000 {
            let position = randInt(recordCount) * 17
            let word = Bytes(line(dictionary, position).dropFirst())
            let tag = line(dictionary, position + 1)
            var resolved = tag
            if tag.first == 0x3D, let target = index[Bytes(tag.dropFirst())] {
                resolved = line(dictionary, target + 1)
            }
            if Self.matches(kinds, resolved) { return (word, tag) }
        }
        throw GenerationError.noMatchingWord
    }

    private mutating func pickAis() -> Bytes {
        ais.isEmpty ? [] : ais[min(max(randInt(ais.count), 0), ais.count - 1)]
    }

    // MARK: 文型の実行

    private mutating func buildSentence(template: Int?) throws -> Bytes {
        sentence = Self.initialSentence
        flag = 1
        locals = [:]
        randoms = [:]
        parentLocals = [:]
        registerVariable = 0
        let dispatch = program.dispatch
        var number = 0
        for _ in 0..<100_000 {
            if let template {
                number = template
            } else {
                switch randInt(2) {
                case 0: number = randInt(dispatch.tens0) * 10 + randInt(dispatch.ones)
                case 1: number = randInt(dispatch.tens1) * 10 + dispatch.base1 + randInt(dispatch.ones)
                default: break
                }
            }
            guard number <= dispatch.max, !program.retry.contains(number),
                  let body = program.templates[number] else {
                if template != nil { throw GenerationError.templateUnavailable(number) }
                continue
            }
            lastTemplate = number
            if try run(body) == .retry {
                if template != nil { break }
                continue
            }
            break
        }
        _ = try run(program.tail)
        return sentence + Self.endTag
    }

    private mutating func run(_ statements: [NiseHarunaSentenceProgram.Statement]) throws -> Signal {
        for statement in statements {
            switch statement {
            case .getWord(let target, let kinds):
                let (word, tag) = try getWord(string(kinds))
                locals[target] = .bytes(word)
                locals[target + 4] = .bytes(tag)
            case .copyRecord(let target, let source):
                locals[target] = locals[source] ?? .bytes([])
                locals[target + 4] = locals[source + 4] ?? .bytes([])
            case .set(let target, let parts):
                var joined: Bytes = []
                for part in parts { joined += string(part) }
                assign(target, joined)
            case .function(let target, let function, let arguments):
                try call(function, arguments, into: target)
            case .random(let id, let bound):
                randoms[id] = randInt(evaluate(bound).count)
            case .setFlag(let value):
                flag = evaluate(value).count
            case .setRegisterVariable(let value):
                registerVariable = evaluate(value).count
            case .storeParent(let offset, let value):
                parentLocals[offset] = evaluate(value).count
            case .storeLocal(let offset, let value):
                locals[offset] = evaluate(value)
            case .ifElse(let condition, let taken, let other):
                let signal = try run(test(condition) ? taken : other)
                if signal != .none { return signal }
            case .switchOn(let selector, let cases, let fallback):
                let value = evaluate(selector).count
                let body = cases.first { $0.values.contains(value) }?.body ?? fallback
                let signal = try run(body)
                if signal != .none { return signal }
            case .loop(let body):
                while true {
                    let signal = try run(body)
                    if signal == .continueLoop { continue }
                    if signal != .none { return signal }
                    break
                }
            case .continueLoop:
                return .continueLoop
            case .retry:
                return .retry
            }
        }
        return .none
    }

    private mutating func assign(_ target: NiseHarunaSentenceProgram.Destination, _ value: Bytes) {
        switch target {
        case .sentence: sentence = value
        case .local(let offset): locals[offset] = .bytes(value)
        }
    }

    private func evaluate(_ expression: NiseHarunaSentenceProgram.Expr) -> Value {
        switch expression {
        case .phrase(let address): return .bytes(program.phrases[address] ?? [])
        case .local(let offset): return locals[offset] ?? .bytes([])
        case .indexedLocal(let offset, let index): return locals[offset + 8 * evaluate(index).count] ?? .bytes([])
        case .sentence: return .bytes(sentence)
        case .name(let index): return .bytes(index < names.count ? names[index] : [])
        case .random(let id): return .int(randoms[id] ?? 0)
        case .int(let number): return .int(number)
        case .add(let inner, let offset): return .int(evaluate(inner).count + offset)
        case .mul(let inner, let factor): return .int(evaluate(inner).count * factor)
        case .pos(let needle, let haystack): return .int(pos(string(needle), string(haystack)))
        case .len(let inner): return .int(string(inner).count)
        case .hour: return .int(hour())
        case .parentLocal(let offset): return .int(parentLocals[offset] ?? 0)
        case .flag: return .int(flag)
        case .registerVariable: return .int(registerVariable)
        }
    }

    /// 文字列として読む。整数（空文字列を表す 0 を含む）は空として扱う。
    private func string(_ expression: NiseHarunaSentenceProgram.Expr) -> Bytes {
        if case .bytes(let bytes) = evaluate(expression) { return bytes }
        return []
    }

    private func test(_ condition: NiseHarunaSentenceProgram.Condition) -> Bool {
        switch condition {
        case .stringEqual(let left, let right):
            return string(left) == string(right)
        case .stringNotEqual(let left, let right):
            return string(left) != string(right)
        case .compare(let relation, let left, let right):
            // 文字列変数と 0 の比較は「空かどうか」。
            let a = evaluate(left).count, b = evaluate(right).count
            switch relation {
            case .equal: return a == b
            case .notEqual: return a != b
            case .less: return a < b
            case .greaterOrEqual: return a >= b
            case .greater: return a > b
            case .lessOrEqual: return a <= b
            }
        }
    }

    // MARK: 補助関数

    private mutating func call(_ function: NiseHarunaSentenceProgram.Function,
                               _ arguments: [NiseHarunaSentenceProgram.Expr],
                               into target: NiseHarunaSentenceProgram.Destination) throws {
        typealias Phrase = NiseHarunaSentenceProgram.HelperPhrase
        let helper = program.helperPhrases
        func text(_ position: Int) -> Bytes { position < arguments.count ? string(arguments[position]) : [] }
        func number(_ position: Int) -> Int { position < arguments.count ? evaluate(arguments[position]).count : 0 }
        let isLater = program.version == .phase3752

        let result: Bytes
        switch function {
        case .getWordNonU:
            // 末尾が う・く・す・つ・む・る でない語が出るまで引く。
            guard case .local(let offset) = target else { return }
            for _ in 0..<1_000_000 {
                let (word, tag) = try getWord(text(0))
                if !Self.verbEndings.contains(right(word, 2)) {
                    locals[offset] = .bytes(word)
                    locals[offset + 4] = .bytes(tag)
                    return
                }
            }
            throw GenerationError.noMatchingWord
        case .right: result = right(text(0), number(1))
        case .left: result = left(text(0), number(1))
        case .copy: result = copy(text(0), number(1), number(2))
        case .intToStr: result = Bytes(String(number(0)).utf8)
        case .pickAis: result = pickAis()
        case .aisSentence:
            let picked = pickAis()
            let endings = helper[Phrase.aisEndings..<Phrase.aisEndings + 3]
            result = endings.contains(right(picked, 2)) ? picked : picked + helper[Phrase.aisSuffix]
        case .adjAdv: result = Self.adjAdv(text(0))
        case .adjStem: result = Self.adjStem(text(0))
        case .addUnlessIRu: result = Self.addUnlessIRu(text(0), text(1))
        case .causative: result = Self.causative(text(0))
        case .imperative: result = Self.imperative(text(0))
        case .negative: result = Self.negative(text(0))
        case .teForm: result = stem(Self.teIru(text(0)))
        case .teIru: result = Self.teIru(text(0))
        case .passiveTe: result = stem(Self.passive(text(0))) + Self.Kana.te
        case .passive: result = Self.passive(text(0))
        case .past: result = Self.past(text(0), later: isLater)
        case .volitional: result = Self.volitional(text(0))
        case .masuStem: result = Self.masuStem(text(0), later: isLater)
        case .fixVerbEnd: result = Self.fixVerbEnd(text(0))
        case .gurongi: result = gurongi(text(0))
        case .randWordEsc:
            // 連想列を使わずに辞書から引き、空白を `\ ` にする。
            result = Self.escapingSpaces(try randomWord(split(text(0))).0)
        case .goodsName:
            let noun = try getWord(Self.Kinds.noun).0
            let person = try getWord(Self.Kinds.person).0
            switch randInt(4) {
            case 0: result = helper[Phrase.goods] + noun + helper[Phrase.goods + 1]
            case 1: result = helper[Phrase.goods + 2] + noun + helper[Phrase.goods + 3]
            case 2: result = noun + helper[Phrase.goods + 4]
            case 3: result = helper[Phrase.goods + 2] + person + helper[Phrase.goods + 5]
            default: result = []
            }
        case .shopName, .titleName:
            var noun = try getWord(Self.Kinds.noun).0
            let given = text(0)
            if !given.isEmpty { noun = given }
            let place = try getWord(Self.Kinds.place).0
            let verb = try getWord(Self.Kinds.verb).0
            if function == .shopName {
                let choice = randInt(3)
                result = (0..<3).contains(choice) ? noun + helper[Phrase.shop + choice] : given
            } else {
                let first = Phrase.title
                switch randInt(13) {
                case 0: result = helper[first] + noun
                case 1: result = place + helper[first + 1] + noun
                case 2: result = helper[first + 2] + noun
                case 3: result = helper[first + 3] + noun + helper[first + 4]
                case 4: result = helper[first + 5] + noun
                case 5: result = helper[first + 6] + noun + helper[first + 7]
                case 6: result = verb + helper[first + 8]
                case 7: result = helper[first + 9] + noun + helper[first + 10]
                case 8: result = helper[first + 11] + noun
                case 9: result = helper[first + 12] + noun
                case 10: result = helper[first + 13] + noun
                case 11: result = helper[first + 14] + noun
                case 12: result = helper[first + 15] + noun
                default: result = given
                }
            }
        }
        assign(target, result)
    }

    /// 片仮名を平仮名に直してから 1 文字ずつ表で置き換える。長音は直前の出力 1 文字を繰り返す。
    private func gurongi(_ word: Bytes) -> Bytes {
        var result: Bytes = []
        var position = 0
        while position < word.count {
            var character: Bytes
            if isLeadByte(word[position]) {
                character = Bytes(word[position..<min(position + 2, word.count)])
                position += 2
                character = program.katakanaToHiragana[character] ?? character
            } else {
                character = [word[position]]
                position += 1
            }
            if let mapped = program.gurongi[character] {
                result += mapped
            } else if character == Self.Kana.longVowel {
                result += right(result, 2)
            } else {
                result += character
            }
        }
        return result
    }
}

// MARK: - Delphi の文字列関数に当たるもの（バイト単位）

private func copy(_ text: [UInt8], _ start: Int, _ count: Int) -> [UInt8] {
    let first = max(start, 1) - 1
    guard count > 0, first < text.count else { return [] }
    return Array(text[first..<min(first + count, text.count)])
}

private func right(_ text: [UInt8], _ count: Int) -> [UInt8] {
    count <= 0 ? [] : copy(text, text.count - count + 1, count)
}

private func left(_ text: [UInt8], _ count: Int) -> [UInt8] {
    count <= 0 ? [] : Array(text.prefix(count))
}

/// 末尾 `count` バイトを落とす。
private func stem(_ text: [UInt8], _ count: Int = 2) -> [UInt8] {
    copy(text, 1, text.count - count)
}

/// 1 始まりの位置。見つからなければ 0。
private func pos(_ needle: [UInt8], _ haystack: [UInt8]) -> Int {
    guard !needle.isEmpty, needle.count <= haystack.count else { return 0 }
    for start in 0...(haystack.count - needle.count)
    where haystack[start] == needle[0] && haystack[start..<start + needle.count].elementsEqual(needle) {
        return start + 1
    }
    return 0
}

/// カンマ区切り。空文字列は 0 要素、末尾がカンマなら空要素が 1 つ付く。
private func split(_ text: [UInt8]) -> [[UInt8]] {
    text.isEmpty ? [] : text.split(separator: 0x2C, omittingEmptySubsequences: false).map(Array.init)
}

private func isLeadByte(_ byte: UInt8) -> Bool {
    (0x81...0x9F).contains(byte) || (0xE0...0xFC).contains(byte)
}

// MARK: - 活用

/// 語尾の付け替え。元実装と同じく末尾のバイト列だけを見る（辞書形の見分けは粗い）。
private extension NiseHarunaSentenceGenerator {
    static func sj(_ text: String) -> Bytes { encode(text) }

    enum Kana {
        static let i = sj("い"), ru = sj("る"), u = sj("う"), su = sj("す"), nu = sj("ぬ")
        static let garu = sj("がる"), karu = sj("かる"), teru = sj("てる")
        static let iru = sj("いる"), eru = sj("える"), reru = sj("れる"), jiru = sj("じる")
        static let ku = sj("く"), tsu = sj("つ"), te = sj("て")
        static let longVowel = sj("ー")
    }

    enum Kinds {
        static let noun = Array("\\ms".utf8)
        static let person = Array("\\mh,\\mp".utf8)
        static let place = Array("\\ml".utf8)
        static let verb = Array("\\dw".utf8)
    }

    static let initialSentence = Array("\\s0".utf8)
    static let endTag = Array("\\e".utf8)
    static let unknownNounTag = Array("\\mz".utf8)
    static let likeFlag = Array("\\like".utf8)
    static let verbEndings: Set<Bytes> = Set(["う", "く", "す", "つ", "む", "る"].map(sj))
    static let makeAndHit: Set<Bytes> = [sj("作る"), sj("殴る")]
    static let laterPastWords: Set<Bytes> = [sj("走る"), sj("語る"), sj("殴る")]

    static func ends(_ word: Bytes, _ suffix: Bytes) -> Bool {
        right(word, suffix.count) == suffix
    }

    static func adjAdv(_ word: Bytes) -> Bytes {
        ends(word, Kana.i) ? stem(word) + sj("く") : word + sj("に")
    }

    static func adjStem(_ word: Bytes) -> Bytes {
        ends(word, Kana.i) ? stem(word) : word
    }

    /// 3 つ目の比較相手は 87 6A という 2 バイト（元実装のまま。実質一致しない）。
    static func addUnlessIRu(_ word: Bytes, _ suffix: Bytes) -> Bytes {
        [Kana.i, Kana.ru, [0x87, 0x6A]].contains(right(word, 2)) ? word : word + suffix
    }

    static func causative(_ word: Bytes) -> Bytes {
        if right(word, 4) == Kana.garu { return stem(word) + sj("らせる") }
        if ends(word, Kana.ru) { return stem(word) + sj("させる") }
        if ends(word, Kana.u) { return stem(word) + sj("え") }
        if ends(word, Kana.nu) { return stem(word) + sj("ね") }
        if ends(word, Kana.su) { return stem(word) + sj("せ") }
        return word + sj("させる")
    }

    static func imperative(_ word: Bytes) -> Bytes {
        if right(word, 4) == Kana.garu { return stem(word) + sj("れ") }
        if ends(word, Kana.ru) { return stem(word) + sj("れ") }
        if ends(word, Kana.u) { return stem(word) + sj("え") }
        if ends(word, Kana.nu) { return stem(word) + sj("ね") }
        if ends(word, Kana.su) { return stem(word) + sj("せ") }
        return word + sj("しろ")
    }

    static func negative(_ word: Bytes) -> Bytes {
        if [Kana.karu, Kana.garu].contains(right(word, 4)) { return stem(word) + sj("らない") }
        if ends(word, Kana.ru) { return stem(word) + sj("ない") }
        if ends(word, Kana.u) { return stem(word) + sj("わない") }
        if ends(word, Kana.nu) { return stem(word) + sj("なない") }
        if ends(word, Kana.su) { return stem(word) + sj("さない") }
        return word + sj("しない")
    }

    static func teIru(_ word: Bytes) -> Bytes {
        if [Kana.garu, Kana.karu].contains(right(word, 4)) || ends(word, Kana.u) || makeAndHit.contains(word) {
            return stem(word) + sj("ってる")
        }
        if ends(word, Kana.ru) { return stem(word) + sj("てる") }
        if ends(word, Kana.su) { return stem(word) + sj("してる") }
        return word + sj("してる")
    }

    static func passive(_ word: Bytes) -> Bytes {
        if ends(word, Kana.ru) { return stem(word) + sj("られる") }
        if ends(word, Kana.u) { return stem(word) + sj("われる") }
        if ends(word, Kana.su) { return stem(word) + sj("される") }
        return word + sj("される")
    }

    /// phase 37.52 では「走る」「語る」「殴る」が促音便の対象に加わる。
    static func past(_ word: Bytes, later: Bool) -> Bytes {
        let tail = right(word, 4)
        if tail == Kana.teru { return copy(word, 1, word.count - 4) + sj("た") }
        if tail == Kana.garu || tail == Kana.karu || (later && laterPastWords.contains(tail)) {
            return stem(word) + sj("った")
        }
        if ends(word, Kana.ru) { return stem(word) + sj("た") }
        if ends(word, Kana.u) { return stem(word) + sj("った") }
        if ends(word, Kana.su) { return stem(word) + sj("した") }
        return word + sj("した")
    }

    static func volitional(_ word: Bytes) -> Bytes {
        let tail = right(word, 4)
        if tail == Kana.iru { return copy(word, 1, word.count - 4) + sj("やろう") }
        if tail == Kana.eru || tail == Kana.reru { return stem(word) + sj("よう") }
        if ends(word, Kana.ru) { return stem(word) + sj("ろう") }
        if ends(word, Kana.u) { return stem(word) + sj("おう") }
        if ends(word, Kana.su) { return stem(word) + sj("そう") }
        return word + sj("しよう")
    }

    /// 「じる」のとき、phase 35 は語幹＋「て」、phase 37.52 は語幹のみ。
    static func masuStem(_ word: Bytes, later: Bool) -> Bytes {
        let tail = right(word, 4)
        if tail == Kana.jiru { return stem(word) + (later ? [] : Kana.te) }
        if [Kana.iru, Kana.eru, Kana.reru].contains(tail) { return stem(word) }
        if ends(word, Kana.ru) { return stem(word) + sj("り") }
        if ends(word, Kana.u) { return stem(word) + sj("い") }
        if ends(word, Kana.su) { return stem(word) + sj("し") }
        return word + sj("し")
    }

    static func fixVerbEnd(_ word: Bytes) -> Bytes {
        if [Kana.iru, Kana.eru, Kana.reru].contains(right(word, 4)) { return word }
        if [Kana.ru, Kana.u, Kana.su, Kana.ku, Kana.tsu].contains(right(word, 2)) { return word }
        return word + sj("する")
    }
}

// MARK: - 文末の語尾（aiw.dat）

/// `aiw.dat` の中身。見出しごとに、文末に来る語尾を並べたもの。
struct NiseHarunaSentenceEndings: Equatable {
    var agreement: [[UInt8]] = []      // #doui
    var hearsay: [[UInt8]] = []        // #denbun
    var selfContained: [[UInt8]] = []  // #jikokanketsu
    var question: [[UInt8]] = []       // #gimon
    var command: [[UInt8]] = []        // #meirei

    init() {}

    /// 見出し行の次の行から、最初の空行の手前までを読む。
    init(lines: [[UInt8]]) {
        func section(_ head: String) -> [[UInt8]] {
            var result: [[UInt8]] = []
            for (index, line) in lines.enumerated() where line == Array(head.utf8) {
                result += lines[(index + 1)...].prefix { !$0.isEmpty }
            }
            return result
        }
        agreement = section("#doui")
        hearsay = section("#denbun")
        selfContained = section("#jikokanketsu")
        question = section("#gimon")
        command = section("#meirei")
    }
}

// MARK: - 文生成以外の関数（getaistate・getword・getdms・getmatchword・getresponse・getimpression）

extension NiseHarunaSentenceGenerator {
    /// 文末の種別。
    enum SentenceKind: Int {
        case agreement, hearsay, selfContained, question, command, other
    }

    /// 文末の記号から拾った印。
    struct SentenceMarks: OptionSet {
        let rawValue: Int
        static let laugh = SentenceMarks(rawValue: 1)
        static let question = SentenceMarks(rawValue: 2)
        static let exclamation = SentenceMarks(rawValue: 4)
    }

    private var isLater: Bool { program.version == .phase3752 }

    // MARK: getaistate

    /// 辞書の統計 6 個（語数−1、名詞、形容、動詞、その他、連想先の数）をカンマでつないで返す。
    func aiState() -> String {
        var counts = [dictionary.count / 17 - 1, 0, 0, 0, 0, 0]
        let columns = isLater ? [2, 3, 4, 6] : [2, 3, 4]
        for position in stride(from: 0, to: dictionary.count, by: 17) {
            switch left(line(dictionary, position + 1), 2) {
            case Array("\\m".utf8): counts[1] += 1
            case Array("\\k".utf8): counts[2] += 1
            case Array("\\d".utf8): counts[3] += 1
            default: counts[4] += 1
            }
            for column in columns {
                let text = line(dictionary, position + column)
                let commas = text.filter { $0 == 0x2C }.count
                // phase 35 は要素数、phase 37.52 は区切りを含むときだけ要素数（1 要素は 0 と数える）。
                if commas > 0 {
                    counts[5] += commas + 1
                } else if !isLater, !text.isEmpty {
                    counts[5] += 1
                }
            }
        }
        return counts.map(String.init).joined(separator: ",")
    }

    // MARK: getword・getdms

    /// 品詞（カンマ区切り、部分一致）の合う語を辞書から無作為に引く。空白は `\ ` にして返す。
    mutating func word(kinds: Bytes) throws -> Bytes {
        guard recordCount >= 1 else { throw GenerationError.dictionaryTooSmall }
        return Self.escapingSpaces(try randomWord(split(kinds)).0)
    }

    /// 「名詞＋に／を＋動詞＋名詞」の短い句。
    mutating func dms() throws -> Bytes {
        let transitive = randInt(2) == 1
        let first = try word(kinds: Array("\\ms,\\mz".utf8))
        let verb = try word(kinds: Array(transitive ? "\\dw".utf8 : "\\dn".utf8))
        let last = try word(kinds: Array("\\ms".utf8))
        return first + Self.encode(transitive ? "を" : "に") + Self.fixVerbEnd(verb) + last
    }

    // MARK: getmatchword

    /// 入力文に（バイト単位の部分一致で）含まれる辞書の語。
    /// phase 35 はカンマ区切り、phase 37.52 は `語`＋バイト値 1＋`品詞行`＋CRLF の並び。
    func matchWord(_ text: Bytes) -> Bytes {
        var output: Bytes = []
        for lines in isLater ? [dictionary, secondary] : [dictionary] {
            for position in stride(from: 0, to: lines.count, by: 17) {
                let word = Bytes(lines[position].dropFirst())
                guard pos(word, text) != 0 else { continue }
                if isLater {
                    output += word + [0x01] + line(lines, position + 1) + [0x0D, 0x0A]
                } else {
                    output += word + [0x2C]
                }
            }
        }
        if !isLater, output.last == 0x2C { output.removeLast() }
        return output
    }

    // MARK: 文末の分類

    /// 文末の記号を剥がしながら印を拾い、残った文末を `aiw.dat` の語尾と後方一致で比べる。
    func classify(_ sentence: Bytes) -> (kind: SentenceKind, marks: SentenceMarks) {
        var text = sentence
        var marks: SentenceMarks = []
        var changed = true
        while changed {
            changed = false
            // この 2 つはループの先頭で 1 回だけ取る。
            let last1 = right(text, 1), last2 = right(text, 2)
            func drop(_ count: Int) {
                text = left(text, text.count - count)
                changed = true
            }
            if Self.strippedSingles.contains(last1) { drop(1) }
            if Self.strippedDoubles.contains(last2) { drop(2) }
            if last2 == Self.Marker.laugh { marks.insert(.laugh); drop(2) }
            if last2 == Self.Marker.wideExclamation { marks.insert(.exclamation); drop(2) }
            // 2 バイト取っているので、残りが 1 文字だけのときしか成り立たない。
            if last2 == [0x21] { marks.insert(.exclamation); drop(1) }
            if last2 == Self.Marker.wideQuestion { marks.insert(.question); drop(2) }
            if last2 == [0x3F] { marks.insert(.question); drop(1) }
            // 顔文字だけは更新後の文で判定する。
            if right(text, Self.Marker.face.count) == Self.Marker.face { drop(Self.Marker.face.count) }
        }
        func ends(_ list: [Bytes]) -> Bool { list.contains { right(text, $0.count) == $0 } }
        let asked = marks.contains(.question)
        if ends(endings.agreement) { return (.agreement, marks) }
        if !asked, ends(endings.hearsay) { return (.hearsay, marks) }
        if !asked, ends(endings.selfContained) { return (.selfContained, marks) }
        if asked ? !endings.question.isEmpty : ends(endings.question) { return (.question, marks) }
        if ends(endings.command) { return (.command, marks) }
        return (.other, marks)
    }

    // MARK: getresponse・getimpression

    private typealias Phrase = NiseHarunaSentenceProgram.ResponsePhrase

    private func phrase(_ phrase: Phrase) -> Bytes {
        phrase.rawValue < program.responsePhrases.count ? program.responsePhrases[phrase.rawValue] : []
    }

    private struct Prepared {
        var matchList: Bytes
        var matched: [Bytes]
        var kind: SentenceKind
        var marks: SentenceMarks
        var tail: Bytes

        var matchedWords: [Bytes] { matched.map { Bytes($0.prefix { $0 != 0x01 }) } }
    }

    /// 入力文から一致語を拾い、その 1 つを起点に連想の列を作って、文末を分類する。
    private mutating func prepare(_ sentence: Bytes) throws -> Prepared {
        guard isLater, !program.responsePhrases.isEmpty else { throw GenerationError.responseUnavailable }
        let list = matchWord(sentence)
        // CRLF で終わる行だけを数える。
        var matched: [Bytes] = []
        var current: Bytes = []
        var index = 0
        while index < list.count {
            if list[index] == 0x0D, index + 1 < list.count, list[index + 1] == 0x0A {
                matched.append(current)
                current = []
                index += 2
            } else {
                current.append(list[index])
                index += 1
            }
        }
        var topic: Bytes = []
        if !matched.isEmpty {
            let pick = matched[min(max(randInt(matched.count), 0), matched.count - 1)]
            topic = Bytes(pick.prefix { $0 != 0x01 })
        }
        try buildChain(from: topic)
        let (kind, marks) = classify(sentence)
        return Prepared(matchList: list, matched: matched, kind: kind, marks: marks, tail: right(sentence, 14))
    }

    /// 連想列から（なければ辞書から）語を取る。空白はそのまま。
    private mutating func pick(_ kinds: String) throws -> Bytes {
        try getWord(Array(kinds.utf8)).0
    }

    /// 入力文に含まれていた語が出たら引き直す。
    private mutating func pickNew(_ kinds: String, _ prepared: Prepared) throws -> Bytes {
        let exclude = prepared.matchedWords
        for _ in 0..<1_000_000 {
            let word = try pick(kinds)
            if !exclude.contains(word) { return word }
        }
        throw GenerationError.noMatchingWord
    }

    /// 一致語の品詞欄か連想列の品詞行に、その品詞を含むものがあるか。
    private func available(_ kinds: String, _ prepared: Prepared) -> Bool {
        let needle = Array(kinds.utf8)
        for entry in prepared.matched {
            let fields = entry.split(separator: 0x01, maxSplits: 1, omittingEmptySubsequences: false)
            if fields.count > 1, pos(needle, Bytes(fields[1])) != 0 { return true }
        }
        return chainTags.contains { pos(needle, $0) != 0 }
    }

    private mutating func hesitation() -> Bytes {
        phrase([Phrase.hmm0, .hmm1, .hmm2, .hmm3][min(max(randInt(4), 0), 3)])
    }

    private mutating func affirmation() -> Bytes {
        phrase([Phrase.yes0, .yes1, .yes2, .yes3][min(max(randInt(4), 0), 3)])
    }

    private func withSuffix(_ word: Bytes, _ suffix: Phrase) -> Bytes {
        Self.addUnlessIRu(word, phrase(suffix))
    }

    /// 疑問への応答。`getresponse` と `getimpression` で共通。
    private mutating func answerQuestion(_ prefix: Bytes, _ prepared: Prepared) throws -> Bytes {
        let keyed: [(Phrase, Phrase)] = [
            (.kDoko, .aDoko), (.kNan, .aNan), (.kDaijoubu, .aDaijoubu), (.kRuno, .aRuno),
        ]
        for (key, answer) in keyed where pos(phrase(key), prepared.tail) != 0 {
            return prefix + phrase(answer)
        }
        switch randInt(3) {
        case 0:
            let noun = try pick("\\ms")
            let quality = try pick("\\k")
            return phrase(.s0) + affirmation() + noun + phrase(.pWa) + withSuffix(quality, .pDa) + phrase(.pYo)
        case 1:
            let noun = try pick("\\ms")
            let quality = try pickNew("\\k", prepared)
            return phrase(.s0) + hesitation() + noun + phrase(.pWa) + withSuffix(quality, .pDa) + phrase(.pYo)
        case 2:
            let first = try pickNew("\\ms", prepared)
            let second = try pick("\\ms")
            let quality = try pick("\\k")
            return phrase(.s0) + hesitation() + first + phrase(.pGa) + withSuffix(quality, .pDa)
                + phrase(.pKara) + second + phrase(.pMo) + withSuffix(quality, .pNa) + phrase(.pNjanai)
        default:
            return prefix
        }
    }

    /// 笑い・特定の語で決まる応答。該当しなければ `nil`。
    private func fixedAnswer(_ prefix: Bytes, _ prepared: Prepared) -> Bytes? {
        if prepared.marks.contains(.laugh) { return prefix + phrase(.aLaugh) }
        let keyed: [(Phrase, Phrase)] = [(.kKoto, .aKoto), (.kOu, .aSuki), (.kKana, .aSuki), (.kGomen, .aGomen)]
        for (key, answer) in keyed where pos(phrase(key), prepared.tail) != 0 {
            return prefix + phrase(answer)
        }
        return nil
    }

    private func answerCommand(_ prefix: Bytes, _ prepared: Prepared) -> Bytes {
        pos(phrase(.kKudasai), prepared.tail) != 0 ? prefix + phrase(.rWakatta) : phrase(.rYada)
    }

    /// 入力文への応答（phase 37.52 の `getresponse`）。
    mutating func response(to sentence: Bytes) throws -> Bytes {
        let prepared = try prepare(sentence)
        // 元実装は一致語一覧の入った変数を応答の入れ物に使い回す。
        let prefix = reproducesResponseQuirks ? prepared.matchList : []
        var result = prefix
        switch prepared.kind {
        case .agreement:
            switch randInt(6) {
            case 0:
                let noun = try pickNew("\\ms", prepared)
                let quality = try pick("\\k")
                result = phrase(.s0) + hesitation() + phrase(.rWatashi) + noun + phrase(.pMo)
                    + withSuffix(quality, .pDa) + phrase(.rOmou)
            case 1:
                let noun = try pickNew("\\ms", prepared)
                let quality = try pickNew("\\k", prepared)
                result = phrase(.s0) + noun + phrase(.pWa) + withSuffix(quality, .pDa) + phrase(.rShine)
            case 2:
                result = try phrase(.rHachiwari) + pickNew("\\ms", prepared) + phrase(.rOkage)
            case 3:
                result = phrase(.rSoukana)
            case 4:
                let noun = try pick("\\ms")
                let quality = try pick("\\k")
                result = phrase(.s0) + affirmation() + noun + phrase(.pWa) + withSuffix(quality, .pDa) + phrase(.pYo)
            case 5:
                result = phrase(.rSonna)
            default:
                break
            }
        case .hearsay:
            result = phrase(.rUseless)
        case .question:
            result = try answerQuestion(prefix, prepared)
        case .command:
            result = answerCommand(prefix, prepared)
        case .selfContained, .other:
            if let fixed = fixedAnswer(prefix, prepared) {
                result = fixed
            } else {
                // 6 択だが分岐は 5 つ。6 番目は何も入れない（元実装のまま）。
                switch randInt(6) {
                case 0: result = phrase(.rJiko)
                case 1: result = phrase(.rEnzetsu)
                case 2: result = try phrase(.s0) + pick("\\k") + phrase(.rNandemo)
                case 3: result = try phrase(.rSorette) + pick("\\ms") + phrase(.rNokoto)
                case 4: result = try phrase(.s7) + pick("\\ms") + phrase(.rWaruku)
                default: break
                }
            }
        }
        return result + Self.endTag
    }

    /// 入力文への感想（phase 37.52 の `getimpression`）。応答とは別の表を使う。
    mutating func impression(of sentence: Bytes) throws -> Bytes {
        let prepared = try prepare(sentence)
        var result: Bytes = []
        switch prepared.kind {
        case .agreement:
            _ = try pick("\\ms")            // 結果は使わない（連想列からは消える）
            result = phrase(.iYone)
            if randInt(1) == 0 {
                let noun = try pick("\\ms")
                let quality = try pick("\\k")
                _ = hesitation()            // 結果は使わない（乱数は 1 回使う）
                result += phrase(.iTashika) + noun + phrase(.pWa) + withSuffix(quality, .pDa) + phrase(.iKedone)
            }
        case .hearsay:
            result = phrase(.rUseless)
        case .question:
            result = try answerQuestion([], prepared)
        case .command:
            result = answerCommand([], prepared)
        case .selfContained, .other:
            // 要る品詞の語が見当たらない分岐は引き直す。
            draw: for _ in 0..<1_000_000 {
                if let fixed = fixedAnswer([], prepared) {
                    result = fixed
                    break
                }
                switch randInt(5) {
                case 0:
                    let noun = try pick("\\ms,\\mc")
                    switch randInt(2) {
                    case 0: result = phrase(.rSorette) + noun + phrase(.iHanashi)
                    case 1: result = phrase(.iSuruto) + noun + phrase(.iUgoki)
                    default: break
                    }
                case 1:
                    guard available("\\k", prepared) else { continue draw }
                    result = try phrase(.s0) + pick("\\k") + phrase(.rNandemo)
                case 2:
                    guard available("\\mp", prepared) else { continue draw }
                    let place = try pick("\\ml")
                    let person = try pick("\\mp")
                    result = phrase(.iHS7) + person + phrase(.iTte) + place + phrase(.iBakkari) + phrase(.iRoku)
                case 3:
                    guard available("\\mc", prepared) else { continue draw }
                    let company = try pick("\\mc")
                    if randInt(1) == 0 {
                        result = phrase(.iMaa) + company + phrase(.iUgoki2)
                        switch randInt(2) {
                        case 0: result += phrase(.iAkogi)
                        case 1: result += phrase(.iYakuza)
                        default: break
                        }
                    }
                case 4:
                    guard available("\\dg", prepared) else { continue draw }
                    let first = try pick("\\dg")
                    let second = try pick("\\dg")
                    result = phrase(.s0) + Self.fixVerbEnd(first) + phrase(.iYori)
                        + Self.past(second, later: true) + phrase(.iHou)
                default:
                    break
                }
                break
            }
        }
        return result + Self.endTag
    }

    // MARK: 文末の記号

    private static let strippedSingles: Set<Bytes> = [[0x20], [0x29], [0x28]]
    private static let strippedDoubles: Set<Bytes> = Set(["　", "）", "（", "・", "‥", "…", "。"].map(encode))

    private enum Marker {
        static let laugh = encode("笑")
        static let wideExclamation = encode("！")
        static let wideQuestion = encode("？")
        /// 文末から取り除く顔文字 1 種（9 バイト）。
        static let face: Bytes = [0x28, 0x3B, 0x81, 0x4C, 0x84, 0x44, 0x60, 0x29, 0xC9]
    }
}
