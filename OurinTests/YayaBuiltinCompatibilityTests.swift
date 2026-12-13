import Foundation
import Testing

/// yaya_core の文字列・時刻・正規表現の組み込み関数が YAYA 本家と同じ値を返すことを確認する。
/// 実ゴースト（Emily/Phase4.5）の起動トークが空になる・壊れる原因になった挙動の回帰テスト。
struct YayaBuiltinCompatibilityTests {
    @Test
    func arraysExpandIntoUserFunctionsAndKeepReferenceRanges() throws {
        let value = try evaluate("""
        Test {
            _pair = ('a','b')
            _last = 'c'
            _size = Edit('first', IARRAY, &_pair, &_last)
            _size + '|' + ARRAYSIZE(_pair) + ':' + _pair[0] + _pair[1] + ':' + _last
        }
        Edit {
            _argv[1] = 'x'
            _argv[2] = 'y'
            _argv[3] = 'z'
            Count('prefix', _argv)
        }
        Count {
            _argc
        }
        """)
        #expect(value == "5|2:xy:z")
    }

    @Test
    func stringLiteralsKeepBackslashesAndDoubleQuotesToEscape() throws {
        let value = try evaluate(#"""
        Test
        {
        	STRLEN('\\p') + '|' + STRLEN("\\p") + '|' + "1""2" + '|' + '1''2' + '|' + STRLEN('\')
        }
        """#)
        #expect(value == #"3|3|1"2|1'2|1"#)
    }

    @Test
    func gettimeReturnsYayaArrayAndSupportsDirectIndex() throws {
        let value = try evaluate("""
        Test
        {
        	_g = GETTIME
        	ARRAYSIZE(_g) + '|' + (GETTIME[4] * 100 + GETTIME[5] == _g[4] * 100 + _g[5]) + '|' + GETTIME(0)[0]
        }
        """)
        let parts = value.split(separator: "|").map(String.init)
        #expect(parts.count == 3)
        #expect(parts.first == "9")
        // 分の境界をまたいだ場合だけ一致しない。GETTIME(0) は 1970 年（ローカル時刻）。
        #expect(parts.last == "1970" || parts.last == "1969")
    }

    @Test
    func reSplitExposesSeparatorsThroughReGetstr() throws {
        let value = try evaluate(#"""
        Test
        {
        	_a = RE_SPLIT('\u\s[10]\h\s[5]X','\\_*[0-9a-z!?]\[.+?\]')
        	_t = RE_GETSTR
        	ARRAYSIZE(_a) + '/' + ARRAYSIZE(_t) + ':' + _t[0] + _t[1] + '|' + ARRAYSIZE(RE_SPLIT('a,b,c', ',', 2))
        }
        """#)
        #expect(value == #"3/2:\s[10]\s[5]|2"#)
    }

    @Test
    func positionsAndRegexClassesCountCharactersNotBytes() throws {
        let value = try evaluate(#"""
        Test
        {
        	_hit = RE_SEARCH('おすしー！（H5）','[(（](.+?[\|｜].+?|[HＨ][0-9０-９]+)[)）]')
        	_pos = RE_GETPOS[0] + ',' + RE_GETLEN[0]
        	_miss = RE_SEARCH('やったー！\w9','[(（](.+?[\|｜].+?|[HＨ][0-9０-９]+)[)）]')
        	_hit + ':' + _pos + '|' + _miss + '|' + STRSTR('あいう','う',0) + '|' + ARRAYSIZE(RE_SPLIT('1' + CHR(1) + '2','[\x1,]'))
        }
        """#)
        #expect(value == "1:5,4|0|2|2")
    }

    @Test
    func arrayFunctionConcatenatesArrayCandidatesInsteadOfNesting() throws {
        // 本家の例: request : array { "This is a pen." ("A","B","C") 3.14 } → 5 要素。
        let value = try evaluate("""
        Test
        {
        	_a = Candidates
        	_e = Empty
        	ARRAYSIZE(_a) + ':' + _a[1] + _a[2] + '|' + GETTYPE(_a[1]) + '|' + ARRAYSIZE(_e)
        }
        Candidates : array
        {
        	'x'
        	('p','q')
        	IARRAY
        }
        Empty : array
        {
        	if 0 {
        		'a'
        	}
        	else {
        		IARRAY
        	}
        }
        """)
        #expect(value == "3:pq|3|0")
    }

    @Test(arguments: ["|", "::", "・"])
    func variableDelimiterControlsPseudoArrayOperations(separator: String) throws {
        let value = try evaluate("""
        Test {
            Target = '\(separator)桜\(separator)\(separator)鈴\(separator)'
            SETDELIM(Target, '\(separator)' + '')
            _walk = ''
            foreach Target; _piece {
                _walk += '[' + _piece + ']'
            }
            _slice = Target[0, 3, '\(separator)']
            Target[1] = '風'
            Target[5] = '空'
            _copy = Target
            _same = '同\(separator)同'
            SETDELIM(_same, '\(separator)')
            GETDELIM(Target) + ':' + ARRAYSIZE(Target) + ':' + Target[1] + ':' + Target[5] + ':' + _walk + ':' + _slice + ':' + GETDELIM(_copy) + ':' + ANY(_same)
        }
        """)
        #expect(value == "\(separator):6:風:空:[][桜][][鈴][]:\(separator)桜\(separator)\(separator)鈴:,:同")
    }

    @Test
    func strformAcceptsTheSaoriArgumentArrayAndPreservesPercentLiterals() throws {
        let value = try evaluate("""
        Test {
            _args = ('$02d/$s', '7', '星')
            STRFORM(_args) + '|' + STRFORM(('%02d', '4')) + '|' + STRFORM(('x$03d-$02d', '2', '5'))
        }
        """)
        #expect(value == "07/星|%02d|x002-05")
    }

    @Test
    func splitAcceptsAnArgumentArrayWithoutPickingARandomElement() throws {
        let value = try evaluate(#"""
        Test {
            _args = ('A,x\eB,y', '\e')
            _a = SPLIT(_args)
            _b = SPLIT(('a|b||', '|'))
            _c = SPLIT(('桜の鈴', ''))
            _d = SPLIT(('a,b,c', ',', 2))
            ARRAYSIZE(_a) + ':' + _a[0] + '/' + _a[1] + '|' + ARRAYSIZE(_b) + ':' + _b[1] + _b[2] + _b[3] + '|' + ARRAYSIZE(_c) + ':' + _c[0] + '|' + ARRAYSIZE(_d)
        }
        """#)
        #expect(value == "2:A,x/B,y|4:b|1:桜の鈴|0")
    }

    @Test
    func delimiterScopeAndLegacySplitRemainIndependent() throws {
        let value = try evaluate("""
        Test {
            SETDELIM('@')
            _parts = SPLIT('a@b')
            SETDELIM(_value, ':')
            _value = 'a:b'
            _nested = Nested()
            SETDELIM(_value, 7)
            SETDELIM(_value, '')
            SETDELIM(_value[0], '?')
            GETDELIM() + _parts[1] + '|' + _nested + '|' + GETDELIM(_value) + _value[1] + '|[' + GETDELIM(_missing) + '][' + GETDELIM('literal') + ']'
        }
        Nested {
            _value = 'a!b'
            SETDELIM(_value, '!')
            GETDELIM(_value) + _value[1]
        }
        """)
        #expect(value == "@b|!b|:b|[][]")
    }

    @Test
    func restoredOfficialDelimiterIsUsedAndSavedAfterMutation() throws {
        let core = try YayaCoreLineHarness(name: "PersistedDelimiter", dictionary: """
        ProbeRead {
            RESTOREVAR('native.cfg')
            GETDELIM(Segments) + ':' + ARRAYSIZE(Segments) + ':' + Segments[1]
        }
        ProbeWrite {
            Segments = '一・二・三'
            SETDELIM(Segments, '・')
            SAVEVAR('native.cfg')
            GETDELIM(Segments) + ':' + ARRAYSIZE(Segments) + ':' + Segments[1]
        }
        """)
        defer { core.close() }
        let file = core.ghostRoot.appendingPathComponent("native.cfg")
        let initial = "//savefile_charset,UTF-8\nSegments,\"桜::鈴\",\"::\",\n"
        try initial.write(to: file, atomically: true, encoding: .utf8)
        let loaded = try core.load()
        try #require(loaded["ok"] as? Bool == true)
        let original = try core.request(id: "ProbeRead")
        #expect(original["value"] as? String == ":::2:鈴")
        let updated = try core.request(id: "ProbeWrite")
        #expect(updated["value"] as? String == "・:3:二")
        let reopened = try core.request(id: "ProbeRead")
        #expect(reopened["value"] as? String == "・:3:二")
        #expect(try String(contentsOf: file, encoding: .utf8).contains("Segments,\"一・二・三\",\"・\","))
        let backup = core.ghostRoot.appendingPathComponent("native.cfg.ourin-original")
        #expect(try String(contentsOf: backup, encoding: .utf8) == initial)
    }

    private func evaluate(_ dictionary: String) throws -> String {
        let core = try YayaCoreLineHarness(name: "Builtin", dictionary: dictionary)
        defer { core.close() }
        let loaded = try core.load()
        #expect(loaded["ok"] as? Bool == true)
        let response = try core.request(id: "Test")
        return try #require(response["value"] as? String)
    }
}
