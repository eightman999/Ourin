import Foundation
import Testing

/// Bounded generators send complete dictionaries through the production helper's JSON-line IPC.
struct HistoricalYayaPropertyTests {
    private struct Example {
        let body: String
        let expected: String
    }

    private func check(_ examples: [Example], declarations: String = "", prefix: String = "Probe") throws {
        let functions = examples.enumerated().map { i, example in
            "\(prefix)\(i) {\n\(example.body)\n}"
        }
        let core = try YayaCoreLineHarness(name: "Properties", dictionary: ([declarations] + functions).joined(separator: "\n"))
        defer { core.close() }
        let load = try core.load()
        try #require(load["ok"] as? Bool == true)
        for (i, example) in examples.enumerated() {
            let response = try core.request(id: "\(prefix)\(i)")
            try #require(response["ok"] as? Bool == true)
            #expect(response["value"] as? String == example.expected, "YAYA source:\n\(example.body)")
        }
    }

    @Test func arraySearchExpandsTheItemsAfterTheKey() throws {
        try check([
            Example(body: "ASEARCH('b', ('a', 'b', 'b'))", expected: "1"),
            Example(body: "ASEARCH('b', 'a', ('c', 'b'))", expected: "2"),
            Example(body: "ASEARCH(('b', 'a', 'b', 'c'))", expected: "1"),
            Example(body: "ASEARCH('b', IARRAY())", expected: "-1"),
            Example(body: "_hits = ASEARCHEX('b', ('a', 'b'), 'c', 'b')\nARRAYSIZE(_hits) + ':' + _hits[0] + ':' + _hits[1]", expected: "2:1:3"),
            Example(body: "_hits = ASEARCHEX('x', ('a', 'b'))\nARRAYSIZE(_hits)", expected: "0"),
            // Explicit array-first calls used by older Ourin dictionaries.
            Example(body: "ASEARCH(('a', 'b', 'b'), 'b')", expected: "1"),
            Example(body: "ASEARCHEX(('a', 'b', 'b'), 'b', 2)", expected: "2")
        ])
    }

    @Test func byteCountsUseYayaCharsetIdsAndDefaultToShiftJIS() throws {
        let longText = String(repeating: "桜", count: 300)
        try check([
            Example(body: "GETSTRBYTES('A桜ｶﾅ')", expected: "5"),
            Example(body: "GETSTRBYTES('A桜ｶﾅ', 'UTF-8')", expected: "10"),
            Example(body: "GETSTRBYTES('😀A桜', 0)", expected: "4"),
            Example(body: "GETSTRBYTES('桜', CHARSETTEXTTOID('utf_8'))", expected: "3"),
            Example(body: "GETSTRBYTES(('桜', 1))", expected: "3"),
            Example(body: "GETSTRBYTES('桜', 'EUC-JP')", expected: "2"),
            Example(body: "GETSTRBYTES('桜', 6)", expected: "8"),
            Example(body: "GETSTRBYTES('ｶﾅ', 6)", expected: "4"),
            Example(body: "GETSTRBYTES('日ｶﾅ本', 'ISO-2022-JP')", expected: "14"),
            Example(body: "GETSTRBYTES('\(longText)')", expected: "600"),
            Example(body: "GETSTRBYTES('桜', 125)", expected: "0"),
            Example(body: "GETSTRBYTES('桜', 'unsupported')", expected: "0"),
            Example(body: "CHARSETTEXTTOID('windows-31j')", expected: "0"),
            Example(body: "CHARSETTEXTTOID('UTF-8')", expected: "1"),
            Example(body: "CHARSETTEXTTOID('unsupported')", expected: "-1"),
            Example(body: "CHARSETIDTOTEXT(0)", expected: "Shift_JIS"),
            Example(body: "CHARSETIDTOTEXT(1)", expected: "UTF-8"),
            Example(body: "CHARSETIDTOTEXT(65001)", expected: "UTF-8")
        ])
    }

    // Fixes: 0e56812, 555c2cc, 2cf920b (line continuation).
    @Test func literalAndContinuedStringsRoundTrip() throws {
        let atoms = ["a", "'", "\"", "\\", "鈴", "🙂"]
        let values = [""] + atoms + atoms.flatMap { a in atoms.map { a + $0 } }
        let examples = values.flatMap { value in
            ["'", "\""].map { quote in
                let escaped = value.replacingOccurrences(of: quote, with: quote + quote)
                return Example(body: "'L' + /\n    \(quote)\(escaped)\(quote) + /\n    'R'", expected: "L" + value + "R")
            }
        }
        try check(examples)
    }

    @Test func switchKeepsEachBracedCandidateAndItsLoopOutput() throws {
        let cases = ["zero", "one", "hit", "three"].enumerated()
        let examples = cases.flatMap { index, expected in
            [
                ("_i = 0; _i < _count; _i++"),
                ("_i = _count - 1; _i >= 0; _i--")
            ].map { header in
                Example(body: """
                    switch \(index) {
                        'zero'
                        'one'
                        {
                            _count = 4
                            for \(header) {
                                if (_i == 2) {
                                    'hit'
                                    break
                                }
                            }
                        }
                        'three'
                    }
                    """, expected: expected)
            }
        }
        try check(examples)
    }

    @Test func breakPreservesOutputFromBeforeTheExit() throws {
        let headers = [
            "while _i < 2",
            "for _i = 0; _i < 2; _i++",
            "foreach _items; _i"
        ]
        let examples = headers.map { header in
            Example(body: """
                _i = 0
                _items = (0, 1)
                \(header) {
                    'L'
                    --
                    if _i == 0 {
                        'R'
                        break
                    }
                }
                """, expected: "LR")
        }
        try check(examples)
    }

    // Fixes: 555c2cc (positions in Unicode scalars).
    @Test func textAndRegexPositionsUseCharacterOffsets() throws {
        let prefixes = ["", "ab", "桜", "🙂", "a\u{301}"]
        let examples = prefixes.flatMap { first in
            prefixes.map { second in
                let prefix = first + second
                let text = prefix + "目印" + first
                let offset = prefix.unicodeScalars.count
                return Example(body: """
                    _found = RE_SEARCH('\(text)', '目印')
                    STRSTR('\(text)', '目印', 0) + '|' + RE_GETPOS[0] + '|' + RE_GETLEN[0]
                    """, expected: "\(offset)|\(offset)|2")
            }
        }
        try check(examples)
    }

    @Test func strformExpandsEmilyDatesAndPreservesLegacyPercentFormats() throws {
        let dates = [0, 1, 9, 10, 59].map { value in
            let fields = [value, 1, 10, value].map { String($0).count == 1 ? "0\($0)" : String($0) }
            return Example(body: "STRFORM('$04d/$02d/$02d $02d:$02d', 2026, \(value), 1, 10, \(value))",
                           expected: "2026/\(fields[0])/\(fields[1]) \(fields[2]):\(fields[3])")
        }
        let examples = [
            Example(body: "STRFORM('$d|$u|$#x|$I64d', -2147483649, -1, 4294967296, 9223372036854775807)",
                    expected: "-2147483649|18446744073709551615|0x100000000|9223372036854775807"),
            Example(body: "STRFORM('[$+05d|$-5i|$.2f|$.2E]', 7, -3, 1.25, 0.125)",
                    expected: "[+0007|-3   |1.25|1.25E-01]"),
            Example(body: "STRFORM('[$5.2s|$-4S|$c|$C]', '桜🙂鈴', '鈴', 65, 26716)",
                    expected: "[   桜🙂|鈴   |A|桜]"),
            Example(body: "STRFORM('A$$d|$n|$p|$q|$d|$02d %x', 1, 2, 3, 4, 5, 6)",
                    expected: "A2|||q|6|$02d %x"),
            Example(body: "STRFORM('a$$b$04d%')", expected: "a$$b$04d%"),
            Example(body: "STRFORM('$02d/%04d/$d', 5, 7, 3)", expected: "05/%04d/7"),
            Example(body: "STRFORM('$2147483647d/$d', 12, 3)",
                    expected: String(repeating: " ", count: 1023) + "/3"),
            Example(body: "STRFORM('date %04d %-4s %%', 12, 'ab')", expected: "date 0012 ab   %"),
            Example(body: "SPRINTF('USD $%04d %.1f%%', 12, 3.25)", expected: "USD $0012 3.2%"),
        ]
        try check(dates + examples)
    }

    @Test func unaryNegationKeepsIntegerPrecision() throws {
        let values: [Int64] = [0, 1, 2_147_483_647, 2_147_483_648, 2_147_483_649, 4_294_967_296, .max]
        let examples = values.flatMap { value in
            [Example(body: "'' + (-\(value))", expected: String(-value)),
             Example(body: "'' + (-(-\(value)))", expected: String(value))]
        }
        try check(examples + [
            Example(body: "'' + (-(0 - 9223372036854775807 - 1))", expected: String(Int64.min)),
        ])
    }

    // Fixes: 4a695cf, 691fd98.
    @Test func nestedReferencesWriteBackOnlyToTheirTargets() throws {
        let cells = ["a", "b", "c", "d", "e", "f"]
        let examples = cells.indices.flatMap { first in
            cells.indices.map { second in
                func address(_ i: Int) -> String { "_m[\(i / 3)][\(i % 3)]" }
                var expected = cells
                expected.swapAt(first, second)
                expected[first] += "!"
                return Example(body: """
                    _a = { 'a' -- 'b' -- 'c' }
                    _b = { 'd' -- 'e' -- 'f' }
                    _m = { _a -- _b }
                    E.Swap(&\(address(first)), &\(address(second)))
                    Suffix(&\(address(first)))
                    \(cells.indices.map(address).joined(separator: " + "))
                    """, expected: expected.joined())
            }
        }
        try check(examples, declarations: "Suffix {\n_argv[0] = _argv[0] + '!'\n}")
    }

    // Fixes: 9c0ebe5.
    @Test func arrayCandidatesFlattenInOrder() throws {
        var declarations: [String] = []
        var examples: [Example] = []
        for length in 2...5 {
            let elements = (0..<length).map { "'v\($0)'" }.joined(separator: ", ")
            for emptyFirst in [false, true] {
                let name = "Choices\(examples.count)"
                let candidates = ["'head'", "(\(elements))", "'tail'"]
                let body = emptyFirst ? ["IARRAY"] + candidates : candidates + ["IARRAY"]
                declarations.append("\(name) : array {\n\(body.joined(separator: "\n"))\n}")
                let items = (0..<(length + 2)).map { "_result[\($0)]" }.joined(separator: " + ")
                let expected = "head" + (0..<length).map { "v\($0)" }.joined() + "tail"
                examples.append(Example(body: "_result = \(name)\nARRAYSIZE(_result) + ':' + \(items)",
                                        expected: "\(length + 2):\(expected)"))
            }
        }
        try check(examples, declarations: declarations.joined(separator: "\n"))
    }

    // Fixes: 017bb49, 9739fc6.
    @Test func saoriValueHeadersAreDenseAndNumericallyOrdered() throws {
        let core = try YayaCoreLineHarness(name: "SparseProperties", dictionary: """
        Probe {
            _result = REQUESTLIB('demo', 'ignored')
            _values = valueex()
            _out = _result
            for _i = 0; _i < ARRAYSIZE(_values); _i++ {
                _out += '|' + _values[_i]
            }
            _out
        }
        """)
        defer { core.close() }
        let load = try core.load()
        try #require(load["ok"] as? Bool == true)
        let indices = [0, 1, 2, 10, 21]
        for mask in 0..<(1 << indices.count) {
            let present = indices.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element }
            for reverse in [false, true] {
                let result = reverse ? "rEsUlT:\tR" : "Result: R"
                let key = reverse ? "vAlUe" : "Value"
                let order = reverse ? Array(present.reversed()) : present
                let headers = order.map { "\(key)\($0): v\($0)" }
                let lines = ["SAORI/1.0 200 OK", result] + headers + ["", ""]
                let call = try core.request(id: "Probe")
                try #require(call["host_op"] as? String == "plugin")
                let reply = try core.reply(lines.joined(separator: "\r\n"))
                let expected = (["R"] + present.map { "v\($0)" }).joined(separator: "|")
                #expect(reply["value"] as? String == expected, "headers=\(lines)")
            }
        }
    }

    // Fixes: cd6c767 (typed direct result), addbfcb (numeric string).
    @Test func numericEventControlsAreSilentAndPrefixedTalkIsPreserved() throws {
        var events: [Example] = []
        var resources: [Example] = []
        for value in -9...9 {
            let numeric = String(value)
            events.append(Example(body: numeric, expected: ""))
            events.append(Example(body: "'\(numeric)'", expected: ""))
            events.append(Example(body: "'talk:\(numeric)'", expected: "talk:\(numeric)"))
            resources.append(Example(body: "'\(numeric)'", expected: numeric))
        }
        try check(events, prefix: "OnProbe")
        try check(resources)
    }

    // Fixes: b1fdd92 (delimited string indexing), f97aeeb (parsed references), addbfcb (framework result).
    @Test func frameworkDispatchUsesParsedReferencesAndFiltersNumericTalk() throws {
        let wrapper = """
            request {
                _crlf = CHR(13) + CHR(10)
                _raw = _argv[0]
                _afterID = _raw[1,'ID: ']
                _event = _afterID[0,_crlf]
                reference = ('桜','鈴','🙂')
                _talk = EVAL(_event)
                'SHIORI/3.0 200 OK' + _crlf + 'Value: ' + _talk + _crlf + _crlf
            }
            """
        var examples: [Example] = []
        for (index, word) in ["桜", "鈴", "🙂"].enumerated() {
            for number in [-2, 0, 7, 19] {
                examples.append(Example(body: "'\(number)'", expected: ""))
                examples.append(Example(body: "'\(number)' + reference[\(index)]", expected: "\(number)\(word)"))
            }
        }
        try check(examples, declarations: wrapper, prefix: "OnProbe")
    }

    // Fixes: dd2d454 (side-effect statements), 002f5ff (postfix decrement).
    @Test func stateChangesDoNotBecomeArrayOutput() throws {
        var declarations: [String] = []
        var examples: [Example] = []
        for start in -2...2 {
            for steps in 1...4 {
                let name = "Statements\(examples.count)"
                let operations = Array(repeating: "_x--\nSRAND(1)", count: steps).joined(separator: "\n")
                declarations.append("\(name) : array {\n_x = \(start)\n\(operations)\n'v' + _x\n}")
                examples.append(Example(body: "_a = \(name)\nARRAYSIZE(_a) + ':' + _a[0]", expected: "1:v\(start - steps)"))
            }
        }
        try check(examples, declarations: declarations.joined(separator: "\n"))
    }
}
