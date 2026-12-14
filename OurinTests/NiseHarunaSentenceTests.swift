// OurinTests/NiseHarunaSentenceTests.swift
import CryptoKit
import Foundation
import Testing
@testable import Ourin

/// 偽春菜 `shiori.dll` の文型の取り出しとランダムトーク文生成。
/// 仕様: docs/NISEHARUNA_COMPAT_SPEC_ja-jp.md §3.3
struct NiseHarunaSentenceTests {
    private typealias Program = NiseHarunaSentenceProgram
    private typealias Generator = NiseHarunaSentenceGenerator

    // MARK: - 補助

    /// 決めた値を順に返す乱数源。尽きたら 0。
    private struct ScriptedRandom: NiseHarunaRandomSource {
        var values: [Double] = []
        var seeds: [UInt32] = []
        private var position = 0

        init(_ values: [Double] = []) {
            self.values = values
        }

        mutating func nextUnit() -> Double {
            defer { position += 1 }
            return position < values.count ? values[position] : 0
        }

        mutating func reseed(_ seed: UInt32) {
            seeds.append(seed)
        }
    }

    /// コード 1 区画だけの最小の PE。区画は `base + 0x1000` に置く。
    private func makeImage(_ code: [UInt8], base: UInt32 = 0x40_0000) -> Data {
        var bytes = [UInt8](repeating: 0, count: 0x200)
        func put32(_ offset: Int, _ value: UInt32) {
            for shift in 0..<4 { bytes[offset + shift] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(shift))) }
        }
        bytes[0] = 0x4D; bytes[1] = 0x5A
        put32(0x3C, 0x40)
        put32(0x40, 0x0000_4550)
        bytes[0x46] = 1                 // 区画数
        bytes[0x54] = 0xE0              // オプションヘッダーの大きさ
        bytes[0x58] = 0x0B; bytes[0x59] = 0x01
        put32(0x58 + 28, base)
        let section = 0x58 + 0xE0
        put32(section + 8, UInt32(code.count))
        put32(section + 12, 0x1000)
        put32(section + 16, UInt32(code.count))
        put32(section + 20, 0x200)
        return Data(bytes + code)
    }

    private func sj(_ text: String) -> [UInt8] {
        Generator.encode(text)
    }

    /// 17 行で 1 語の連想辞書を作る。`links` は 2 行目（連想先）。
    private func dictionary(_ records: [(name: String, tag: String, links: String)]) -> [[UInt8]] {
        records.flatMap { record -> [[UInt8]] in
            var lines = [[UInt8]](repeating: [], count: 17)
            lines[0] = [0x23] + sj(record.name)
            lines[1] = sj(record.tag)
            lines[2] = sj(record.links)
            for index in [3, 4, 6] { lines[index] = sj("-") }
            return lines
        }
    }

    /// 文型 0 だけを持ち、必ずそれが選ばれるプログラム。
    private func program(
        _ body: [Program.Statement], phrases: [UInt32: String],
        version: Program.Version = .phase35, retry: Set<Int> = [], tail: [Program.Statement] = [],
        responsePhrases: [[UInt8]] = []
    ) -> Program {
        Program(
            version: version,
            phrases: phrases.mapValues(sj),
            templates: [0: body],
            retry: retry,
            tail: tail,
            dispatch: .init(tens0: 1, tens1: 1, base1: 0, ones: 1, max: 0),
            helperPhrases: [[UInt8]](repeating: [], count: 29),
            gurongi: [:],
            katakanaToHiragana: [:],
            responsePhrases: responsePhrases
        )
    }

    private var sampleDictionary: [[UInt8]] {
        dictionary([
            (name: "猫", tag: "\\ms", links: "走る"),
            (name: "走る", tag: "\\dw", links: "-"),
            (name: "末尾", tag: "\\ms", links: "-"),
        ])
    }

    // MARK: - DLL の読み取り

    @Test func decoderReadsDelphiInstructionForms() throws {
        let code: [UInt8] = [
            0x8B, 0x45, 0x08,                           // mov eax, [ebp+8]
            0xE8, 0xF8, 0xFF, 0xFF, 0xFF,               // call 0x401000
            0xFF, 0x24, 0x85, 0xC2, 0x2B, 0x41, 0x00,   // jmp [4*eax+0x412bc2]
            0x83, 0xE8, 0x01,                           // sub eax, 1
            0x74, 0x28,                                 // je +0x28
            0xFF, 0x74, 0xC5, 0xA4,                     // push [ebp+8*eax-0x5c]
            0x64, 0xFF, 0x30,                           // push fs:[eax]
            0x0F, 0x0B,                                 // 未対応
        ]
        let image = try #require(NiseHarunaPEImage(data: makeImage(code)))
        var address: UInt32 = 0x40_1000
        func next() -> NiseHarunaX86Instruction {
            let instruction = NiseHarunaX86Decoder.decode(image, at: address)
            address += UInt32(instruction.length)
            return instruction
        }

        let mov = next()
        #expect(mov.mnemonic == "mov")
        #expect(mov.operands == [.register("eax"), .memory(.init(base: "ebp", displacement: 8))])
        let call = next()
        #expect(call.mnemonic == "call")
        #expect(call.directTarget == 0x40_1000)
        let jump = next()
        #expect(jump.mnemonic == "jmp")
        #expect(jump.operands == [.memory(.init(index: "eax", scale: 4, displacement: 0x41_2BC2))])
        let sub = next()
        #expect(sub.mnemonic == "sub")
        #expect(sub.operands == [.register("eax"), .immediate(1)])
        let branch = next()
        #expect(branch.mnemonic == "je")
        #expect(branch.directTarget == Int(address) + 0x28)
        let push = next()
        #expect(push.operands == [.memory(.init(base: "ebp", index: "eax", scale: 8, displacement: -0x5C))])
        let exception = next()
        #expect(exception.mnemonic == "push")
        #expect(exception.usesFS)
        #expect(next().mnemonic == "unk")
    }

    @Test func imageReadsDelphiStringConstants() throws {
        let code: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 2, 0, 0, 0, 0x61, 0x62, 0, 0x90]
        let image = try #require(NiseHarunaPEImage(data: makeImage(code)))
        #expect(image.longString(at: 0x40_1008) == [0x61, 0x62])
        #expect(image.longString(at: 0x40_1009) == nil)
        #expect(image.u32(at: 0x40_1004) == 2)
        #expect(image.offset(of: 0x40_2000) == nil)
        #expect(NiseHarunaPEImage(data: Data([1, 2, 3])) == nil)
    }

    @Test func unknownShioriIsRejectedByDigest() {
        let data = makeImage([0x90])
        #expect(throws: Program.ExtractionError.unknownVersion(sha256: Program.sha256(data))) {
            _ = try Program(shioriDLL: data)
        }
    }

    // MARK: - 乱数と行分割

    /// 期待値は 1998 年版 mt19937.c（69069 で種を展開、4294967295.0 で割る）の値。
    @Test func mersenneTwisterMatchesTheOldReference() {
        var seeded = NiseHarunaMersenneTwister(seed: 1)
        #expect(seeded.nextUnit() == 0.883865864687568)
        #expect(seeded.nextUnit() == 0.973821102402597)
        #expect(seeded.nextUnit() == 0.507582586144)
        var unseeded = NiseHarunaMersenneTwister()
        #expect(unseeded.nextUnit() == 0.8173300600185361)
        seeded.reseed(1)
        #expect(seeded.nextUnit() == 0.883865864687568)
    }

    @Test func linesDropSignatureAndTrailingNewline() {
        let data = Data("[SAKURA]\r\na\r\n\r\nb\n".utf8)
        #expect(Generator.lines(data) == [[0x61], [], [0x62]])
        #expect(Generator.lines(Data()).isEmpty)
        #expect(Generator.lines(Data("a\rb".utf8)) == [[0x61], [0x62]])
    }

    // MARK: - 文生成

    @Test func sentenceUsesAssociationChainAndEscapesSpaces() throws {
        let body: [Program.Statement] = [
            .getWord(-8, .phrase(1)),
            .getWord(-16, .phrase(2)),
            .function(.local(-24), .past, [.local(-16)]),
            .set(.sentence, [.sentence, .local(-8), .phrase(3), .local(-24)]),
        ]
        let phrases: [UInt32: String] = [1: "\\ms", 2: "\\dw", 3: "が "]

        // phase 35 は「走る」を一段活用と同じに扱う（元実装の粗さ）。
        var early = Generator(program: program(body, phrases: phrases), dictionary: sampleDictionary,
                              ais: [], random: ScriptedRandom(), tick: nil)
        #expect(try early.generateString() == "\\s0猫が\\ 走た\\e")
        #expect(early.lastTemplate == 0)

        // phase 37.52 は「走る」を促音便にする。
        var later = Generator(program: program(body, phrases: phrases, version: .phase3752),
                              dictionary: sampleDictionary, ais: [], random: ScriptedRandom(), tick: nil)
        #expect(try later.generateString() == "\\s0猫が\\ 走った\\e")
    }

    @Test func givenWordStartsTheChainAndUnknownWordIsANoun() throws {
        let body: [Program.Statement] = [
            .getWord(-8, .phrase(1)),
            .set(.sentence, [.sentence, .local(-8)]),
        ]
        var generator = Generator(program: program(body, phrases: [1: "\\mz"]), dictionary: sampleDictionary,
                                  ais: [], random: ScriptedRandom(), tick: nil)
        // 辞書にない語は品詞 \mz として連想列に入る。
        #expect(try generator.generateString(from: "未知語") == "\\s0未知語\\e")
    }

    @Test func tickReseedsAfterChoosingTheStartWord() throws {
        let body: [Program.Statement] = [.set(.sentence, [.sentence, .phrase(1)])]
        var generator = Generator(program: program(body, phrases: [1: "x"]), dictionary: sampleDictionary,
                                  ais: [], random: ScriptedRandom(), tick: { 42 })
        _ = try generator.generate()
        #expect((generator.random as? ScriptedRandom)?.seeds == [42])
    }

    @Test func controlFlowAndTailRun() throws {
        // 乱数は起点語 1 個、連想 3 個、文型番号 3 個の順に使われ、8 個目が文型内の RandInt(3)。
        let body: [Program.Statement] = [
            .random(0x10, .int(3)),
            .switchOn(.random(0x10), [.init(values: [0, 1], body: [.set(.sentence, [.sentence, .phrase(1)])])],
                      [.set(.sentence, [.sentence, .phrase(2)])]),
            .ifElse(.compare(.greater, .len(.sentence), .int(4)), [.setFlag(.int(0))], []),
        ]
        let tail: [Program.Statement] = [
            .ifElse(.compare(.notEqual, .flag, .int(0)), [.set(.sentence, [.sentence, .phrase(3)])], []),
        ]
        let phrases: [UInt32: String] = [1: "a", 2: "bc", 3: "!"]
        func run(_ pick: Double) throws -> String {
            var generator = Generator(
                program: program(body, phrases: phrases, tail: tail), dictionary: sampleDictionary,
                ais: [], random: ScriptedRandom([0, 0, 0, 0, 0, 0, 0, pick]), tick: nil)
            return try generator.generateString()
        }
        // RandInt(3) = Round(r * 2)。0.25 は偶数丸めで 0（Round(0.5) = 0）。
        #expect(try run(0.25) == "\\s0a!\\e")
        #expect(try run(1.0) == "\\s0bc\\e")
    }

    @Test func unavailableTemplateAndTinyDictionaryThrow() {
        var missing = Generator(program: program([.retry], phrases: [:], retry: [0]),
                                dictionary: sampleDictionary, ais: [], random: ScriptedRandom(), tick: nil)
        #expect(throws: Generator.GenerationError.templateUnavailable(0)) {
            _ = try missing.generate(template: 0)
        }
        var tiny = Generator(program: program([], phrases: [:]), dictionary: dictionary([("猫", "\\ms", "-")]),
                             ais: [], random: ScriptedRandom(), tick: nil)
        #expect(throws: Generator.GenerationError.dictionaryTooSmall) {
            _ = try tiny.generate()
        }
        var noVerb = Generator(program: program([.getWord(-8, .phrase(1))], phrases: [1: "\\zz"]),
                               dictionary: sampleDictionary, ais: [], random: ScriptedRandom(), tick: nil)
        #expect(throws: Generator.GenerationError.noMatchingWord) {
            _ = try noVerb.generate()
        }
    }

    @Test(arguments: [
        (NiseHarunaSentenceProgram.Function.negative, "食べる", "食べない"),
        (.negative, "買う", "買わない"),
        (.negative, "話す", "話さない"),
        (.negative, "勉強", "勉強しない"),
        (.negative, "欲しがる", "欲しがらない"),
        (.volitional, "見える", "見えよう"),
        (.volitional, "買う", "買おう"),
        (.teIru, "買う", "買ってる"),
        (.teForm, "買う", "買って"),
        (.passive, "話す", "話される"),
        (.passiveTe, "話す", "話されて"),
        (.masuStem, "話す", "話し"),
        (.fixVerbEnd, "勉強", "勉強する"),
        (.fixVerbEnd, "歩く", "歩く"),
        (.adjAdv, "赤い", "赤く"),
        (.adjAdv, "静か", "静かに"),
        (.adjStem, "赤い", "赤"),
    ])
    func conjugation(_ sample: (NiseHarunaSentenceProgram.Function, String, String)) throws {
        let (function, word, expected) = sample
        let body: [Program.Statement] = [.function(.sentence, function, [.phrase(1)])]
        var generator = Generator(program: program(body, phrases: [1: word]), dictionary: sampleDictionary,
                                  ais: [], random: ScriptedRandom(), tick: nil)
        #expect(try generator.generateString() == expected + "\\e")
    }

    // MARK: - 文生成以外の関数

    /// 応答の定型句の代わりに、役割の名前をそのまま入れた表（中身は試験用の作り物）。
    private var placeholderPhrases: [[UInt8]] {
        Program.ResponsePhrase.allCases.map { Array("<\($0)>".utf8) }
    }

    private func responder(quirks: Bool = true, random: [Double] = []) -> Generator {
        var generator = Generator(
            program: program([], phrases: [:], version: .phase3752, responsePhrases: placeholderPhrases),
            dictionary: sampleDictionary, ais: [], random: ScriptedRandom(random), tick: nil)
        generator.endings = NiseHarunaSentenceEndings(lines: [
            "#doui", "よね", "", "#denbun", "らしい", "", "#jikokanketsu", "と思う", "",
            "#gimon", "かな", "", "#meirei", "しろ", "",
        ].map(sj))
        generator.reproducesResponseQuirks = quirks
        return generator
    }

    @Test func endingsAreReadUntilTheFirstBlankLine() {
        let endings = NiseHarunaSentenceEndings(lines: ["#doui", "a", "b", "", "c", "#meirei", "d"].map(sj))
        #expect(endings.agreement == [sj("a"), sj("b")])
        #expect(endings.command == [sj("d")])
        #expect(endings.question.isEmpty)
    }

    @Test func aiStateCountsDifferByVersion() {
        // 連想先は「走る」1 要素だけ。phase 35 は 1 と数え、phase 37.52 は区切りがないので 0。
        let lines = dictionary([("猫", "\\ms", "走る"), ("走る", "\\dw", ""), ("赤い", "\\k", "a,b"), ("末尾", "x", "")])
            .map { $0 == sj("-") ? [] : $0 }
        let early = Generator(program: program([], phrases: [:]), dictionary: lines, ais: [],
                              random: ScriptedRandom(), tick: nil)
        #expect(early.aiState() == "3,1,1,1,1,3")
        let later = Generator(program: program([], phrases: [:], version: .phase3752), dictionary: lines, ais: [],
                              random: ScriptedRandom(), tick: nil)
        #expect(later.aiState() == "3,1,1,1,1,2")
    }

    @Test func wordAndPhraseAreDrawnFromTheDictionary() throws {
        let lines = dictionary([("白 猫", "\\ms", "-"), ("勉強", "\\dn", "-"), ("書く", "\\dw", "-"), ("末尾", "x", "-")])
        // RandInt(3) = Round(r * 2)。0 → 1 語目、0.5 → 2 語目、1 → 3 語目。
        var generator = Generator(program: program([], phrases: [:]), dictionary: lines, ais: [],
                                  random: ScriptedRandom([0.5, 0, 0, 0, 0.5, 0, 1.0, 0, 1.0, 0]), tick: nil)
        // 品詞の合わない語は引き直す。空白は `\ ` になる。
        #expect(Generator.decode(try generator.word(kinds: sj("\\ms"))) == "白\\ 猫")
        // RandInt(2) = 0 は「に」＋自動詞。語尾が動詞らしくなければ「する」を足す。
        #expect(Generator.decode(try generator.dms()) == "白\\ 猫に勉強する白\\ 猫")
        // RandInt(2) = 1 は「を」＋他動詞。
        #expect(Generator.decode(try generator.dms()) == "白\\ 猫を書く白\\ 猫")
    }

    @Test func matchWordFormatsDifferByVersion() {
        let early = Generator(program: program([], phrases: [:]), dictionary: sampleDictionary, ais: [],
                              random: ScriptedRandom(), tick: nil)
        #expect(Generator.decode(early.matchWord(sj("猫が走る"))) == "猫,走る")
        #expect(early.matchWord(sj("犬")).isEmpty)
        let later = responder()
        #expect(later.matchWord(sj("猫が走る")) == sj("猫") + [1] + sj("\\ms") + [13, 10] + sj("走る") + [1] + sj("\\dw") + [13, 10])
    }

    @Test func classifyStripsMarksAndMatchesEndings() {
        let generator = responder()
        #expect(generator.classify(sj("いいよね")).kind == .agreement)
        #expect(generator.classify(sj("来るらしい。")).kind == .hearsay)
        // ？が付くと伝聞・自己完結を飛ばし、疑問の語尾がなくても疑問になる。
        let asked = generator.classify(sj("来るらしい？"))
        #expect(asked.kind == .question)
        #expect(asked.marks == .question)
        #expect(generator.classify(sj("いいと思う（笑）")).marks == .laugh)
        #expect(generator.classify(sj("いいと思う（笑）")).kind == .selfContained)
        #expect(generator.classify(sj("どうかな…")).kind == .question)
        #expect(generator.classify(sj("早くしろ！")).kind == .command)
        #expect(generator.classify(sj("早くしろ！")).marks == .exclamation)
        #expect(generator.classify(sj("ふーん")).kind == .other)
        // 半角の ! は、残りがその 1 文字だけのときしか拾われない（元実装のまま）。
        #expect(generator.classify(sj("!")).marks == .exclamation)
        #expect(generator.classify(sj("しろ!")).marks == [])
    }

    @Test func responseFollowsSentenceKind() throws {
        var generator = responder()
        #expect(Generator.decode(try generator.response(to: sj("来るらしい"))) == "<rUseless>\\e")
        #expect(Generator.decode(try generator.response(to: sj("しろ"))) == "<rYada>\\e")
        #expect(Generator.decode(try generator.impression(of: sj("来るらしい"))) == "<rUseless>\\e")
        // 疑問で、末尾に鍵の語がある場合は決まった応答。
        #expect(Generator.decode(try generator.response(to: sj("<kDoko>かな"))) == "<aDoko>\\e")
        // 同意は 6 択。乱数は起点語 1 個、連想 3 個のあと。3 番目は定型句だけ。
        var agreement = responder(random: [0, 0, 0, 0, 0.6])
        #expect(Generator.decode(try agreement.response(to: sj("よね"))) == "<rSoukana>\\e")
    }

    @Test func responseQuirkKeepsTheMatchListUnlessDisabled() throws {
        // 命令で「ください」に当たる語があると、応答の先頭に一致語一覧が残る。
        let sentence = sj("猫<kKudasai>しろ")
        var original = responder()
        #expect(try original.response(to: sentence) == sj("猫") + [1] + sj("\\ms") + [13, 10] + sj("<rWakatta>\\e"))
        var cleaned = responder(quirks: false)
        #expect(try cleaned.response(to: sentence) == sj("<rWakatta>\\e"))
        // 感想のほうは、元実装でも入れ物を空にしてから使う。
        #expect(try original.impression(of: sentence) == sj("<rWakatta>\\e"))
    }

    @Test func responseIsUnavailableInPhase35() {
        var generator = Generator(program: program([], phrases: [:]), dictionary: sampleDictionary, ais: [],
                                  random: ScriptedRandom(), tick: nil)
        #expect(throws: Generator.GenerationError.responseUnavailable) {
            _ = try generator.response(to: [])
        }
    }

    // MARK: - 実配布物（任意）

    /// 語・短い句・応答・感想を順に引いたもののダイジェスト。入力文は試験用の作り物。
    private func functionDigest(_ generator: inout Generator) throws -> String {
        var hash = SHA256()
        func add(_ bytes: [UInt8]) { hash.update(data: Data(bytes + [0x0A])) }
        for _ in 0..<200 { add(try generator.word(kinds: Array("\\ms,\\mz".utf8))) }
        for _ in 0..<200 { add(try generator.dms()) }
        if generator.program.version == .phase3752 {
            for text in ["そうだよね", "らしいよ", "今日は眠い", "どこにいるの？", "やってください", "やめろ",
                         "ごめんなさい", "あはは（笑）", "そうかな", "いいと思う！", ""] {
                for _ in 0..<20 { add(try generator.response(to: sj(text))) }
                for _ in 0..<20 { add(try generator.impression(of: sj(text))) }
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func digest(_ generator: inout Generator, count: Int) throws -> String {
        var hash = SHA256()
        for _ in 0..<count {
            hash.update(data: Data(try generator.generate() + [0x0A]))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// phase 35 の展開済みフォルダで、文型の取り出しと生成結果を確かめる。
    /// 期待するダイジェストは、解析時の参照実装（Python）で独立に計算した値。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P35_DIR"] != nil,
                   "Set TEST_RUNNER_OURIN_NISEHARUNA_P35_DIR to the extracted phase 35 distribution"))
    func realPhase35Sentences() throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P35_DIR"]))
        let dist = try #require(NiseHarunaDistribution(root: root))
        var generator = try dist.sentenceGenerator(random: NiseHarunaMersenneTwister(seed: 1))
        generator.hour = { 12 }
        generator.tick = nil

        let program = generator.program
        #expect(program.version == .phase35)
        #expect(program.templates.count == 199)
        #expect(program.phrases.count == 1064)
        #expect(program.retry == [36, 38, 68, 75, 76, 77, 78, 79, 80, 81, 82, 84, 85, 102, 129, 131, 138])
        #expect(Set(program.templates.keys).union(program.retry) == Set(0...215))
        #expect(program.gurongi.count == 80)
        #expect(program.katakanaToHiragana.count == 80)

        #expect(try digest(&generator, count: 2000)
            == "9e2414332f50afc6fba24a863044b32db7fd186f992ce58b77583875cfbf7a47")

        var functions = try dist.sentenceGenerator(random: NiseHarunaMersenneTwister(seed: 1))
        functions.tick = nil
        #expect(functions.aiState() == "920,532,92,246,51,1039")
        #expect(try functionDigest(&functions)
            == "d96470312d951108ab7391f841953cc1c21a6cbf1941fb43b2bdbd140949ef2b")
    }

    /// phase 37.52 は差分配布なので、phase 35 に差分を上書きしたフォルダを渡す。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P3752_DIR"] != nil,
                   "Set TEST_RUNNER_OURIN_NISEHARUNA_P3752_DIR to phase 35 overlaid with the 37.52 update"))
    func realPhase3752Sentences() throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["OURIN_NISEHARUNA_P3752_DIR"]))
        let dist = try #require(NiseHarunaDistribution(root: root))
        var generator = try dist.sentenceGenerator(random: NiseHarunaMersenneTwister(seed: 1))
        generator.hour = { 12 }
        generator.tick = nil

        let program = generator.program
        #expect(program.version == .phase3752)
        #expect(program.templates.count == 210)
        #expect(program.phrases.count == 1153)
        #expect(program.retry == [36, 38, 68, 75, 76, 77, 78, 79, 80, 81, 82, 84, 85, 102, 129, 131, 138, 209])
        #expect(Set(program.templates.keys).union(program.retry) == Set(0...227))

        #expect(try digest(&generator, count: 2000)
            == "75a1766178cb9d90c0bba689b468b78f44ae27d739e8497cd87eed11bf06e54b")

        var functions = try dist.sentenceGenerator(random: NiseHarunaMersenneTwister(seed: 1))
        functions.tick = nil
        #expect(functions.program.responsePhrases.count == NiseHarunaSentenceProgram.ResponsePhrase.allCases.count)
        #expect(functions.aiState() == "973,542,105,274,53,857")
        // 試験用の入力文 11 個の種別（同意 0、伝聞 1、自己完結 2、疑問 3、命令 4、該当なし 5）。
        let kinds = ["そうだよね", "らしいよ", "今日は眠い", "どこにいるの？", "やってください", "やめろ",
                     "ごめんなさい", "あはは（笑）", "そうかな", "いいと思う！", ""].map { functions.classify(sj($0)).kind.rawValue }
        #expect(kinds == [0, 5, 2, 3, 2, 5, 2, 5, 3, 5, 5])
        #expect(try functionDigest(&functions)
            == "f7e3fbabfae23b4aaf0e98733c7c3d1fca76ff3cb899be7d02964605764fa3c8")
    }
}
