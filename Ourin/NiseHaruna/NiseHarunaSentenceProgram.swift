import CryptoKit
import Foundation

/// 偽春菜 `shiori.dll` のランダムトーク文型を、利用者の手元の DLL から読み出したもの。
///
/// 文型は DLL のデータではなくコード（1 つの大きな関数の `case` 分岐）として入っている。
/// ここではそのコードを静的に読み、「語を取る」「連結する」「乱数で分岐する」といった
/// 文の並びへ直す。DLL を実行もエミュレートもしない。
/// 文型と定型句そのものは Ourin に同梱せず、読み出した結果もメモリ上にだけ持つ。
///
/// 対応するのは SHA-256 が一致する既知の版だけ（`Profile.known`）。
struct NiseHarunaSentenceProgram {
    indirect enum Expr: Equatable {
        /// DLL 内の定型句（仮想アドレスで引く）。
        case phrase(UInt32)
        case local(Int)
        /// `local[offset + 8 * index]`
        case indexedLocal(Int, Expr)
        /// 生成中の文。
        case sentence
        /// 名前（0: さくら側、1: うにゅう側、2: 3 人目）。
        case name(Int)
        /// 直前に引いた乱数（引いた位置で区別する）。
        case random(UInt32)
        case int(Int)
        case add(Expr, Int)
        case mul(Expr, Int)
        case pos(Expr, Expr)
        case len(Expr)
        case hour
        case parentLocal(Int)
        case flag
        case registerVariable
    }

    enum Destination: Equatable {
        case sentence
        case local(Int)
    }

    enum Relation: String {
        case equal = "==", notEqual = "!=", less = "<", greaterOrEqual = ">="
        case greater = ">", lessOrEqual = "<="
    }

    enum Condition: Equatable {
        case stringEqual(Expr, Expr)
        case stringNotEqual(Expr, Expr)
        case compare(Relation, Expr, Expr)
    }

    enum Function: String {
        case right = "Right", left = "Left", copy = "Copy", intToStr = "IntToStr"
        case pickAis = "PickAis", aisSentence = "AisSentence"
        case adjAdv = "AdjAdv", adjStem = "AdjStem", addUnlessIRu = "AddUnlessIRu"
        case causative = "Causative", imperative = "Imperative", negative = "Negative"
        case teForm = "TeForm", teIru = "TeIru", passiveTe = "PassiveTe", passive = "Passive"
        case past = "Past", volitional = "Volitional", masuStem = "MasuStem"
        case fixVerbEnd = "FixVerbEnd", gurongi = "Gurongi", randWordEsc = "RandWordEsc"
        case getWordNonU = "GetWordNonU", goodsName = "GoodsName"
        case shopName = "ShopName", titleName = "TitleName"
    }

    struct SwitchCase: Equatable {
        var values: [Int]
        var body: [Statement]
    }

    indirect enum Statement: Equatable {
        /// 連想列（なければ辞書）から品詞の合う語を取る。`local` に語、`local + 4` に品詞行。
        case getWord(Int, Expr)
        case copyRecord(Int, Int)
        case set(Destination, [Expr])
        case function(Destination, Function, [Expr])
        case random(UInt32, Expr)
        case setFlag(Expr)
        case setRegisterVariable(Expr)
        case storeParent(Int, Expr)
        case storeLocal(Int, Expr)
        case ifElse(Condition, [Statement], [Statement])
        case switchOn(Expr, [SwitchCase], [Statement])
        case loop([Statement])
        case continueLoop
        /// 文型の選び直し。
        case retry
    }

    /// 文型番号の引き方。`RandInt(2)` が 0 なら `RandInt(tens0)*10 + RandInt(ones)`、
    /// 1 なら `RandInt(tens1)*10 + base1 + RandInt(ones)`。`max` を超えたら引き直す。
    struct Dispatch: Equatable {
        var tens0: Int
        var tens1: Int
        var base1: Int
        var ones: Int
        var max: Int
    }

    enum Version: Equatable {
        case phase35
        case phase3752
    }

    enum ExtractionError: Error, Equatable {
        case notPortableExecutable
        /// 既知の版ではない（SHA-256 が一致しない）。
        case unknownVersion(sha256: String)
        /// 既知の版なのに想定外のコードだった。
        case unsupportedCode(String)
    }

    var version: Version
    var phrases: [UInt32: [UInt8]]
    var templates: [Int: [Statement]]
    /// 引き直しになる文型番号（欠番）。
    var retry: Set<Int>
    /// 全文型に共通の後置処理。
    var tail: [Statement]
    var dispatch: Dispatch
    /// 補助関数（品名・店名・題名・`ais.dat` の文）が使う定型句。並びは `HelperPhrase`。
    var helperPhrases: [[UInt8]]
    /// 変換表（1 文字 → 置き換え）。
    var gurongi: [[UInt8]: [UInt8]]
    var katakanaToHiragana: [[UInt8]: [UInt8]]
    /// 応答（`getresponse`・`getimpression`）の定型句。並びは `ResponsePhrase`。phase 35 では空。
    var responsePhrases: [[UInt8]] = []

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// `data` が既知の版の `shiori.dll` なら文型を取り出す。
    init(shioriDLL data: Data) throws {
        let digest = Self.sha256(data)
        guard let profile = Profile.known[digest] else {
            throw ExtractionError.unknownVersion(sha256: digest)
        }
        guard let image = NiseHarunaPEImage(data: data) else {
            throw ExtractionError.notPortableExecutable
        }
        self = try Builder.build(image: image, profile: profile)
    }

    /// 取り出し済みの中身から組み立てる（試験用）。
    init(
        version: Version, phrases: [UInt32: [UInt8]], templates: [Int: [Statement]], retry: Set<Int>,
        tail: [Statement], dispatch: Dispatch, helperPhrases: [[UInt8]],
        gurongi: [[UInt8]: [UInt8]], katakanaToHiragana: [[UInt8]: [UInt8]],
        responsePhrases: [[UInt8]] = []
    ) {
        self.version = version
        self.phrases = phrases
        self.templates = templates
        self.retry = retry
        self.tail = tail
        self.dispatch = dispatch
        self.helperPhrases = helperPhrases
        self.gurongi = gurongi
        self.katakanaToHiragana = katakanaToHiragana
        self.responsePhrases = responsePhrases
    }
}

// MARK: - 版ごとの位置

extension NiseHarunaSentenceProgram {
    /// 版ごとのコード上の位置。位置は解析で確かめた事実で、台詞や文型は含まない。
    struct Profile {
        enum Signature {
            case wordOut, wordSuffixOut, out, outNested, optionalOutNested, kindsRecordNested, hour
        }

        var version: Version
        /// 文型 0 の先頭。
        var start: UInt32
        /// 共通の後置処理の先頭。
        var tail: UInt32
        /// `\e` を付ける位置（文生成関数の出口）。
        var end: UInt32
        /// 文型番号を引き直すループの先頭。
        var retry: UInt32
        /// 文型ジャンプテーブルと要素数。
        var table: UInt32
        var tableCount: Int
        /// 名前 3 つを指すグローバル変数。
        var names: [UInt32]
        /// 生成中の文の置き場所。`nil` は `esi` が指す（phase 35）、数値は `[ebp + 数値]`。
        var sentenceLocal: Int?
        var dispatch: Dispatch
        var gurongi: Range<UInt32>
        var katakana: Range<UInt32>
        var helperPhrases: [UInt32]
        var responsePhrases: [UInt32] = []
        var runtime: [UInt32: String]
        var helpers: [UInt32: (Function, Signature)]

        static let known: [String: Profile] = [
            "ab26eae0aa69e563158cf07159485e1616af6fcdc32bc6bfb2ec7e687d35391e": phase35,
            "d6f188320aa2b5ba298e37462d0def5a66bf7a3d38448d7ab1405609247001b4": phase3752,
        ]

        /// phase 35（v3.7.35h、2001-01-05）の `data/shiori.dll`。
        static let phase35 = Profile(
            version: .phase35,
            start: 0x41294D, tail: 0x41D767, end: 0x41D8EC, retry: 0x41258B,
            table: 0x4125ED, tableCount: 216,
            names: [0x429670, 0x429674, 0x429678],
            sentenceLocal: nil,
            dispatch: Dispatch(tens0: 22, tens1: 12, base1: 100, ones: 11, max: 215),
            gurongi: 0x40DB64..<0x40EA9C, katakana: 0x40C9A8..<0x40DB64,
            helperPhrases: [
                0x411FD4, 0x411FE4, 0x411FF8, 0x412004, 0x41201C, 0x412030, 0x412190, 0x4121A0, 0x4121B0,
                0x412420, 0x412430, 0x412444, 0x412458, 0x41246C, 0x41247C, 0x412490, 0x4124A0, 0x4124AC,
                0x4124C0, 0x4124D0, 0x4124E0, 0x4124F4, 0x412508, 0x412520, 0x41253C,
                0x4276F4, 0x427700, 0x42770C, 0x427718,
            ],
            runtime: [
                0x403334: "LStrClr", 0x403358: "LStrArrayClr", 0x403388: "LStrAsg", 0x4033CC: "LStrLAsg",
                0x403590: "LStrLen", 0x403798: "LStrCopy", 0x4036A0: "LStrCmp", 0x4037D8: "Pos",
                0x403598: "LStrCat", 0x4035DC: "LStrCat3", 0x403650: "LStrCatN", 0x403744: "LStrAddRef",
                0x403AD8: "CopyRecord", 0x403918: "InitArray", 0x4039E4: "FinArray", 0x4039B8: "FinRecord",
                0x410E0C: "RandInt", 0x40ECB0: "Right", 0x40EC4C: "Left", 0x40EE10: "Match",
                0x4118A4: "GetWordK", 0x427720: "PickAis", 0x406810: "IntToStr",
            ],
            helpers: [
                0x40EE28: (.adjAdv, .wordOut), 0x40EEE8: (.adjStem, .wordOut),
                0x40EF74: (.addUnlessIRu, .wordSuffixOut), 0x40F050: (.causative, .wordOut),
                0x40F368: (.imperative, .wordOut), 0x40F688: (.negative, .wordOut),
                0x40F930: (.teForm, .wordOut), 0x40F9B0: (.teIru, .wordOut),
                0x40FCF4: (.passiveTe, .wordOut), 0x40FD74: (.passive, .wordOut),
                0x410020: (.past, .wordOut), 0x410298: (.volitional, .wordOut),
                0x410574: (.masuStem, .wordOut), 0x410874: (.fixVerbEnd, .wordOut),
                0x40DB64: (.gurongi, .wordOut), 0x411570: (.randWordEsc, .wordOut),
                0x427628: (.aisSentence, .out), 0x411D68: (.getWordNonU, .kindsRecordNested),
                0x411E78: (.goodsName, .outNested), 0x412048: (.shopName, .optionalOutNested),
                0x4121B4: (.titleName, .optionalOutNested), 0x40EC20: (.right, .hour),
            ]
        )

        /// phase 37.52（2001-01-17 の差分）の `data/shiori.dll`。
        static let phase3752 = Profile(
            version: .phase3752,
            start: 0x4155AF, tail: 0x421753, end: 0x4218EC, retry: 0x4151BD,
            table: 0x41521F, tableCount: 228,
            names: [0x42F690, 0x42F694, 0x42F698],
            sentenceLocal: -0xC,
            dispatch: Dispatch(tens0: 23, tens1: 12, base1: 110, ones: 11, max: 227),
            gurongi: 0x40ED30..<0x40FC68, katakana: 0x40DB74..<0x40ED30,
            helperPhrases: [
                0x414C0C, 0x414C1C, 0x414C30, 0x414C3C, 0x414C54, 0x414C68, 0x414DC8, 0x414DD8, 0x414DE8,
                0x415058, 0x415068, 0x41507C, 0x415090, 0x4150A4, 0x4150B4, 0x4150C8, 0x4150D8, 0x4150E4,
                0x4150F8, 0x415108, 0x415118, 0x41512C, 0x415140, 0x415158, 0x415174,
                0x42C334, 0x42C340, 0x42C34C, 0x42C358,
            ],
            responsePhrases: [
                0x411FD4, 0x411FE8, 0x411FF8, 0x41200C, 0x412074, 0x412084, 0x412094, 0x4120A8,
                0x414050, 0x41416C, 0x41417C, 0x41419C, 0x4141AC, 0x4141C4, 0x4141D4, 0x4141F4,
                0x414204, 0x41409C, 0x414078, 0x414114, 0x414220, 0x41422C, 0x41406C, 0x41423C,
                0x414248, 0x41429C, 0x4142C0, 0x4142D0, 0x4142EC, 0x4142FC, 0x414318, 0x414328,
                0x414340, 0x41405C, 0x414084, 0x4140A8, 0x4140BC, 0x4140D4, 0x4140F4, 0x414124,
                0x414144, 0x414260, 0x414274, 0x414288, 0x41436C, 0x41438C, 0x4143CC, 0x4143EC,
                0x414400, 0x414414, 0x414420, 0x412EAC, 0x412EEC, 0x412F18, 0x4131A0, 0x4131B0,
                0x4131D4, 0x413228, 0x413238, 0x413248, 0x41326C, 0x4132A0, 0x4132C0, 0x4132E0,
                0x41330C, 0x413344, 0x413354,
            ],
            runtime: [
                0x403334: "LStrClr", 0x403358: "LStrArrayClr", 0x403388: "LStrAsg", 0x4033CC: "LStrLAsg",
                0x403590: "LStrLen", 0x403798: "LStrCopy", 0x4036A0: "LStrCmp", 0x4037D8: "Pos",
                0x403598: "LStrCat", 0x4035DC: "LStrCat3", 0x403650: "LStrCatN", 0x403744: "LStrAddRef",
                0x403B6C: "CopyRecord", 0x4039AC: "InitArray", 0x403A78: "FinArray", 0x403A4C: "FinRecord",
                0x411F14: "RandInt", 0x40FD90: "Right", 0x40FD2C: "Left", 0x40FEF0: "Match",
                0x414940: "GetWordK", 0x42C360: "PickAis", 0x406A1C: "IntToStr",
            ],
            helpers: [
                0x40FF08: (.adjAdv, .wordOut), 0x40FFC8: (.adjStem, .wordOut),
                0x410054: (.addUnlessIRu, .wordSuffixOut), 0x410130: (.causative, .wordOut),
                0x410448: (.imperative, .wordOut), 0x410768: (.negative, .wordOut),
                0x410A10: (.teForm, .wordOut), 0x410A90: (.teIru, .wordOut),
                0x410DD4: (.passiveTe, .wordOut), 0x410E54: (.passive, .wordOut),
                0x411100: (.past, .wordOut), 0x4113B8: (.volitional, .wordOut),
                0x411694: (.masuStem, .wordOut), 0x411988: (.fixVerbEnd, .wordOut),
                0x40ED30: (.gurongi, .wordOut), 0x42CADC: (.randWordEsc, .wordOut),
                0x42C268: (.aisSentence, .out), 0x4149A0: (.getWordNonU, .kindsRecordNested),
                0x414AB0: (.goodsName, .outNested), 0x414C80: (.shopName, .optionalOutNested),
                0x414DEC: (.titleName, .optionalOutNested), 0x40FD00: (.right, .hour),
            ]
        )
    }

    /// `responsePhrases` の並び。名前は役割の目印で、中身は DLL から読む。
    /// `k…` は入力文の末尾に探す語、`p…` は助詞、`a…`・`r…`・`i…` は応答の定型句。
    enum ResponsePhrase: Int, CaseIterable {
        case hmm0, hmm1, hmm2, hmm3, yes0, yes1, yes2, yes3
        case s0, kDoko, aDoko, kNan, aNan, kDaijoubu, aDaijoubu, kRuno
        case aRuno, pWa, pDa, pYo, pGa, pKara, pMo, pNa
        case pNjanai, aLaugh, kKoto, aKoto, kOu, aSuki, kKana, kGomen
        case aGomen, rWatashi, rOmou, rShine, rHachiwari, rOkage, rSoukana, rSonna
        case rUseless, kKudasai, rWakatta, rYada, rJiko, rEnzetsu, rNandemo, rSorette
        case rNokoto, s7, rWaruku, iYone, iTashika, iKedone, iHanashi, iSuruto
        case iUgoki, iHS7, iTte, iBakkari, iRoku, iMaa, iUgoki2, iAkogi
        case iYakuza, iYori, iHou
    }

    /// `helperPhrases` の並び。
    enum HelperPhrase {
        static let goods = 0          // 6 個
        static let shop = 6           // 3 個
        static let title = 9          // 16 個
        static let aisEndings = 25    // 3 個
        static let aisSuffix = 28
    }
}

// MARK: - コードの持ち上げ

private typealias Program = NiseHarunaSentenceProgram
private typealias Instruction = NiseHarunaX86Instruction

/// レジスタやスタックの中身を「記号」として追った値。
private indirect enum Value: Equatable {
    case imm(Int)
    case str(UInt32, [UInt8])
    /// ローカル変数のアドレス。
    case addr(Int)
    case loc(Int)
    case glob(UInt32)
    case reg(String)
    case result(UInt32)
    case rand(UInt32, Value)
    case pos(Value, Value)
    case len(Value)
    case hour
    case add(Value, Int)
    case mul(Value, Int)
    case low8(Value)
    case regvar
    case mem(Value, Int)
    case idx(Int, Value)
    case sentence
    case sentenceRef
    case parent
    case binop(String, Value, Value)
    case unknown
}

private enum Place: Equatable {
    case frame(Int)
    case global(UInt32)
    case relative(Value, Int)
    case indexed(Int, Value)
    case unknown
}

private enum Flags: Equatable {
    case compare(Value, Value)
    case stringCompare(Value, Value)
}

private enum Lifted {
    case random(UInt32, Value)
    case getWord(Value, Value)
    case copyRecord(Value, Value)
    case concat(Value, [Value])
    case append(Value, Value)
    case assign(Value, Value)
    case function(Value, Program.Function, [Value])
    case store(Place, Value, isByte: Bool)
    case setFlag(Value)
    case setRegister(Value)
    case unknown(String)
}

private enum Terminator {
    case goto(Int?)
    case branch(op: String, flags: Flags?, target: Int?, next: Int?)
    case table(Value, [Int])
    case ret
}

private struct LiftedBlock {
    var statements: [Lifted]
    var terminator: Terminator
}

/// 逆アセンブル結果を基本ブロックに分け、Delphi の定型コード列を文へ持ち上げる。
private struct Lifter {
    private static let tracked: Set<String> = ["eax", "edx", "ecx", "ebx", "esi", "edi"]
    private static let low8: [String: String] = ["al": "eax", "bl": "ebx", "cl": "ecx", "dl": "edx"]

    private struct State {
        var registers: [String: Value]
        var stack: [Value] = []
        var flags: Flags?
    }

    let image: NiseHarunaPEImage
    let profile: Program.Profile
    /// 文生成関数の中として読む（文・フラグ・親フレームの別名を有効にする）。
    let sentenceMode: Bool
    private let temporaryRegister: String
    private(set) var instructions: [Instruction] = []
    private(set) var leaders: [Int] = []
    private(set) var blocks: [Int: LiftedBlock] = [:]
    private var jumpTables: [Int: [Int]] = [:]

    init(image: NiseHarunaPEImage, profile: Program.Profile, range: Range<UInt32>,
         sentenceMode: Bool, stopAtReturn: Bool = false) throws {
        self.image = image
        self.profile = profile
        self.sentenceMode = sentenceMode
        self.temporaryRegister = profile.sentenceLocal == nil ? "edi" : "esi"
        try disassemble(range: range, stopAtReturn: stopAtReturn)
        split()
        lift()
    }

    // MARK: 逆アセンブル

    /// コード中に置かれたジャンプテーブル（データ）を見つけながら読み進める。
    private mutating func disassemble(range: Range<UInt32>, stopAtReturn: Bool) throws {
        var tables: [UInt32: Int] = [:]
        while true {
            var list: [Instruction] = []
            var address = range.lowerBound
            var found: (UInt32, Int)?
            scan: while address < range.upperBound {
                if let count = tables[address] {
                    address += UInt32(4 * count)
                    continue
                }
                let instruction = NiseHarunaX86Decoder.decode(image, at: address)
                list.append(instruction)
                address += UInt32(instruction.length)
                if let table = Self.tableAddress(instruction), tables[table] == nil {
                    for previous in list.dropLast().suffix(3).reversed() {
                        if previous.mnemonic == "cmp", previous.operands.count == 2,
                           previous.operands[0] == .register("eax"),
                           case .immediate(let limit) = previous.operands[1] {
                            found = (table, limit + 1)
                            break
                        }
                    }
                    guard found != nil else {
                        throw Program.ExtractionError.unsupportedCode(
                            String(format: "jump table without bound at %x", instruction.address))
                    }
                    break scan
                }
                if stopAtReturn, instruction.mnemonic == "ret" { break }
            }
            guard let (table, count) = found else {
                instructions = list
                break
            }
            tables[table] = count
        }
        for instruction in instructions {
            guard let table = Self.tableAddress(instruction), let count = tables[table] else { continue }
            var entries: [Int] = []
            for index in 0..<count {
                guard let entry = image.u32(at: table + UInt32(4 * index)) else {
                    throw Program.ExtractionError.unsupportedCode("jump table outside image")
                }
                entries.append(Int(entry))
            }
            jumpTables[Int(instruction.address)] = entries
        }
    }

    /// `jmp dword ptr [4*eax + T]` の T。
    private static func tableAddress(_ instruction: Instruction) -> UInt32? {
        guard instruction.mnemonic == "jmp", instruction.operands.count == 1,
              case .memory(let memory) = instruction.operands[0],
              memory.base == nil, memory.index == "eax", memory.scale == 4 else { return nil }
        return UInt32(truncatingIfNeeded: memory.displacement)
    }

    private static func isJump(_ instruction: Instruction) -> Bool {
        instruction.mnemonic.hasPrefix("j")
    }

    // MARK: 基本ブロック

    private mutating func split() {
        var set: Set<Int> = []
        if let first = instructions.first { set.insert(Int(first.address)) }
        for (index, instruction) in instructions.enumerated() {
            let next = index + 1 < instructions.count ? Int(instructions[index + 1].address) : nil
            if Self.isJump(instruction), let target = instruction.directTarget {
                set.insert(target)
                if let next { set.insert(next) }
            }
            if let entries = jumpTables[Int(instruction.address)] {
                set.formUnion(entries)
                if let next { set.insert(next) }
            }
            if instruction.mnemonic == "ret", let next { set.insert(next) }
        }
        let addresses = Set(instructions.map { Int($0.address) })
        leaders = set.filter { addresses.contains($0) }.sorted()
    }

    private mutating func lift() {
        var position: [Int: Int] = [:]
        for (index, instruction) in instructions.enumerated() { position[Int(instruction.address)] = index }
        var jumped: Set<Int> = []
        for instruction in instructions where Self.isJump(instruction) {
            if let target = instruction.directTarget { jumped.insert(target) }
        }
        for entries in jumpTables.values { jumped.formUnion(entries) }

        var carry: State?
        for (blockIndex, leader) in leaders.enumerated() {
            let end = blockIndex + 1 < leaders.count ? leaders[blockIndex + 1] : nil
            var index = position[leader]!
            var state = fresh()
            if let carried = carry, !jumped.contains(leader) { state = carried }
            carry = nil
            var statements: [Lifted] = []
            var terminator: Terminator?
            while index < instructions.count, end.map({ Int(instructions[index].address) < $0 }) ?? true {
                if let result = step(instructions[index], &state, &statements) { terminator = result }
                index += 1
            }
            let next = index < instructions.count ? Int(instructions[index].address) : nil
            let finished: Terminator
            switch terminator {
            case .none:
                finished = .goto(next)
                carry = state
            case .some(.branch(let op, let flags, let target, _)):
                finished = .branch(op: op, flags: flags, target: target, next: next)
                carry = state
            case .some(let other):
                finished = other
            }
            blocks[leader] = LiftedBlock(statements: statements, terminator: finished)
        }
    }

    private func fresh() -> State {
        var registers: [String: Value] = [:]
        for name in Self.tracked { registers[name] = .reg(name) }
        if sentenceMode {
            if profile.sentenceLocal == nil { registers["esi"] = .sentenceRef }
            registers[temporaryRegister] = .regvar
        }
        return State(registers: registers)
    }

    // MARK: オペランド

    private func constant(_ value: Int) -> Value {
        let unsigned = UInt32(truncatingIfNeeded: value)
        if unsigned >= image.imageBase &+ 0x1000, let text = image.longString(at: unsigned) {
            return .str(unsigned, text)
        }
        return .imm(Int(Int32(bitPattern: unsigned)))
    }

    private func place(_ memory: Instruction.Memory, _ state: State) -> Place {
        if memory.base == "ebp", memory.index == nil, memory.displacement != 0 {
            return .frame(memory.displacement)
        }
        if memory.base == nil, memory.index == nil {
            return .global(UInt32(truncatingIfNeeded: memory.displacement))
        }
        if let base = memory.base, memory.index == nil {
            return .relative(state.registers[base] ?? .reg(base), memory.displacement)
        }
        if memory.base == "ebp", let index = memory.index, memory.scale == 8, memory.displacement != 0 {
            return .indexed(memory.displacement, state.registers[index] ?? .reg(index))
        }
        return .unknown
    }

    private func load(_ place: Place) -> Value {
        switch place {
        case .frame(let offset):
            if sentenceMode, offset == 8 { return .parent }
            if sentenceMode, offset == profile.sentenceLocal { return .sentence }
            return .loc(offset)
        case .global(let address):
            return .glob(address)
        case .relative(let base, let offset):
            if base == .sentenceRef, offset == 0 { return .sentence }
            return .mem(base, offset)
        case .indexed(let offset, let index):
            return .idx(offset, index)
        case .unknown:
            return .unknown
        }
    }

    private func value(_ operand: Instruction.Operand, _ state: State) -> Value {
        switch operand {
        case .register(let name):
            if Self.tracked.contains(name) { return state.registers[name]! }
            if let wide = Self.low8[name] {
                let current = state.registers[wide]!
                if case .reg = current { return .reg(name) }
                return .low8(current)
            }
            return .unknown
        case .memory(let memory):
            return load(place(memory, state))
        case .immediate(let number):
            return constant(number)
        }
    }

    // MARK: 命令 1 つ

    private func step(_ instruction: Instruction, _ state: inout State,
                      _ statements: inout [Lifted]) -> Terminator? {
        if instruction.usesFS { return nil }
        let op = instruction.mnemonic
        let args = instruction.operands
        var unknown: Lifted { .unknown(String(format: "%x ", instruction.address) + op) }

        func registerName(_ index: Int) -> String? {
            guard index < args.count, case .register(let name) = args[index] else { return nil }
            return name
        }
        func trackedName(_ index: Int) -> String? {
            registerName(index).flatMap { Self.tracked.contains($0) ? $0 : nil }
        }
        func number(_ index: Int) -> Int? {
            guard index < args.count, case .immediate(let value) = args[index] else { return nil }
            return value
        }
        func setRegister(_ name: String, _ newValue: Value) {
            if sentenceMode, name == temporaryRegister {
                statements.append(.setRegister(newValue))
                state.registers[name] = .regvar
            } else if Self.tracked.contains(name) {
                state.registers[name] = newValue
            } else if let wide = Self.low8[name] {
                state.registers[wide] = .low8(newValue)
                if sentenceMode, name == "bl" { statements.append(.setFlag(newValue)) }
            } else {
                statements.append(unknown)
            }
        }

        if op == "mov", args.count == 2 {
            let source = value(args[1], state)
            switch args[0] {
            case .register(let name): setRegister(name, source)
            case .memory(let memory): statements.append(.store(place(memory, state), source, isByte: memory.isByte))
            case .immediate: statements.append(unknown)
            }
        } else if op == "lea", args.count == 2, let destination = registerName(0),
                  case .memory(let memory) = args[1] {
            if let base = memory.base, base == memory.index, memory.scale == 4, memory.displacement == 0 {
                state.registers[destination] = .mul(state.registers[base] ?? .reg(base), 5)
            } else {
                switch place(memory, state) {
                case .frame(let offset):
                    state.registers[destination] =
                        sentenceMode && offset == profile.sentenceLocal ? .sentenceRef : .addr(offset)
                case .relative(let base, let offset):
                    state.registers[destination] = offset != 0 ? .add(base, offset) : base
                default:
                    state.registers[destination] = .unknown
                }
            }
        } else if op == "push", args.count == 1 {
            state.stack.append(value(args[0], state))
        } else if op == "pop", args.count == 1 {
            let popped = state.stack.popLast() ?? .unknown
            if let name = trackedName(0) { state.registers[name] = name == "ecx" ? .unknown : popped }
        } else if op == "xor", args.count == 2, args[0] == args[1], let name = trackedName(0) {
            state.registers[name] = .imm(0)
            if sentenceMode, name == "ebx" { statements.append(.setFlag(.imm(0))) }
        } else if ["sub", "add", "dec", "inc"].contains(op), let name = trackedName(0) {
            let before = state.registers[name]!
            let amount: Int?
            if op == "dec" || op == "inc" { amount = 1 } else { amount = number(1) }
            guard let amount else {
                let other = args.count > 1 ? value(args[1], state) : .unknown
                state.registers[name] = op == "add" && args.count > 1 && args[1] == args[0]
                    ? .mul(before, 2) : .binop(op, before, other)
                state.flags = nil
                return nil
            }
            let delta = op == "sub" || op == "dec" ? -amount : amount
            let after: Value
            switch before {
            case .add(let base, let offset): after = .add(base, offset + delta)
            case .imm(let current): after = .imm(current + delta)
            default: after = .add(before, delta)
            }
            state.registers[name] = after
            state.flags = op == "sub" || op == "dec"
                ? .compare(before, .imm(amount)) : .compare(after, .imm(0))
        } else if op == "imul", args.count == 3, args[0] == args[1], let name = trackedName(0),
                  let factor = number(2) {
            state.registers[name] = .mul(state.registers[name]!, factor)
            state.flags = nil
        } else if op == "cmp", args.count == 2 {
            state.flags = .compare(value(args[0], state), value(args[1], state))
        } else if op == "test", args.count == 2, args[0] == args[1] {
            state.flags = .compare(value(args[0], state), .imm(0))
        } else if op == "and", args.count == 2, let name = trackedName(0) {
            state.registers[name] = .binop(op, state.registers[name]!, value(args[1], state))
            state.flags = nil
        } else if op == "shl", args.count == 2, let name = trackedName(0) {
            state.registers[name] = .binop(op, state.registers[name]!, value(args[1], state))
        } else if op == "call" {
            call(instruction, &state, &statements)
        } else if op == "jmp" {
            if let entries = jumpTables[Int(instruction.address)] {
                return .table(state.registers["eax"]!, entries)
            }
            return .goto(instruction.directTarget)
        } else if op.hasPrefix("j") {
            return .branch(op: op, flags: state.flags, target: instruction.directTarget, next: nil)
        } else if op == "ret" {
            return .ret
        } else if op != "nop" {
            statements.append(unknown)
        }
        return nil
    }

    private func call(_ instruction: Instruction, _ state: inout State, _ statements: inout [Lifted]) {
        let address = instruction.address
        let target = instruction.directTarget.map { UInt32(truncatingIfNeeded: $0) }
        let eax = state.registers["eax"]!, edx = state.registers["edx"]!, ecx = state.registers["ecx"]!
        var result = Value.result(address)
        defer {
            state.registers["edx"] = .unknown
            state.registers["ecx"] = .unknown
        }

        if sentenceMode, let target, let (function, signature) = profile.helpers[target] {
            switch signature {
            case .wordOut:
                statements.append(.function(edx, function, [eax]))
            case .wordSuffixOut:
                statements.append(.function(ecx, function, [eax, edx]))
            case .out:
                statements.append(.function(eax, function, []))
            case .outNested, .optionalOutNested, .kindsRecordNested:
                if state.stack.last != .parent {
                    statements.append(.unknown(String(format: "%x nested call without parent frame", address)))
                }
                if signature == .outNested {
                    statements.append(.function(eax, function, []))
                } else {
                    statements.append(.function(edx, function, [eax]))
                }
            case .hour:
                result = .hour
            }
            state.registers["eax"] = result
            state.flags = nil
            return
        }

        switch target.flatMap({ profile.runtime[$0] }) ?? "" {
        case "RandInt":
            result = .rand(address, eax)
            statements.append(.random(address, eax))
        case "GetWordK":
            if sentenceMode, state.stack.last != .parent {
                statements.append(.unknown(String(format: "%x GetWordK without parent frame", address)))
            }
            statements.append(.getWord(edx, eax))
        case "CopyRecord":
            statements.append(.copyRecord(eax, edx))
        case "LStrCatN":
            if case .imm(let count) = edx, count >= 0, state.stack.count >= count {
                let parts = Array(state.stack.suffix(count))
                state.stack.removeLast(count)
                statements.append(.concat(eax, parts))
            } else {
                statements.append(.unknown(String(format: "%x LStrCatN", address)))
            }
        case "LStrCat":
            statements.append(.append(eax, edx))
        case "LStrCat3":
            statements.append(.concat(eax, [edx, ecx]))
        case "LStrAsg", "LStrLAsg":
            statements.append(.assign(eax, edx))
        case "LStrClr":
            statements.append(.assign(eax, .str(0, [])))
        case "LStrCmp":
            state.flags = .stringCompare(eax, edx)
            state.registers["eax"] = .unknown
            return
        case "Pos", "Match":
            result = .pos(eax, edx)
        case "LStrLen":
            result = .len(eax)
        case "Right":
            statements.append(.function(ecx, .right, [eax, edx]))
        case "Left":
            statements.append(.function(ecx, .left, [eax, edx]))
        case "LStrCopy":
            statements.append(.function(state.stack.popLast() ?? .unknown, .copy, [eax, edx, ecx]))
        case "PickAis":
            statements.append(.function(eax, .pickAis, []))
        case "IntToStr":
            statements.append(.function(edx, .intToStr, [eax]))
        case "LStrAddRef", "LStrArrayClr", "FinArray", "FinRecord", "InitArray":
            break
        default:
            statements.append(.unknown(String(format: "%x call", address)))
        }
        state.registers["eax"] = result
        state.flags = nil
    }
}

// MARK: - 構造化

private struct Builder {
    private typealias Statement = Program.Statement
    private typealias Expr = Program.Expr
    private typealias Failure = Program.ExtractionError

    private enum Term {
        case goto(Int?)
        case branch(Program.Condition, Int?, Int?)
        case table(Expr, [Int])
        case multiway(Expr, [(Int, Int)], Int?)
        case ret
    }

    private struct Block {
        var statements: [Statement]
        var term: Term
    }

    private static let exit = -1

    private let profile: Program.Profile
    private let retry: Int
    private let end: Int
    private var phrases: [UInt32: [UInt8]] = [:]
    private var blocks: [Int: Block] = [:]
    private var order: [Int] = []
    private var postDominator: [Int: Int] = [:]
    private var loopHeads: Set<Int> = []
    private var loopExit: [Int: Int] = [:]

    static func build(image: NiseHarunaPEImage, profile: Program.Profile) throws -> Program {
        let lifter = try Lifter(image: image, profile: profile,
                                range: profile.start..<profile.end, sentenceMode: true)
        var builder = Builder(profile: profile)
        try builder.convert(lifter)
        try builder.mergeSwitches()
        try builder.computePostDominators()

        var entries: [Int] = []
        for index in 0..<profile.tableCount {
            guard let entry = image.u32(at: profile.table + UInt32(4 * index)) else {
                throw Failure.unsupportedCode("template table outside image")
            }
            entries.append(Int(entry))
        }
        var retry: Set<Int> = []
        var numbers: [Int] = []
        var bodies: [[Statement]] = []
        for (number, entry) in entries.enumerated() {
            if entry == builder.retry {
                retry.insert(number)
                continue
            }
            numbers.append(number)
            bodies.append(try builder.emit(entry, stops: [Int(profile.tail)]).0)
        }
        bodies.append(try builder.emit(Int(profile.tail), stops: [builder.end]).0)
        let simplified = simplify(bodies)

        var helperPhrases: [[UInt8]] = []
        for address in profile.helperPhrases {
            guard let text = image.longString(at: address) else {
                throw Failure.unsupportedCode(String(format: "helper phrase %x", address))
            }
            helperPhrases.append(text)
        }
        var responsePhrases: [[UInt8]] = []
        for address in profile.responsePhrases {
            guard let text = image.longString(at: address) else {
                throw Failure.unsupportedCode(String(format: "response phrase %x", address))
            }
            responsePhrases.append(text)
        }
        guard responsePhrases.isEmpty || responsePhrases.count == Program.ResponsePhrase.allCases.count else {
            throw Failure.unsupportedCode("response phrase table")
        }
        return Program(
            version: profile.version,
            phrases: builder.phrases,
            templates: Dictionary(uniqueKeysWithValues: zip(numbers, simplified.dropLast())),
            retry: retry,
            tail: simplified[simplified.count - 1],
            dispatch: profile.dispatch,
            helperPhrases: helperPhrases,
            gurongi: try characterMap(image: image, profile: profile, range: profile.gurongi),
            katakanaToHiragana: try characterMap(image: image, profile: profile, range: profile.katakana),
            responsePhrases: responsePhrases
        )
    }

    private init(profile: Program.Profile) {
        self.profile = profile
        self.retry = Int(profile.retry)
        self.end = Int(profile.end)
    }

    // MARK: 値・文の変換

    private mutating func expr(_ value: Value) throws -> Expr {
        switch value {
        case .str(let address, let text):
            if address == 0 { return .int(0) }
            phrases[address] = text
            return .phrase(address)
        case .imm(let number): return .int(number)
        case .loc(let offset): return .local(offset)
        case .sentence: return .sentence
        case .glob(let address):
            guard let index = profile.names.firstIndex(of: address) else {
                throw Failure.unsupportedCode(String(format: "global %x", address))
            }
            return .name(index)
        case .rand(let address, _): return .random(address)
        case .pos(let needle, let haystack): return .pos(try expr(needle), try expr(haystack))
        case .len(let inner): return .len(try expr(inner))
        case .hour: return .hour
        case .add(let inner, let offset): return .add(try expr(inner), offset)
        case .mul(let inner, let factor): return .mul(try expr(inner), factor)
        case .idx(let offset, let index): return .indexedLocal(offset, try expr(index))
        case .mem(.parent, let offset): return .parentLocal(offset)
        case .low8(let inner): return try expr(inner)
        case .regvar: return .registerVariable
        case .reg("bl"), .reg("ebx"): return .flag
        default:
            throw Failure.unsupportedCode("expression \(value)")
        }
    }

    private func destination(_ value: Value) throws -> Program.Destination {
        switch value {
        case .sentenceRef: return .sentence
        case .addr(let offset): return .local(offset)
        default: throw Failure.unsupportedCode("destination \(value)")
        }
    }

    private func local(_ value: Value) throws -> Int {
        guard case .addr(let offset) = value else {
            throw Failure.unsupportedCode("record destination \(value)")
        }
        return offset
    }

    private mutating func condition(op: String, flags: Flags?) throws -> Program.Condition {
        switch flags {
        case nil:
            throw Failure.unsupportedCode("branch without flags")
        case .stringCompare(let left, let right):
            switch op {
            case "je": return .stringEqual(try expr(left), try expr(right))
            case "jne": return .stringNotEqual(try expr(left), try expr(right))
            default: throw Failure.unsupportedCode("string branch \(op)")
            }
        case .compare(let left, let right):
            let relation: Program.Relation
            switch op {
            case "je": relation = .equal
            case "jne": relation = .notEqual
            case "jb", "jl": relation = .less
            case "jae", "jge": relation = .greaterOrEqual
            case "ja", "jg": relation = .greater
            case "jbe", "jle": relation = .lessOrEqual
            default: throw Failure.unsupportedCode("branch \(op)")
            }
            return .compare(relation, try expr(left), try expr(right))
        }
    }

    private mutating func statement(_ lifted: Lifted) throws -> Statement {
        switch lifted {
        case .random(let address, let bound):
            return .random(address, try expr(bound))
        case .getWord(let target, let kinds):
            return .getWord(try local(target), try expr(kinds))
        case .copyRecord(let target, let source):
            return .copyRecord(try local(target), try local(source))
        case .concat(let target, let parts):
            return .set(try destination(target), try parts.map { try expr($0) })
        case .append(let target, let part):
            let resolved = try destination(target)
            let current: Expr
            switch resolved {
            case .sentence: current = .sentence
            case .local(let offset): current = .local(offset)
            }
            return .set(resolved, [current, try expr(part)])
        case .assign(let target, let source):
            return .set(try destination(target), [try expr(source)])
        case .function(let target, let function, let arguments):
            return .function(try destination(target), function, try arguments.map { try expr($0) })
        case .setFlag(let value):
            return .setFlag(try expr(value))
        case .setRegister(let value):
            return .setRegisterVariable(try expr(value))
        case .store(.relative(.parent, let offset), let value, _):
            return .storeParent(offset, try expr(value))
        case .store(.frame(let offset), let value, isByte: false):
            return .storeLocal(offset, try expr(value))
        case .store:
            throw Failure.unsupportedCode("store")
        case .unknown(let text):
            throw Failure.unsupportedCode(text)
        }
    }

    private mutating func convert(_ lifter: Lifter) throws {
        order = lifter.leaders
        for leader in order {
            let block = lifter.blocks[leader]!
            let statements = try block.statements.map { try statement($0) }
            let term: Term
            switch block.terminator {
            case .goto(let target):
                term = .goto(target)
            case .branch(let op, let flags, let target, let next):
                term = .branch(try condition(op: op, flags: flags), target, next)
            case .table(let value, let entries):
                term = .table(try expr(value), entries)
            case .ret:
                term = .ret
            }
            blocks[leader] = Block(statements: statements, term: term)
        }
    }

    // MARK: case の連鎖を 1 つの分岐にまとめる

    private static func baseAndOffset(_ expression: Expr) -> (Expr, Int) {
        if case .add(let base, let offset) = expression { return (base, offset) }
        return (expression, 0)
    }

    private func successors(_ term: Term) -> [Int?] {
        switch term {
        case .goto(let target): return [target]
        case .branch(_, let target, let next): return [target, next]
        case .table(_, let entries): return entries
        case .multiway(_, let cases, let fallback): return cases.map { $0.1 } + [fallback]
        case .ret: return []
        }
    }

    /// `sub eax, n / je / jb …` の連鎖とジャンプテーブルを、値 → 飛び先の表にする。
    private mutating func mergeSwitches() throws {
        var predecessors: [Int: Set<Int>] = [:]
        for leader in order {
            for case let successor? in Set(successors(blocks[leader]!.term)) {
                predecessors[successor, default: []].insert(leader)
            }
        }
        var dead: Set<Int> = []
        for leader in order where !dead.contains(leader) {
            guard case .branch(.compare(_, let first, .int(_)), _, _) = blocks[leader]!.term else { continue }
            let base = Self.baseAndOffset(first).0
            guard case .random = base else { continue }

            var cases: [(Int, Int)] = []
            var seen: Set<Int> = []
            var current = leader
            var fallback: Int?
            var chain: [Int] = []
            var valid = true
            func add(_ value: Int, _ target: Int) {
                if seen.insert(value).inserted { cases.append((value, target)) }
            }
            walk: while true {
                guard case .branch(.compare(let relation, let left, .int(let bound)), let target, let next)
                        = blocks[current]!.term,
                      Self.baseAndOffset(left).0 == base else {
                    fallback = current
                    chain.removeLast()
                    break
                }
                let offset = Self.baseAndOffset(left).1
                guard let target else { throw Failure.unsupportedCode("case chain without target") }
                switch relation {
                case .equal:
                    add(bound - offset, target)
                case .less:
                    for value in stride(from: max(0, -offset), to: bound - offset, by: 1) { add(value, target) }
                case .greater:
                    // cmp eax, N / ja 既定 / jmp [表]
                    guard let next, let following = blocks[next], following.statements.isEmpty,
                          case .table(let selector, let entries) = following.term,
                          Self.baseAndOffset(selector).0 == base else {
                        valid = false
                        break walk
                    }
                    let shift = Self.baseAndOffset(selector).1
                    for (index, entry) in entries.enumerated() { add(index - shift, entry) }
                    fallback = target
                    chain.append(next)
                    break walk
                default:
                    valid = false
                    break walk
                }
                if let next, let following = blocks[next], following.statements.isEmpty,
                   predecessors[next]?.count == 1 {
                    if case .goto(let destination) = following.term {
                        fallback = destination
                        chain.append(next)
                        break
                    }
                    if case .branch = following.term {
                        chain.append(next)
                        current = next
                        continue
                    }
                }
                fallback = next
                break
            }
            guard valid, !cases.isEmpty else { continue }
            blocks[leader]!.term = .multiway(base, cases, fallback)
            dead.formUnion(chain)
        }
        for leader in dead { blocks[leader] = nil }
        order.removeAll { dead.contains($0) }
    }

    // MARK: 後支配木とループ

    private func node(_ successor: Int?) -> Int {
        guard let successor, successor != retry, successor != end, blocks[successor] != nil else {
            return Self.exit
        }
        return successor
    }

    private mutating func computePostDominators() throws {
        var successorsOf: [Int: [Int]] = [:]
        var predecessorsOf: [Int: [Int]] = [Self.exit: []]
        for leader in order { predecessorsOf[leader] = [] }
        for leader in order {
            var list: [Int] = []
            if case .ret = blocks[leader]!.term {
                list = [Self.exit]
            } else {
                for successor in successors(blocks[leader]!.term).map(node) where !list.contains(successor) {
                    list.append(successor)
                }
            }
            successorsOf[leader] = list
            for successor in list { predecessorsOf[successor]!.append(leader) }
        }

        // 出口から逆向きにたどった後行順。
        var postorder: [Int] = []
        var seen: Set<Int> = [Self.exit]
        var stack: [(Int, Int)] = [(Self.exit, 0)]
        while let (current, cursor) = stack.last {
            let list = predecessorsOf[current]!
            var advanced = false
            var index = cursor
            while index < list.count {
                let candidate = list[index]
                index += 1
                if seen.insert(candidate).inserted {
                    stack[stack.count - 1].1 = index
                    stack.append((candidate, 0))
                    advanced = true
                    break
                }
            }
            if !advanced {
                postorder.append(current)
                stack.removeLast()
            }
        }
        let reversed = Array(postorder.reversed())
        var number: [Int: Int] = [:]
        for (index, current) in reversed.enumerated() { number[current] = index }
        var dominator: [Int: Int] = [Self.exit: Self.exit]
        func intersect(_ first: Int, _ second: Int) -> Int {
            var a = first, b = second
            while a != b {
                while number[a]! > number[b]! { a = dominator[a]! }
                while number[b]! > number[a]! { b = dominator[b]! }
            }
            return a
        }
        var changed = true
        while changed {
            changed = false
            for current in reversed.dropFirst() {
                var candidate: Int?
                for successor in successorsOf[current] ?? [] where dominator[successor] != nil {
                    candidate = candidate.map { intersect($0, successor) } ?? successor
                }
                if let candidate, dominator[current] != candidate {
                    dominator[current] = candidate
                    changed = true
                }
            }
        }
        postDominator = dominator

        // 後ろ向きの辺（飛び先のアドレスが元以下）の先をループの先頭とみなす。
        var back: [Int: [Int]] = [:]
        for leader in order {
            for case let successor? in successors(blocks[leader]!.term)
            where blocks[successor] != nil && successor <= leader {
                loopHeads.insert(successor)
                back[successor, default: []].append(leader)
            }
        }
        for (head, sources) in back {
            var body: Set<Int> = [head]
            var pending = sources
            while let current = pending.popLast() {
                if !body.insert(current).inserted { continue }
                pending += (predecessorsOf[current] ?? []).filter { !body.contains($0) }
            }
            guard var outside = dominator[head] else {
                throw Failure.unsupportedCode(String(format: "loop %x never exits", head))
            }
            while body.contains(outside) {
                guard let up = dominator[outside], up != outside else {
                    throw Failure.unsupportedCode(String(format: "loop %x never exits", head))
                }
                outside = up
            }
            loopExit[head] = outside
        }
    }

    // MARK: if・switch・loop の入れ子に組み直す

    private func emit(_ start: Int?, stops: Set<Int>, loop: Int? = nil,
                      first: Bool = true) throws -> ([Statement], Int?) {
        var output: [Statement] = []
        var current = start
        var first = first
        while true {
            let address = current ?? end
            if address == retry {
                output.append(.retry)
                return (output, nil)
            }
            if stops.contains(address) { return (output, address) }
            if let loop, address == loop, !first {
                output.append(.continueLoop)
                return (output, nil)
            }
            if loopHeads.contains(address), address != loop {
                guard let exit = loopExit[address], exit != Self.exit else {
                    throw Failure.unsupportedCode(String(format: "loop %x", address))
                }
                let body = try emit(address, stops: stops.union([exit]), loop: address, first: true).0
                output.append(.loop(body))
                current = exit
                first = false
                continue
            }
            first = false
            guard let block = blocks[address] else {
                throw Failure.unsupportedCode(String(format: "no block at %x", address))
            }
            output += block.statements
            var joins: Set<Int> = []
            let join = postDominator[address]
            let inner = join.map { $0 == Self.exit ? stops : stops.union([$0]) } ?? stops
            switch block.term {
            case .goto(let target):
                current = target
                continue
            case .ret:
                return (output, nil)
            case .table:
                throw Failure.unsupportedCode(String(format: "unmerged jump table at %x", address))
            case .branch(let condition, let target, let next):
                let (taken, takenJoin) = try emit(target, stops: inner, loop: loop, first: false)
                let (other, otherJoin) = try emit(next, stops: inner, loop: loop, first: false)
                output.append(.ifElse(condition, taken, other))
                if let takenJoin { joins.insert(takenJoin) }
                if let otherJoin { joins.insert(otherJoin) }
            case .multiway(let selector, let cases, let fallback):
                var groups: [(Int, [Int])] = []
                for (value, target) in cases {
                    if let index = groups.firstIndex(where: { $0.0 == target }) {
                        groups[index].1.append(value)
                    } else {
                        groups.append((target, [value]))
                    }
                }
                var bodies: [Program.SwitchCase] = []
                for (target, values) in groups {
                    let (body, bodyJoin) = try emit(target, stops: inner, loop: loop, first: false)
                    bodies.append(Program.SwitchCase(values: values, body: body))
                    if let bodyJoin { joins.insert(bodyJoin) }
                }
                let (fallbackBody, fallbackJoin) = try emit(fallback, stops: inner, loop: loop, first: false)
                if let fallbackJoin { joins.insert(fallbackJoin) }
                output.append(.switchOn(selector, bodies, fallbackBody))
            }
            if joins.isEmpty { return (output, nil) }
            guard joins.count == 1, let next = joins.first else {
                throw Failure.unsupportedCode(String(format: "unstructured join at %x", address))
            }
            if next == join {
                current = next
                continue
            }
            return (output, next)
        }
    }

    // MARK: 一時変数の除去

    /// 「語を一時変数に取る → 別の変数へ写す」を、一時変数がほかで読まれていなければ 1 文にまとめる。
    private static func simplify(_ bodies: [[Statement]]) -> [[Statement]] {
        var uses: [Int: Int] = [:]
        func walk(_ expression: Expr) {
            switch expression {
            case .local(let offset): uses[offset, default: 0] += 1
            case .indexedLocal(_, let inner), .add(let inner, _), .mul(let inner, _), .len(let inner):
                walk(inner)
            case .pos(let needle, let haystack):
                walk(needle); walk(haystack)
            default: break
            }
        }
        func walk(_ condition: Program.Condition) {
            switch condition {
            case .stringEqual(let left, let right), .stringNotEqual(let left, let right),
                 .compare(_, let left, let right):
                walk(left); walk(right)
            }
        }
        func walk(_ statements: [Statement]) {
            for statement in statements {
                switch statement {
                case .copyRecord(_, let source): uses[source, default: 0] += 1
                case .getWord(_, let expression), .random(_, let expression), .setFlag(let expression),
                     .setRegisterVariable(let expression), .storeParent(_, let expression),
                     .storeLocal(_, let expression):
                    walk(expression)
                case .set(_, let parts), .function(_, _, let parts):
                    parts.forEach(walk)
                case .ifElse(let condition, let taken, let other):
                    walk(condition); walk(taken); walk(other)
                case .switchOn(let selector, let cases, let fallback):
                    walk(selector)
                    cases.forEach { walk($0.body) }
                    walk(fallback)
                case .loop(let body): walk(body)
                case .continueLoop, .retry: break
                }
            }
        }
        bodies.forEach(walk)

        func fix(_ statements: [Statement]) -> [Statement] {
            var output: [Statement] = []
            for statement in statements {
                if case .copyRecord(let target, let source) = statement,
                   uses[source, default: 0] == 1, uses[source + 4, default: 0] == 0, let last = output.last {
                    if case .getWord(source, let kinds) = last {
                        output[output.count - 1] = .getWord(target, kinds)
                        continue
                    }
                    if case .function(.local(source), .getWordNonU, let arguments) = last {
                        output[output.count - 1] = .function(.local(target), .getWordNonU, arguments)
                        continue
                    }
                }
                switch statement {
                case .ifElse(let condition, let taken, let other):
                    output.append(.ifElse(condition, fix(taken), fix(other)))
                case .switchOn(let selector, let cases, let fallback):
                    output.append(.switchOn(
                        selector,
                        cases.map { Program.SwitchCase(values: $0.values, body: fix($0.body)) },
                        fix(fallback)))
                case .loop(let body):
                    output.append(.loop(fix(body)))
                default:
                    output.append(statement)
                }
            }
            return output
        }
        return bodies.map(fix)
    }

    // MARK: 1 文字ずつの変換表

    /// `if 文字 = 'X' … 出力 := 'Y'` の連鎖から対応表を取り出す。
    private static func characterMap(image: NiseHarunaPEImage, profile: Program.Profile,
                                     range: Range<UInt32>) throws -> [[UInt8]: [UInt8]] {
        let lifter = try Lifter(image: image, profile: profile, range: range,
                                sentenceMode: false, stopAtReturn: true)
        var map: [[UInt8]: [UInt8]] = [:]
        var pending: [[UInt8]] = []
        for leader in lifter.leaders {
            let block = lifter.blocks[leader]!
            for statement in block.statements where !pending.isEmpty {
                if case .assign(_, .str(let address, let text)) = statement, address != 0 {
                    for key in pending { map[key] = text }
                    pending = []
                }
            }
            switch block.terminator {
            case .branch(_, .stringCompare(_, .str(_, let text)), _, _):
                pending.append(text)
            case .ret:
                return map
            default:
                break
            }
        }
        return map
    }
}
