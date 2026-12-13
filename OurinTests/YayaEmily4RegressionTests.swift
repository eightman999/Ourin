import Testing
@testable import Ourin
import Foundation

/// 実在の Emily4 ゴースト辞書一式を yaya_core にロードし、実際の SHIORI イベントを発火して
/// 応答文字列を検証する回帰テスト。
///
/// `docs/AUDITS_TODO.md` の「実在YAYAゴーストの回帰テストセット不足」に対応する。
/// これまでのテスト（`ShioriLoaderTests.swift`）は自作の最小限 `.dic` スニペットのみを検証しており、
/// Emily4 本体（`emily4/ghost/master/*.dic`）を実際にロードして発話結果を確認するテストは無かった。
///
/// yaya_core 実行ファイルが見つからない環境ではスキップする（既存の yaya_core 統合テストと同じ方針）。
// Emily4 は実在の33辞書を yaya_core 子プロセスへロードするため、同一テストプロセス内で
// 複数ケースを並列起動すると全ケースがCPU/ディスク競合でロード待ちを使い切る。
// 本番コードの並列性を制限せず、重い外部プロセス fixture だけを直列化する。
@Suite(.serialized)
struct YayaEmily4RegressionTests {
    // MARK: - Locate fixtures

    private static func repoRoot() -> URL? {
        var dir = URL(fileURLWithPath: #file).deletingLastPathComponent() // OurinTests/
        for _ in 0..<4 {
            dir = dir.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("yaya_core/CMakeLists.txt").path) {
                return dir
            }
        }
        return nil
    }

    /// `OURIN_EMILY4_DIR` が指す Emily4 の `ghost/master`。指定が無い、または無い場合は nil。
    private static func emily4MasterSource() -> URL? {
        guard let dir = ProcessInfo.processInfo.environment["OURIN_EMILY4_DIR"], !dir.isEmpty else { return nil }
        let source = URL(fileURLWithPath: dir).appendingPathComponent("ghost/master")
        return FileManager.default.fileExists(atPath: source.path) ? source : nil
    }

    // スキップは本体の `return` ではなく `.enabled(if:)` trait で表す。本体で `return` すると
    // Swift Testing は成功として数え、実行されなかったことが結果に残らない（未検証が合格に見える）。
    private static var yayaCoreAvailable: Bool { locateYayaCore() != nil }
    private static var emily4Available: Bool { emily4MasterSource() != nil }

    private static func locateYayaCore() -> URL? {
        if let url = Bundle.main.url(forAuxiliaryExecutable: "yaya_core") { return url }
        guard let root = repoRoot() else { return nil }
        let candidate = root.appendingPathComponent("yaya_core/build/yaya_core")
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }

    /// Emily4 の `ghost/master` を一時ディレクトリへコピーしたものを返す。
    /// テスト専用の追加辞書（SRAND シード検証用ラッパー等）を、git 管理下の実データを汚さずに
    /// 追加投入できるようにするため。
    /// Emily4 は同梱しないため、`OURIN_EMILY4_DIR`（Emily4 ゴーストのルート）を指定した場合だけ実行する。
    /// xcodebuild では `TEST_RUNNER_OURIN_EMILY4_DIR` で渡す（`verify.sh --full` は `emily4/` があれば自動で渡す）。
    private static func copyEmily4Master() throws -> URL? {
        guard let source = emily4MasterSource() else { return nil }
        let dest = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }

    /// Emily4 の `yaya.txt` を実際の本番パーサー（`collectDicEntries`）で解決し、
    /// `include`/`dic`/文字コード指定を本番と同じ手順で辞書エントリ一覧に展開する。
    private static func resolveEmily4DicEntries(master: URL) throws -> (entries: [DicEntry], charset: String?) {
        let yayaTxtURL = master.appendingPathComponent("yaya.txt")
        let content = try String(contentsOf: yayaTxtURL, encoding: .utf8)
        var collector = DicCollector()
        collectDicEntries(content: content, baseURL: master, sourceName: "yaya.txt", collector: &collector, visited: [])
        return (collector.entries, collector.globalCharset)
    }

    /// yaya_core をサブプロセスとして起動し、host_op 行には汎用 ack を返しつつ、
    /// 通常のレスポンス行だけを蓄積して返す。
    ///
    /// stderr は常時バックグラウンドでドレインする（本番の `YayaAdapter` と同じパターン）。
    /// yaya_core の VM は関数呼び出しごとに大量の `std::cerr` トレースを出力するため、
    /// stderr パイプを読み捨てないままだと OS のパイプバッファ（macOS では 64KB）が
    /// 満杯になり、子プロセス側の `cerr` 書き込みが永久にブロックしてデッドロックする。
    /// `EMRandomTalkSub`（`parallel` 経由で深くネストした埋め込み値評価を大量に行う）は
    /// この閾値を容易に超えるため、ドレインなしでは決定論的にハングしていた。
    private final class YayaCoreSession {
        private let proc = Process()
        private let inPipe = Pipe()
        private let outPipe = Pipe()
        private let errPipe = Pipe()
        private var lastStderrTail = Data()
        private let stderrLock = NSLock()

        init(exe: URL) throws {
            proc.executableURL = exe
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                guard let self else { return }
                let data = handle.availableData
                guard !data.isEmpty else { return }
                self.stderrLock.lock()
                self.lastStderrTail.append(data)
                if self.lastStderrTail.count > 8192 {
                    self.lastStderrTail.removeFirst(self.lastStderrTail.count - 8192)
                }
                self.stderrLock.unlock()
            }
            try proc.run()
        }

        /// 直近の stderr 出力（診断用、末尾最大 8KB）。
        var stderrTail: String {
            stderrLock.lock()
            defer { stderrLock.unlock() }
            return String(data: lastStderrTail, encoding: .utf8) ?? ""
        }

        private func send(_ obj: [String: Any]) {
            let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
            inPipe.fileHandleForWriting.write(data)
            inPipe.fileHandleForWriting.write(Data([0x0A]))
        }

        /// 1 行読み取る。`timeoutSeconds` 以内に応答が無ければ `nil` を返す
        /// （yaya_core がハング/クラッシュした場合にテストを無限待機させないため）。
        private func readLine(timeoutSeconds: Double = 20) -> [String: Any]? {
            let h = outPipe.fileHandleForReading
            let sem = DispatchSemaphore(value: 0)
            var buf = Data()
            var eof = false
            DispatchQueue.global(qos: .userInitiated).async {
                while true {
                    let d = h.readData(ofLength: 1)
                    if d.isEmpty { eof = true; break }
                    if d == Data([0x0A]) { break }
                    buf.append(d)
                }
                sem.signal()
            }
            if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
                return nil
            }
            if eof { return nil }
            return (try? JSONSerialization.jsonObject(with: buf)) as? [String: Any]
        }

        /// リクエストを送り、host_op には汎用 ack で応答しつつ、最終レスポンスを返す。
        /// タイムアウトまたは EOF の場合は `nil`（呼び出し側は `stderrTail` で診断可能）。
        func exchange(_ req: [String: Any]) -> [String: Any]? {
            send(req)
            while true {
                guard let obj = readLine() else { return nil }
                if obj["host_op"] != nil {
                    send(["ok": true])
                    continue
                }
                return obj
            }
        }

        func finish() {
            inPipe.fileHandleForWriting.closeFile()
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async { [proc] in
                proc.waitUntilExit()
                sem.signal()
            }
            if sem.wait(timeout: .now() + 10) == .timedOut {
                proc.terminate()
            }
            errPipe.fileHandleForReading.readabilityHandler = nil
        }
    }

    private static func loadEmily4(session: YayaCoreSession, master: URL, extraEntries: [[String: String]] = []) throws {
        let (entries, charset) = try resolveEmily4DicEntries(master: master)
        var dicEntries: [[String: String]] = entries.map { entry in
            var dict = ["path": entry.path]
            if let enc = entry.encoding { dict["encoding"] = enc }
            return dict
        }
        dicEntries.append(contentsOf: extraEntries)
        let loadReq: [String: Any] = [
            "cmd": "load",
            "ghost_root": master.path,
            "dic_entries": dicEntries,
            "encoding": charset ?? "UTF-8"
        ]
        let resp = session.exchange(loadReq)
        #expect(resp?["ok"] as? Bool == true, "Emily4 dictionary set failed to load: \(String(describing: resp))")
    }

    // MARK: - Tests

    @Test
    func configuredYayaPersistsDefaultVariablesAcrossProcesses() throws {
        let executable = try #require(Self.locateYayaCore())
        let master = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: master) }
        try "dic,probe.dic\n".write(to: master.appendingPathComponent("yaya.txt"), atomically: true, encoding: .utf8)
        try """
        load {
            if ISVAR('counter') == 0 {
                counter = 0
            }
            counter += 1
        }
        Probe {
            "%(counter)"
        }
        ExplicitSave {
            SAVEVAR('explicit.cfg')
            SAVEVAR()
            if FSIZE(GETSETTING('coreinfo.savefile')) > 0 {
                'default exists'
            }
        }
        ReadDefault {
            counter = 99
            RESTOREVAR()
            "%(counter)"
        }
        unload {
            counter += 2
        }
        """.write(to: master.appendingPathComponent("probe.dic"), atomically: true, encoding: .utf8)

        let dics = [["path": "probe.dic", "encoding": "UTF-8"]]
        let request: (String) -> [String: Any] = { ["cmd": "request", "id": $0] }
        let defaultFile = master.appendingPathComponent("yaya_variable.cfg")
        let explicit = master.appendingPathComponent("explicit.cfg")
        for counter in [1, 4] {
            let session = try YayaCoreSession(exe: executable)
            defer { session.finish() }
            let load = session.exchange(["cmd": "load", "ghost_root": master.path, "dic_entries": dics])
            try #require(load?["ok"] as? Bool == true)
            #expect(session.exchange(request("Probe"))?["value"] as? String == "\(counter)")
            if counter == 1 {
                #expect(!FileManager.default.fileExists(atPath: defaultFile.path))
                #expect(session.exchange(request("ExplicitSave"))?["value"] as? String == "default exists")
                #expect(session.exchange(request("ReadDefault"))?["value"] as? String == "1")
            }
            try #require(session.exchange(["cmd": "unload"])?["ok"] as? Bool == true)
        }
        for (file, value) in [(explicit, 1), (defaultFile, 6)] {
            let saved = try String(contentsOf: file, encoding: .utf8)
            #expect(saved.hasPrefix("//savefile_charset,UTF-8"))
            #expect(saved.split(whereSeparator: \.isNewline).contains("counter,\(value),\",\","))
        }
    }

    /// Shift_JIS の保存設定でも、CP932 と往復できない文字（IME の「〜」U+301C や絵文字）を
    /// 含む変数があるとき、変数ファイル全体を失わずに保存・復元する。
    @Test(arguments: ["さくら〜", "smile\u{1F600}"])
    func unrepresentableShiftJISValuesDoNotDropTheSaveFile(text: String) throws {
        let executable = try #require(Self.locateYayaCore())
        let master = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: master) }
        try "charset,Shift_JIS\ndic,probe.dic\n".write(to: master.appendingPathComponent("yaya.txt"),
                                                      atomically: true, encoding: .utf8)
        try """
        Store {
            counter = 5
            uname = _argv[0]
            'ok'
        }
        Read {
            counter + '|' + uname
        }
        """.write(to: master.appendingPathComponent("probe.dic"), atomically: true, encoding: .utf8)
        let dics = [["path": "probe.dic", "encoding": "UTF-8"]]
        for step in ["store", "read"] {
            let session = try YayaCoreSession(exe: executable)
            defer { session.finish() }
            let load = session.exchange(["cmd": "load", "ghost_root": master.path, "dic_entries": dics])
            try #require(load?["ok"] as? Bool == true)
            if step == "store" {
                #expect(session.exchange(["cmd": "request", "id": "Store", "ref": [text]])?["value"] as? String == "ok")
            } else {
                #expect(session.exchange(["cmd": "request", "id": "Read"])?["value"] as? String == "5|\(text)")
            }
            try #require(session.exchange(["cmd": "unload"])?["ok"] as? Bool == true)
        }
    }

    @Test(arguments: ["legacy", "preferred", "absent"])
    func relocatedDictionariesProtectUnreadableSaveFiles(invalidAt: String) throws {
        let executable = try #require(Self.locateYayaCore())
        let master = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dictionaries = master.appendingPathComponent("dictionaries")
        try FileManager.default.createDirectory(at: dictionaries, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: master) }
        let config = master.appendingPathComponent("character.txt")
        try "basepath,dictionaries\ndic,probe.dic\n".write(to: config, atomically: true, encoding: .utf8)
        try #"""
        load {
            if ISVAR('count') == 0 { count = 0 }
            count += 1
        }
        Probe {
            "%(count)"
        }
        """#.write(to: dictionaries.appendingPathComponent("probe.dic"), atomically: true, encoding: .utf8)
        let legacy = dictionaries.appendingPathComponent("yaya_variable.cfg")
        let preferred = master.appendingPathComponent("character_variable.cfg")
        let invalid = Data("unknown save format".utf8)
        let oldJSON = Data(#"{"count":{"t":"i","v":41}}"#.utf8)
        if invalidAt == "legacy" { try invalid.write(to: legacy) }
        if invalidAt == "preferred" {
            try oldJSON.write(to: legacy)
            try invalid.write(to: preferred)
        }
        let session = try YayaCoreSession(exe: executable)
        defer { session.finish() }
        let response = session.exchange(["cmd": "load", "ghost_root": dictionaries.path,
            "dic_entries": [["path": "probe.dic", "encoding": "UTF-8"]],
            "persistence_config": ["root": master.path, "path": config.path, "module_basename": "character"]])
        try #require(response?["ok"] as? Bool == true)
        #expect(session.exchange(["cmd": "request", "id": "Probe"])?["value"] as? String == "1")
        try #require(session.exchange(["cmd": "unload"])?["ok"] as? Bool == true)
        switch invalidAt {
        case "legacy":
            #expect(try Data(contentsOf: legacy) == invalid)
            #expect(!FileManager.default.fileExists(atPath: preferred.path))
        case "preferred":
            #expect(try Data(contentsOf: legacy) == oldJSON)
            #expect(try Data(contentsOf: preferred) == invalid)
        default:
            #expect(!FileManager.default.fileExists(atPath: legacy.path))
            let updated = try String(contentsOf: preferred, encoding: .utf8)
            #expect(updated.contains(#"count,1,",","#))
        }
    }

    @Test(arguments: ["yaya_variable.cfg", "yaya_variable.cfg.ays", "aya_variable.cfg", "aya5_variable.cfg"])
    func unsupportedExistingSaveSurvivesTheLegacyMigrationSequence(filename: String) throws {
        let executable = try #require(Self.locateYayaCore())
        let master = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: master) }
        try "dic,probe.dic\n".write(to: master.appendingPathComponent("yaya.txt"), atomically: true, encoding: .utf8)
        let legacy = master.appendingPathComponent(filename)
        let bytes = Data("//savefile_charset,UTF-8\ncounter,42,\",\",\ncorrupt,not a saved value,\",\",\n".utf8)
        try bytes.write(to: legacy)
        try """
        load {
            if (FSIZE(GETSETTING('coreinfo.savefile')) <= 0) && (FSIZE(GETSETTING('coreinfo.savefile') + '.ays') <= 0) {
                if FSIZE('aya5_variable.cfg') > 0 {
                    RESTOREVAR('aya5_variable.cfg')
                    FDEL('aya5_variable.cfg')
                }
                elseif FSIZE('aya_variable.cfg') > 0 {
                    RESTOREVAR('aya_variable.cfg')
                    FDEL('aya_variable.cfg')
                }
                SAVEVAR()
            }
        }
        Probe {
            "%(ISVAR('counter'))"
        }
        """.write(to: master.appendingPathComponent("probe.dic"), atomically: true, encoding: .utf8)

        let session = try YayaCoreSession(exe: executable)
        defer { session.finish() }
        let entries = [["path": "probe.dic", "encoding": "UTF-8"]]
        let load = session.exchange(["cmd": "load", "ghost_root": master.path, "dic_entries": entries])
        try #require(load?["ok"] as? Bool == true)
        #expect(session.exchange(["cmd": "request", "id": "Probe"])?["value"] as? String == "0")
        try #require(session.exchange(["cmd": "unload"])?["ok"] as? Bool == true)
        #expect(try Data(contentsOf: legacy) == bytes)
        if filename != "yaya_variable.cfg" {
            #expect(!FileManager.default.fileExists(atPath: master.appendingPathComponent("yaya_variable.cfg").path))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func officialVariableFileRetainsItsFormatAndOriginal(encoded: Bool, cp932: Bool) throws {
        let executable = try #require(Self.locateYayaCore())
        let master = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: master) }
        let charset = cp932 ? "Shift_JIS" : "UTF-8"
        let encoding: String.Encoding = cp932 ? .shiftJIS : .utf8
        let plainFile = master.appendingPathComponent("yaya_variable.cfg")
        let encodedFile = master.appendingPathComponent("yaya_variable.cfg.ays")
        let active = encoded ? encodedFile : plainFile
        let sibling = encoded ? plainFile : encodedFile
        let backup = active.appendingPathExtension("ourin-original")
        let useEncodedFallback = encoded && !cp932
        let configuration = """
        charset,UTF-8
        charset.save,\(charset)
        save.encode,\(encoded && !useEncodedFallback ? "on" : "off")
        dic,probe.dic
        """
        try configuration.write(to: master.appendingPathComponent("yaya.txt"), atomically: true, encoding: .utf8)
        try #"""
        load {
            legacy_counter += 1
        }
        Probe {
            "%(legacy_counter)|%(legacy_label)|%(legacy_list[1])"
        }
        """#.write(to: master.appendingPathComponent("probe.dic"), atomically: true, encoding: .utf8)
        let native = """
        //savefile_charset,\(charset)
        legacy_counter,41,",",
        legacy_label,"表鈴",",",ReadLabel|WriteLabel|EraseLabel
        legacy_list,13:"表":-0.25,"::",
        legacy_hash,"k:1"=21:"項"="表",",",
        """
        let plain = try #require(native.data(using: encoding))
        let original = encoded ? Data(plain.map { byte in
            let mixed = byte ^ 0x5a
            return (mixed << 3) | (mixed >> 5)
        }) : plain
        let alternate = Data("unrecognized alternate save\n".utf8)
        try original.write(to: active)
        if !useEncodedFallback { try alternate.write(to: sibling) }
        let entries = [["path": "probe.dic", "encoding": "UTF-8"]]

        for count in [42, 43] {
            let session = try YayaCoreSession(exe: executable)
            defer { session.finish() }
            let load = session.exchange(["cmd": "load", "ghost_root": master.path, "dic_entries": entries])
            try #require(load?["ok"] as? Bool == true)
            #expect(session.exchange(["cmd": "request", "id": "Probe"])?["value"] as? String == "\(count)|表鈴|表")
            try #require(session.exchange(["cmd": "unload"])?["ok"] as? Bool == true)
            #expect(try Data(contentsOf: backup) == original)
        }
        let updated = try Data(contentsOf: active)
        let decoded = encoded ? Data(updated.map { (($0 >> 3) | ($0 << 5)) ^ 0x5a }) : updated
        let text = try #require(String(data: decoded, encoding: encoding))
        #expect(text.contains("legacy_counter,43,"))
        #expect(text.contains("ReadLabel|WriteLabel|EraseLabel"))
        #expect(text.contains("\"::\","))
        #expect(text.contains("\"項\"=\"表\""))
        if useEncodedFallback {
            #expect(!FileManager.default.fileExists(atPath: sibling.path))
        } else {
            #expect(try Data(contentsOf: sibling) == alternate)
        }
    }

    @Test
    func existingOurinSaveTakesPrecedenceWithoutRewritingTheOfficialSibling() throws {
        let executable = try #require(Self.locateYayaCore())
        let master = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: master) }
        try "save.encode,on\ndic,probe.dic\n".write(to: master.appendingPathComponent("yaya.txt"),
                                                    atomically: true, encoding: .utf8)
        try #"""
        load {
            counter += 1
        }
        Probe {
            "%(counter)"
        }
        """#.write(to: master.appendingPathComponent("probe.dic"), atomically: true, encoding: .utf8)
        let json = master.appendingPathComponent("yaya_variable.cfg")
        try Data(#"{"counter":{"t":"i","v":41}}"#.utf8).write(to: json)
        let encoded = master.appendingPathComponent("yaya_variable.cfg.ays")
        let sibling = Data("//savefile_charset,UTF-8\ncounter,200,\",\",\n".utf8.map { byte in
            let mixed = byte ^ 0x5a
            return (mixed << 3) | (mixed >> 5)
        })
        try sibling.write(to: encoded)

        let session = try YayaCoreSession(exe: executable)
        defer { session.finish() }
        let entries = [["path": "probe.dic", "encoding": "UTF-8"]]
        let load = session.exchange(["cmd": "load", "ghost_root": master.path, "dic_entries": entries])
        try #require(load?["ok"] as? Bool == true)
        #expect(session.exchange(["cmd": "request", "id": "Probe"])?["value"] as? String == "42")
        try #require(session.exchange(["cmd": "unload"])?["ok"] as? Bool == true)
        let values = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: [String: Any]])
        #expect(values["counter"]?["v"] as? Int == 42)
        #expect(try Data(contentsOf: encoded) == sibling)
    }

    @Test
    func savesHonorIncludedSettingsAndTheOldFileCharset() throws {
        let executable = try #require(Self.locateYayaCore())
        let master = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = master.appendingPathComponent("settings", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: master) }
        try "charset,UTF-8\nincludeEX,settings/persistence.txt\ndic,probe.dic\n"
            .write(to: master.appendingPathComponent("yaya.txt"), atomically: true, encoding: .utf8)
        try "charset.save.old,Shift_JIS\ninclude,mode.txt\n"
            .write(to: settings.appendingPathComponent("persistence.txt"), atomically: true, encoding: .utf8)
        try "save.encode,on\nsave.auto,off\n"
            .write(to: settings.appendingPathComponent("mode.txt"), atomically: true, encoding: .utf8)
        try #"""
        load {
            counter += 1
        }
        Probe {
            "%(counter)|%(caption)|%(GETSETTING('save.encode'))|%(GETSETTING('save.auto'))"
        }
        """#.write(to: master.appendingPathComponent("probe.dic"), atomically: true, encoding: .utf8)

        let plain = master.appendingPathComponent("yaya_variable.cfg")
        let alternate = Data("//savefile_charset,UTF-8\ncounter,800,\",\",\n".utf8)
        try alternate.write(to: plain)
        let encoded = master.appendingPathComponent("yaya_variable.cfg.ays")
        let text = "counter,41,\",\",\ncaption,\"表\",\",\",\n"
        let oldBytes = try #require(text.data(using: .shiftJIS))
        let initial = Data(oldBytes.map { byte in
            let mixed = byte ^ 0x5a
            return (mixed << 3) | (mixed >> 5)
        })
        try initial.write(to: encoded)
        let session = try YayaCoreSession(exe: executable)
        defer { session.finish() }
        let entries = [["path": "probe.dic", "encoding": "UTF-8"]]
        let load = session.exchange(["cmd": "load", "ghost_root": master.path, "dic_entries": entries])
        try #require(load?["ok"] as? Bool == true)
        #expect(session.exchange(["cmd": "request", "id": "Probe"])?["value"] as? String == "42|表|on|off")
        try #require(session.exchange(["cmd": "unload"])?["ok"] as? Bool == true)
        #expect(try Data(contentsOf: encoded) == initial)
        #expect(try Data(contentsOf: plain) == alternate)
    }

    /// `OnFirstBoot` の実リクエストがフレームワーク経由で 200 応答になり、
    /// 初回起動用の Sakura Script を返すことを確認する。
    /// ロード直後は Emily4 の仕様で初期化スクリプトが前置されるため、全文 golden では固定しない。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4OnFirstBootFrameworkRequestProducesSakuraScript() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        let resp = session.exchange([
            "cmd": "request", "method": "GET", "id": "OnFirstBoot",
            "ref": [], "headers": ["Charset": "UTF-8"]
        ])
        #expect(resp?["ok"] as? Bool == true)
        #expect(resp?["status"] as? Int == 200)
        let value = resp?["value"] as? String
        #expect(value != nil && !(value?.isEmpty ?? true))
        #expect(value != "0")
        #expect(value?.contains("\\") == true)
    }

    /// 実再生前の `GhostManager.translateForDisplay` が利用する `OnTranslate` は、
    /// 入力 Sakura Script をそのまま返す必要がある。ここが数値の `0` を返すと、
    /// 表示前にスクリプト全体が `0` へ置換され、バルーンが「0」だけになる。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4OnTranslatePreservesSakuraScript() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        let script = #"\0\s[0]こんにちは\e"#
        let response = session.exchange([
            "cmd": "request", "method": "GET", "id": "OnTranslate",
            "ref": [script], "headers": ["Charset": "UTF-8"]
        ])

        #expect(response?["ok"] as? Bool == true)
        #expect(response?["status"] as? Int == 200)
        let value = response?["value"] as? String ?? ""
        #expect(value != "0")
        #expect(value.contains("\\s[0]"))
        #expect(value.contains("こんにちは"))
    }

    /// No wrapper dictionary. The SSP sample may leave OnCommunicate_User
    /// undefined or disable ECHO. An identifier must never become dialog text.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OURIN_EMILY4_DIR"] != nil))
    func emily4OriginalCommunicationDoesNotPrintTheHandlerName() throws {
        let exe = try #require(Self.locateYayaCore())
        let master = try #require(try Self.copyEmily4Master())
        defer { try? FileManager.default.removeItem(at: master) }
        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)
        for refs in [GhostManager.communicateBoxReferences(sentence: "こんにちは"),
                     ["Guest", "", "ECHO/1.0", "こんにちは"]] {
            let response = try #require(session.exchange([
                "cmd": "request", "method": "GET", "id": "OnCommunicate", "ref": refs,
                "headers": ["Charset": "UTF-8", "SecurityLevel": "local"]
            ]))
            let status = try #require(response["status"] as? Int)
            let value = response["value"] as? String ?? ""
            print("Emily4 original OnCommunicate refs=\(refs.count) status=\(status) characters=\(value.count)")
            #expect(status == 200 || status == 204)
            #expect(!value.contains("OnCommunicate_User") && value != "0")
            if status == 204 { #expect(value.isEmpty) }
        }
    }

    /// CommunicateBox の通常入力と SSTP の台本通信は別の分岐。
    /// 後者だけが R2 に ECHO/1.0、R3 に台本を持つ。
    @Test
    func emily4DistinguishesCommunicateBoxFromEchoExtension() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        // Emily4 の台本通信を試験中のみ有効化する。通常発話は同梱辞書の
        // OnCommunicate_User 呼び出し先で Reference1 を返して経路を区別する。
        let wrapperDic = """
        台本コミュニケート有効 {
        1
        }
        OnCommunicate_User {
        "local=%(reference[1])"
        }
        On_CommunicateReferenceProbe {
        "r0=%(reference[0])|r1=%(reference[1])|r2=%(reference[2])|r3=%(reference[3])"
        }
        """
        try wrapperDic.write(to: master.appendingPathComponent("_regression_communicate_wrapper.dic"),
                            atomically: true, encoding: .utf8)

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master,
                            extraEntries: [["path": "_regression_communicate_wrapper.dic", "encoding": "UTF-8"]])

        let sentence = "こんにちは"
        func request(_ refs: [String], id: String = "OnCommunicate") throws -> String {
            let response = session.exchange([
                "cmd": "request", "method": "GET", "id": id, "ref": refs,
                "headers": ["Charset": "UTF-8", "SecurityLevel": "local"]
            ])
            #expect(response?["ok"] as? Bool == true)
            #expect(response?["status"] as? Int == 200)
            return try #require(response?["value"] as? String)
        }
        let local = GhostManager.communicateBoxReferences(sentence: sentence)
        let echo = ["Guest", "", "ECHO/1.0", sentence]
        let typed = try request(local)
        #expect(typed.contains("local=こんにちは"))
        let received = try request(echo)
        #expect(received.contains(sentence) && !received.contains("local="))
        let probe = try request(echo, id: "On_CommunicateReferenceProbe")
        #expect(probe == "r0=Guest|r1=|r2=ECHO/1.0|r3=こんにちは")
    }

    /// 全33辞書が構文エラー無しでロードできることを回帰確認する
    /// （`docs/AUDITS_TODO.md`/`IMPLEMENTATION_STATUS.md` の「33/33ロード成功」主張の裏付け）。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4AllDictionariesLoadWithoutParseFailure() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let (entries, _) = try Self.resolveEmily4DicEntries(master: master)
        #expect(entries.count == 33, "Expected 33 resolved dic entries from yaya.txt/include chain, got \(entries.count)")

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)
    }

    /// Mouse hover events may return an integer control value when no surface
    /// hit occurred. That value must not be exposed as a spoken Sakura Script.
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4NoOpMouseMoveDoesNotBecomeTalk() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        let response = session.exchange([
            "cmd": "request", "method": "GET", "id": "OnMouseMove",
            "ref": ["442", "234", "0", "0", "", "", "mouse"],
            "headers": ["Charset": "UTF-8", "SecurityLevel": "local"]
        ])

        #expect(response?["ok"] as? Bool == true)
        let value = response?["value"] as? String ?? ""
        #expect(value.isEmpty)
    }

    /// クリック対象が無い場合も、内部ハンドラ名や終了タグ断片を返り値として表示しない。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4NoOpMouseClickDoesNotExposeGeneratedHandlerName() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        let response = session.exchange([
            "cmd": "request", "method": "GET", "id": "OnMouseClick",
            "ref": ["442", "234", "0", "0", "", "0", "mouse"],
            "headers": ["Charset": "UTF-8", "SecurityLevel": "local"]
        ])

        #expect(response?["ok"] as? Bool == true)
        let value = response?["value"] as? String ?? ""
        #expect(value.isEmpty)
        #expect(!value.contains("Mouse_Click0"))
        #expect(!value.contains("\\e"))
    }

    /// Framework が組み立てた `reference` 配列を動的 EVAL から参照できることを確認する。
    ///
    /// `reference[0]` が SHIORI の parsed Reference0 ではなく、request() に渡した生の
    /// リクエスト文字列へ解決されると、Emily4 の `OnChoiceSelect` が
    /// `OnChoiceSelect_GET SHIORI/3.0...` を再帰的に EVAL してスタックオーバーフローする。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4ChoiceSelectUsesParsedReferenceWithoutRecursion() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        let response = session.exchange([
            "cmd": "request", "method": "GET", "id": "OnChoiceSelect",
            "ref": ["CANCEL"],
            "headers": ["Charset": "UTF-8", "SecurityLevel": "local"]
        ])

        #expect(response?["ok"] as? Bool == true)
        #expect(response?["status"] as? Int == 200)
        let value = response?["value"] as? String ?? ""
        #expect(value.contains("\\e"))
        #expect(!value.contains("OnChoiceSelect_GET"))
    }

    /// YAYA フレームワークの request() が保持する REQ.COMMAND、出力候補エリア、
    /// `void`、裸の `return` を、実在ゴースト辞書上で検証する。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4FrameworkRequestDispatchesGetCommand() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let wrapperDic = """
        On_ProbeRequestCommand {
            REQ.COMMAND
        }
        On_ProbeCaseDispatch {
            case REQ.COMMAND {
                when "GET" { "matched" }
                others { "other" }
            }
        }
        On_ProbeOutputAreas {
            "prefix"
            --
            "suffix"
        }
        On_ProbeVoidPreservesValue {
            "value"
            void SHIORI3FW.GetLastErrorLog
        }
        On_ProbeBareReturnPreservesValue {
            "value"
            return
            "unreachable"
        }
        On_ProbeNumericControlValue {
            0
        }
        """
        try wrapperDic.write(to: master.appendingPathComponent("_regression_request_probe.dic"),
                            atomically: true, encoding: .utf8)

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master,
                            extraEntries: [["path": "_regression_request_probe.dic", "encoding": "UTF-8"]])

        func request(_ id: String) -> String {
            session.exchange([
                "cmd": "request", "method": "GET", "id": id,
                "ref": [], "headers": ["Charset": "UTF-8"]
            ])?["value"] as? String ?? ""
        }

        #expect(request("On_ProbeRequestCommand") == "GET")
        #expect(request("On_ProbeCaseDispatch") == "matched")
        #expect(request("On_ProbeOutputAreas") == "prefixsuffix")
        #expect(request("On_ProbeVoidPreservesValue") == "value")
        #expect(request("On_ProbeBareReturnPreservesValue") == "value")
        #expect(request("On_ProbeNumericControlValue").isEmpty)
    }

    /// Emily4 実データの雑談配列（`RandomTalkNormal`）に対し、SRAND(seed) で固定シードした場合に
    /// 選択結果が再現可能であることを検証する（`yaya_core` の SRAND スタブ修正の回帰テスト）。
    /// 実行毎に変わってよい内容なので、golden 文字列ではなく「同一シード→同一出力」を確認する。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4RandomTalkIsReproducibleWithFixedSeed() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let wrapperDic = "On_SeededRandomTalkNormal {\n\tvoid SRAND(TOINT(reference[0]))\n\tRandomTalkNormal\n}\n"
        try wrapperDic.write(to: master.appendingPathComponent("_regression_seed_wrapper.dic"),
                              atomically: true, encoding: .utf8)

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master,
                             extraEntries: [["path": "_regression_seed_wrapper.dic", "encoding": "UTF-8"]])

        func talk(seed: String) -> String? {
            session.exchange([
                "cmd": "request", "method": "GET", "id": "On_SeededRandomTalkNormal",
                "ref": [seed], "headers": ["Charset": "UTF-8"]
            ])?["value"] as? String
        }

        let first = talk(seed: "42")
        let second = talk(seed: "42")
        let third = talk(seed: "7")

        #expect(first != nil && !(first?.isEmpty ?? true))
        #expect(first == second, "Same SRAND seed must reproduce the same random talk selection")
        #expect(third != nil && !(third?.isEmpty ?? true))
    }

    /// `EMRandomTalkSubArray : array` が `parallel` 修飾子によって正しくフラット化されることを検証する。
    /// `parallel` 未実装時代は各 `parallel F(...)` 行が「未定義変数参照＋別文」に化けて
    /// 候補配列が入れ子（要素に配列が混入）のまま返っており、雑談トークがサイレントに壊れていた。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4RandomTalkSubArrayIsFlattenedByParallel() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        // 候補配列のサイズと「要素自体が配列(GETTYPE==4)である個数」を数えるプローブ
        let wrapperDic = """
        On_EMArrayProbe {
        \t_a = EMRandomTalkSubArray
        \t_n = ARRAYSIZE(_a)
        \t_nested = 0
        \tfor _i = 0; _i < _n; _i++ {
        \t\tif GETTYPE(_a[_i]) == 4 {
        \t\t\t_nested += 1
        \t\t}
        \t}
        \t"size=%(_n) nested=%(_nested)"
        }
        """
        try wrapperDic.write(to: master.appendingPathComponent("_regression_parallel_probe.dic"),
                              atomically: true, encoding: .utf8)

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master,
                             extraEntries: [["path": "_regression_parallel_probe.dic", "encoding": "UTF-8"]])

        let resp = session.exchange([
            "cmd": "request", "method": "GET", "id": "On_EMArrayProbe",
            "ref": [], "headers": ["Charset": "UTF-8"]
        ])
        #expect(resp?["ok"] as? Bool == true)
        let value = resp?["value"] as? String ?? ""

        // "size=NNN nested=M" を分解
        var size = -1
        var nested = -1
        for part in value.split(separator: " ") {
            if part.hasPrefix("size=") { size = Int(part.dropFirst(5)) ?? -1 }
            if part.hasPrefix("nested=") { nested = Int(part.dropFirst(7)) ?? -1 }
        }
        // RandomTalkNormal だけで100件超あるため、フラット化されていれば十分大きくなる。
        // 壊れている場合は入れ子配列が数個入るだけでサイズが極端に小さい。
        #expect(size >= 50, "Expected flattened candidate pool (>=50 talks), got size=\(size) from '\(value.prefix(80))'")
        #expect(nested == 0, "Candidate pool must not contain nested arrays, got nested=\(nested)")
    }

    /// `EMRandomTalkSub : nonoverlap { parallel EMRandomTalkSubArray }`（非 array 文脈の parallel =
    /// 候補から1つ選択）が SRAND 固定シードで決定的に動作することを検証する。
    /// 既存の SeededRandomTalkNormal テストが意図的に回避していた `parallel` 経路のカバレッジ。
    @Test(
        .enabled(if: yayaCoreAvailable, "yaya_core が見つからない"),
        .enabled(if: emily4Available, "OURIN_EMILY4_DIR が未指定、または ghost/master が無い")
    )
    func emily4SeededEMRandomTalkSubIsReproducible() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Emily4 regression test")
            return
        }
        guard let master = try Self.copyEmily4Master() else {
            print("[skip] OURIN_EMILY4_DIR is not set; skipping")
            return
        }
        defer { try? FileManager.default.removeItem(at: master) }

        let wrapperDic = "On_SeededEMTalk {\n\tvoid SRAND(TOINT(reference[0]))\n\tEMRandomTalkSub\n}\n"
        try wrapperDic.write(to: master.appendingPathComponent("_regression_parallel_seed.dic"),
                              atomically: true, encoding: .utf8)

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master,
                             extraEntries: [["path": "_regression_parallel_seed.dic", "encoding": "UTF-8"]])

        func talk(seed: String) -> String? {
            session.exchange([
                "cmd": "request", "method": "GET", "id": "On_SeededEMTalk",
                "ref": [seed], "headers": ["Charset": "UTF-8"]
            ])?["value"] as? String
        }

        let first = talk(seed: "42")
        let second = talk(seed: "42")
        let third = talk(seed: "7")

        #expect(first != nil && !(first?.isEmpty ?? true), "parallel in non-array context must select one candidate")
        #expect(first == second, "Same SRAND seed must reproduce the same parallel selection")
        #expect(third != nil && !(third?.isEmpty ?? true))
    }

    // MARK: - 標準ゴースト（さくら）

    /// リポジトリの `DefaultGhost/sakura/ghost/master` を実際に yaya_core へロードして発話を確認する。
    @Test(.enabled(if: yayaCoreAvailable, "yaya_core が見つからない"))
    func sakuraDefaultGhostLoadsAndTalks() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping Rin regression test")
            return
        }
        let source = URL(fileURLWithPath: #file)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DefaultGhost/sakura/ghost/master")
        let master = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: source, to: master)
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        for id in ["OnBoot", "OnClose", "OnMouseDoubleClick", "OnAiTalk"] {
            let resp = session.exchange([
                "cmd": "request", "method": "GET", "id": id,
                "ref": [], "headers": ["Charset": "UTF-8"]
            ])
            #expect(resp?["ok"] as? Bool == true, "\(id)")
            #expect(resp?["status"] as? Int == 200, "\(id)")
            let value = resp?["value"] as? String ?? ""
            let tokens = SakuraScriptEngine().parse(script: value, expandEnvironment: false)
            #expect(tokens.contains { if case .scope = $0 { true } else { false } },
                    "\(id) should set a Sakura Script scope: \(value)")
            #expect(SakuraScriptEngine.containsText(in: tokens), "\(id) should include dialogue: \(value)")
        }
    }

    /// キャラクターごと・部位ごとの当たり判定に応じて、別々のキャラが別々の台詞を返すこと。
    @Test(.enabled(if: yayaCoreAvailable, "yaya_core が見つからない"))
    func sakuraGhostRespondsPerCharacterAndRegion() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping")
            return
        }
        let source = URL(fileURLWithPath: #file)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DefaultGhost/sakura/ghost/master")
        let master = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: source, to: master)
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        func click(_ scope: String, _ region: String) -> String {
            let resp = session.exchange([
                "cmd": "request", "method": "GET", "id": "OnMouseClick",
                "ref": ["10", "10", "0", scope, region, "0"], "headers": ["Charset": "UTF-8"]
            ])
            return resp?["value"] as? String ?? ""
        }
        let sakuraFace = click("0", "Face")
        let rinneFace = click("1", "Face")
        let bellHead = click("2", "Head")
        // 台本は別キャラの台詞から始まることがあるため、対象キャラが話すことだけを確認する。
        #expect(sakuraFace.contains("\\0"), "\(sakuraFace)")
        #expect(rinneFace.contains("\\1"), "\(rinneFace)")
        #expect(bellHead.contains("\\p[2]"), "\(bellHead)")
        #expect(click("0", "Skirt") != click("0", "Head"))
        #expect(!click("1", "Legs").isEmpty)
    }

    /// 起動・クリック（EVAL によるキャラ別・部位別の振り分け）・OnIdle の放置検出が動くこと。
    @Test(.enabled(if: yayaCoreAvailable, "yaya_core が見つからない"))
    func sakuraGhostDialogueDispatchAndIdle() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping")
            return
        }
        let source = URL(fileURLWithPath: #file)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DefaultGhost/sakura/ghost/master")
        let master = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: source, to: master)
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        func get(_ id: String, _ refs: [String]) -> String {
            let resp = session.exchange([
                "cmd": "request", "method": "GET", "id": id,
                "ref": refs, "headers": ["Charset": "UTF-8"]
            ])
            return resp?["value"] as? String ?? ""
        }

        // 起動・終了は台本を返す。
        for id in ["OnBoot", "OnClose"] {
            let value = get(id, [])
            #expect(value.hasSuffix("\\e") && value.contains("\\s["), "\(id): \(value)")
        }

        // 存在しない部位名でも既定の応答に落ちる（空にならない）。
        #expect(!get("OnMouseClick", ["1", "1", "0", "0", "NoSuchPart", "0"]).isEmpty)
        // 部位ごとの台本が振り分けられる（Bell の Body など別カテゴリでも空にならない）。
        #expect(get("OnMouseClick", ["1", "1", "0", "2", "Body", "0"]).contains("\\p[2]"))

        // OnIdle: R3=トーク可否, R4=放置秒数。10分以上で一度だけ話し、操作が戻ればまた話せる。
        func idle(canTalk: String, seconds: String) -> String {
            get("OnIdle", ["1", "", "", canTalk, seconds])
        }
        #expect(idle(canTalk: "1", seconds: "30").isEmpty)
        #expect(idle(canTalk: "0", seconds: "700").isEmpty)
        let first = idle(canTalk: "1", seconds: "700")
        #expect(first.hasSuffix("\\e"), "\(first)")
        #expect(idle(canTalk: "1", seconds: "701").isEmpty)
        #expect(idle(canTalk: "1", seconds: "0").isEmpty)
        #expect(!idle(canTalk: "1", seconds: "900").isEmpty)
    }

    /// システムイベント・なでなで・ホイール・時報の台本が返り、参照値は無害化されて埋め込まれること。
    @Test(.enabled(if: yayaCoreAvailable, "yaya_core が見つからない"))
    func sakuraGhostHandlesSystemEvents() throws {
        guard let exe = Self.locateYayaCore() else {
            print("[skip] yaya_core not found; skipping")
            return
        }
        let source = URL(fileURLWithPath: #file)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DefaultGhost/sakura/ghost/master")
        let master = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: source, to: master)
        defer { try? FileManager.default.removeItem(at: master) }

        let session = try YayaCoreSession(exe: exe)
        defer { session.finish() }
        try Self.loadEmily4(session: session, master: master)

        func get(_ id: String, _ refs: [String]) -> String {
            let resp = session.exchange([
                "cmd": "request", "method": "GET", "id": id,
                "ref": refs, "headers": ["Charset": "UTF-8"]
            ])
            return resp?["value"] as? String ?? ""
        }

        // 台本を返すイベント（参照値は各イベントの UKADOC 順）。
        let events: [(String, [String])] = [
            ("OnHourTimeSignal", ["1", "", "", "1", "0"]),
            ("OnVanishSelecting", []), ("OnVanishSelected", []), ("OnVanishCancel", []),
            ("OnVanishButtonHold", ["", "0", ""]), ("OnVanished", ["Other"]),
            ("OnInstallBegin", []), ("OnInstallComplete", ["id", "Name", ""]),
            ("OnInstallFailure", ["reason"]), ("OnInstallRefuse", ["0", "id", "Name"]),
            ("OnInstallCompleteAll", ["a", "b", "c"]), ("OnCloseAll", ["", "", ""]),
            ("OnGhostChanging", ["Next", "", "", ""]), ("OnGhostChanged", ["Prev", "", "", ""]),
            ("OnGhostCalling", ["Next", "", "", ""]),
            ("OnBatteryLow", ["20", "", "", ""]), ("OnBatteryCritical", ["5", "", "", ""]),
            ("OnNetworkOffline", []), ("OnNetworkOnline", []),
            ("OnScreenSaverStart", ["", "", ""]), ("OnScreenSaverEnd", ["", "", ""]),
            ("OnDisplayChange", ["32", "1920", "1080"]), ("OnFileDrop", ["/tmp/a.txt", "0", ""]),
            ("OnShellChanged", ["old", "new"]),
        ]
        for (id, refs) in events {
            let value = get(id, refs)
            #expect(value.hasSuffix("\\e") && value.contains("\\s["), "\(id): \(value)")
        }

        // 参照値の埋め込みは Sakura Script を注入できない（\ と % は取り除かれる）。
        let injected = get("OnInstallComplete", ["id", "Evil\\![vanishbymyself]%(x)", ""])
        #expect(injected.contains("Evil![vanishbymyself](x)"), "\(injected)")
        #expect(!injected.contains("\\![vanishbymyself]"), "\(injected)")

        // なでなで: 同じ部位の上で動かし続けると、トーク可能な OnSecondChange で一度だけ話す。
        func move(_ scope: String, _ part: String) {
            _ = get("OnMouseMove", ["10", "10", "0", scope, part, "0", "0"])
        }
        func second(canTalk: String) -> String {
            get("OnSecondChange", ["1", "", "", canTalk, "0"])
        }
        for _ in 0..<119 { move("0", "Head") }
        move("0", "Head")
        #expect(second(canTalk: "0").isEmpty)
        let stroke = second(canTalk: "1")
        #expect(stroke.contains("\\0") && stroke.hasSuffix("\\e"), "\(stroke)")

        // ホイール: 直前の反応から間がないため、クールダウン中は予約された反応を話さない。
        // （約1/90 で出るランダムトークだけは出うるので、出た場合は台本の形であることだけ確認する。）
        _ = get("OnMouseWheel", ["10", "10", "-120", "1", "", "0", "0"])
        let wheelCooldown = second(canTalk: "1")
        #expect(wheelCooldown.isEmpty || wheelCooldown.hasSuffix("\\e"))
    }
}
