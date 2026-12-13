// Ourin/NarInstall/LocalNarInstaller.swift
import Foundation
import os.log
import CommonCrypto

/// NAR インストール後に SHIORI イベントへ渡す、実際に設置された対象。
struct NarInstalledObject: Equatable {
    let identifier: String
    let name: String
    let path: String
}

struct NarInstallResult {
    let target: URL
    let manifest: InstallManifest
    let objects: [NarInstalledObject]
}

/// 更新記述子の1行に対応するダウンロード対象。
struct UpdateDescriptorEntry: Equatable, Hashable {
    let url: URL
    let relativePath: String
    let expectedMD5: String?

    init(url: URL, relativePath: String? = nil, expectedMD5: String? = nil) {
        self.url = url
        self.relativePath = relativePath ?? url.lastPathComponent
        self.expectedMD5 = expectedMD5?.lowercased()
    }

    var filename: String {
        relativePath.isEmpty ? url.lastPathComponent : relativePath
    }
}

/// 更新ファイルの実MD5比較結果。MD5が記述子にないファイルには生成しない。
struct UpdateMD5Comparison: Equatable {
    let filename: String
    let correctMD5: String
    let downloadedMD5: String

    var matches: Bool { correctMD5.caseInsensitiveCompare(downloadedMD5) == .orderedSame }
}

enum UpdateMD5 {
    static func hexDigest(of data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_MD5(buffer.baseAddress, CC_LONG(buffer.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func hexDigest(ofFile url: URL) throws -> String {
        var context = CC_MD5_CTX()
        _ = CC_MD5_Init(&context)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            chunk.withUnsafeBytes { buffer in
                _ = CC_MD5_Update(&context, buffer.baseAddress, CC_LONG(buffer.count))
            }
        }

        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        _ = CC_MD5_Final(&digest, &context)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

final class NarInstaller {
    enum Error: Swift.Error, CustomStringConvertible {
        case notZip
        case unzipFailed(String)
        case installTxtNotFound
        case installTxtDecodeFailed
        case installTxtMissingKey(String)
        case unsupportedType(String)
        case zipSlipDetected(String)
        case directoryConflict(String)
        case invalidDeletePath(String)
        case deleteInstructionDecodeFailed
        case updateDescriptorNotFound
        case updateDescriptorDecodeFailed
        case updateDescriptorInvalid
        case updateDownloadFailed(String)
        case updateMD5Mismatch(String)
        case basewareArchiveUnsupported(String)
        case attachedComponentSourceNotFound(String)

        var description: String {
            switch self {
            case .notZip: return NSLocalizedString("NAR (ZIP) ではありません", comment: "NAR install error")
            case .unzipFailed(let s): return String(format: NSLocalizedString("展開に失敗: %@", comment: "NAR install error"), s)
            case .installTxtNotFound: return NSLocalizedString("install.txt が見つかりません", comment: "NAR install error")
            case .installTxtDecodeFailed: return NSLocalizedString("install.txt を読み取れません（UTF-8/SJIS）", comment: "NAR install error")
            case .installTxtMissingKey(let k): return String(format: NSLocalizedString("install.txt の必須キーが不足: %@", comment: "NAR install error"), k)
            case .unsupportedType(let t): return String(format: NSLocalizedString("未対応の type: %@", comment: "NAR install error"), t)
            case .zipSlipDetected(let p): return String(format: NSLocalizedString("危険なパスが検出されました: %@", comment: "NAR install error"), p)
            case .directoryConflict(let d): return String(format: NSLocalizedString("設置先が衝突: %@", comment: "NAR install error"), d)
            case .invalidDeletePath(let p): return String(format: NSLocalizedString("delete.txt の危険なパス: %@", comment: "NAR install error"), p)
            case .deleteInstructionDecodeFailed: return NSLocalizedString("delete.txt をデコードできません", comment: "NAR install error")
            case .updateDescriptorNotFound: return NSLocalizedString("updates2.dau / updates.txt / update.txt が見つかりません", comment: "NAR install error")
            case .updateDescriptorDecodeFailed: return NSLocalizedString("更新定義ファイルをデコードできません", comment: "NAR install error")
            case .updateDescriptorInvalid: return NSLocalizedString("更新定義ファイルの形式が不正です", comment: "NAR install error")
            case .updateDownloadFailed(let path): return String(format: NSLocalizedString("更新ファイルを適用できません: %@", comment: "NAR install error"), path)
            case .updateMD5Mismatch(let path): return String(format: NSLocalizedString("更新ファイルのMD5が一致しません: %@", comment: "NAR install error"), path)
            case .basewareArchiveUnsupported(let path): return String(format: NSLocalizedString("ベースウェア更新にアーカイブは使えません: %@", comment: "Baseware update error"), path)
            case .attachedComponentSourceNotFound(let type): return String(format: NSLocalizedString("付属コンポーネントのソースが見つかりません: %@", comment: "NAR install error"), type)
            }
        }
    }

    private let log = CompatLogger(subsystem: "jp.ourin.installer", category: "nar")
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func install(fromNar narURL: URL) throws -> URL {
        try installWithResult(fromNar: narURL).target
    }

    /// インストール前に install.txt だけを検査する。
    /// accept による対象ゴーストの振り分けを、ファイルを設置せずに判定するために使う。
    func inspectManifest(fromNar narURL: URL) throws -> InstallManifest {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OurinNarInspect_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        return try extractPackage(narURL, to: tmpRoot).manifest
    }

    private func extractPackage(_ narURL: URL, to temporaryRoot: URL) throws -> (source: URL, manifest: InstallManifest) {
        let allowedExtensions = ["nar", "zip"]
        guard allowedExtensions.contains(narURL.pathExtension.lowercased()) else { throw Error.notZip }
        let data = try Data(contentsOf: narURL, options: .mappedIfSafe)
        guard data.starts(with: [0x50, 0x4b]) else { throw Error.notZip }
        let extracted = temporaryRoot.appendingPathComponent("extract", isDirectory: true)
        log.info("extracting to tmp: \(extracted.path,)")
        try ZipUtil.extractZip(narURL, to: extracted)

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        func entries(in directory: URL) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        }
        func manifestFile(in contents: [URL]) throws -> URL? {
            let matches = contents.filter { $0.lastPathComponent.caseInsensitiveCompare("install.txt") == .orderedSame }
            guard matches.count == 1, let manifest = matches.first else { return nil }
            let values = try manifest.resourceValues(forKeys: keys)
            return values.isRegularFile == true && values.isSymbolicLink != true ? manifest : nil
        }

        let contents = try entries(in: extracted)
        let installTxt: URL
        if let flat = try manifestFile(in: contents) {
            installTxt = flat
        } else {
            // Some authors ZIP the enclosing directory instead of its contents.
            // Hidden entries such as `.nar_icon` do not count as package material (0.2.0 packageRoot rule).
            let material = contents.filter {
                !$0.lastPathComponent.hasPrefix(".")
                    && !ZipUtil.shouldIgnore(directoryName: $0.lastPathComponent) && !ZipUtil.shouldIgnore(fileName: $0.lastPathComponent)
            }
            guard material.count == 1, let wrapper = material.first else { throw Error.installTxtNotFound }
            let values = try wrapper.resourceValues(forKeys: keys)
            guard values.isDirectory == true, values.isSymbolicLink != true,
                  let wrapped = try manifestFile(in: entries(in: wrapper)) else { throw Error.installTxtNotFound }
            installTxt = wrapped
        }
        do {
            return (installTxt.deletingLastPathComponent(), try InstallTxtParser.parse(data: Data(contentsOf: installTxt)))
        } catch let error as Error {
            throw error
        } catch {
            throw Error.installTxtDecodeFailed
        }
    }

    /// NAR をインストールし、メイン対象と付属コンポーネントの実設置結果を返す。
    /// `install(fromNar:)` は既存 API 互換のため設置先 URL のみ返すラッパーとして残す。
    func installWithResult(fromNar narURL: URL) throws -> NarInstallResult {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OurinNarInstall_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        let (source, manifest) = try extractPackage(narURL, to: tmpRoot)

        // 4) 設置先解決
        //    shell / supplement は accept（親ゴースト）配下へネストするため、
        //    accept を descript.txt の name から実ディレクトリへ解決してから渡す。
        let resolvedAccept = resolveAcceptDirectory(manifest.accept)
        let target = try OurinPaths.installTarget(forType: manifest.type,
                                                  directory: manifest.directory,
                                                  accept: resolvedAccept)
        log.info("resolved target: \(target.path,)")

        // 5) 上書きポリシー
        //   旧実装は「target が存在し accept 未設定」を常に conflict 扱いにしていたため、
        //   既存ゴーストの再インストール（更新）が必ず失敗していた。UKADOC では type=shell の
        //   accept は親ゴースト名の検証用であり、上書き判定とは関係ない。
        //   既存先がある場合は通常の更新インストールとして許容する。
        let typeLower = manifest.type.lowercased()
        if (typeLower == "shell" || typeLower == "supplement"),
           let accept = manifest.accept, !accept.isEmpty {
            try validateShellAccept(resolvedAccept ?? accept)
        }

        // 6) refresh,1 が指定されていれば設置先をクリア（refreshundeletemask に合致するパスは保持）
        if manifest.refresh, FileManager.default.fileExists(atPath: target.path) {
            try refreshTarget(at: target, keepingMasks: manifest.refreshUndeleteMask)
        }

        // 7) 安全コピー（Zip Slip 対策）
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try ZipUtil.secureCopyTree(from: source, to: target)
        try applyDeleteInstructions(from: source, to: target)

        // 8) type=ghost に同梱されたバルーンを balloon/<name> へも展開
        if manifest.type.lowercased() == "ghost",
           let balloonDir = manifest.balloonDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !balloonDir.isEmpty {
            try installBundledBalloon(
                fromExtract: source,
                balloonDirectory: balloonDir,
                balloonSourceDirectory: manifest.balloonSourceDirectory
            )
        }

        // 9) type=ghost / type=shell に同梱された付属コンポーネント（*.directory 系）を汎用展開
        //    UKADOC install.txt: balloon/headline/plugin/calendar.skin/calendar.plugin を同時インストール可能。
        //    step 8 で処理済みの type=ghost + balloon（単一）は重複回避のためスキップ。
        try installAttachedComponents(fromExtract: source, manifest: manifest)

        if manifest.type.lowercased() == "headline" {
            UserDefaults.standard.set(manifest.directory, forKey: "OurinLastInstalledHeadlineName")
        }
        for component in manifest.attachedComponents where component.type == "headline" {
            UserDefaults.standard.set(component.directory, forKey: "OurinLastInstalledHeadlineName")
        }

        // 10) 実際に設置された対象を組み立てる。付属コンポーネントは
        // installAttachedComponents の成功後だけ結果へ含める。
        var objects: [NarInstalledObject] = []
        let mainIdentifier = Self.installIdentifier(type: manifest.type, hasBundledBalloon: false)
        objects.append(NarInstalledObject(
            identifier: mainIdentifier,
            name: manifest.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? manifest.name!.trimmingCharacters(in: .whitespacesAndNewlines)
                : manifest.directory,
            path: target.path
        ))
        for component in manifest.attachedComponents where !component.directory.isEmpty {
            let targetType = component.type.replacingOccurrences(of: ".", with: "/")
            let componentTarget = try OurinPaths.installTarget(forType: targetType, directory: component.directory)
            let identifier = Self.installIdentifier(type: component.type, hasBundledBalloon: false)
            objects.append(NarInstalledObject(identifier: identifier,
                                              name: component.directory,
                                              path: componentTarget.path))
        }

        NarRegistry.shared.recordInstallation(objects)
        if objects.contains(where: { $0.identifier == "ghost" || $0.identifier == "balloon" }),
           !GhostManager.isRunningUnderTests {
            DispatchQueue.main.async { AppDelegate.resolve()?.refreshInstalledPackages() }
        }
        log.info("install finished")
        return NarInstallResult(target: target, manifest: manifest, objects: objects)
    }

    /// install.txt の種別を SHIORI のインストール識別子へ正規化する。
    static func installIdentifier(type: String, hasBundledBalloon: Bool) -> String {
        let normalized = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "ghost" && hasBundledBalloon { return "ghost with balloon" }
        if normalized == "shell" && hasBundledBalloon { return "shell with balloon" }
        switch normalized {
        case "calendar.skin", "calendar/skin": return "calendar skin"
        case "calendar.plugin", "calendar/plugin": return "calendar plugin"
        default: return normalized
        }
    }

    /// type=shell / supplement の accept で指定された親ゴーストがインストール済みか確認する。
    /// 未インストールでも処理を継続するが、警告ログを出す（UKADOC のままでは厳格すぎるため寛容寄り）。
    /// 引数は解決済みのディレクトリ名を想定する。
    private func validateShellAccept(_ accept: String) throws {
        let base = try OurinPaths.baseDirectory()
        let ghostDir = base.appendingPathComponent("ghost", isDirectory: true)
        let candidate = ghostDir.appendingPathComponent(accept, isDirectory: true)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            log.warning("accept=\(accept,) : 親ゴーストが見つかりません（インストールは継続）")
        }
    }

    /// UKADOC の `accept` は本体側名または descript.txt の `install.accept` を指す。
    /// 規格名に一致しない場合は従来のディレクトリ名・ゴースト表示名も受け付ける。
    private func resolveAcceptDirectory(_ accept: String?) -> String? {
        guard let accept = accept?.trimmingCharacters(in: .whitespaces), !accept.isEmpty else { return accept }
        guard let base = try? OurinPaths.baseDirectory() else { return accept }
        let fm = FileManager.default
        let ghostDir = base.appendingPathComponent("ghost", isDirectory: true)
        let direct = ghostDir.appendingPathComponent(accept, isDirectory: true)

        let entries = (try? fm.contentsOfDirectory(at: ghostDir, includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles])) ?? []
        var legacyMatch: String?
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let master = entry.appendingPathComponent("ghost/master", isDirectory: true)
            guard let config = GhostConfiguration.load(from: master) else { continue }
            let directory = entry.lastPathComponent
            if config.sakuraName == accept || config.installAccept.contains(accept) {
                log.info("accept=\(accept,) を ghost/\(directory,) へ解決しました")
                return directory
            }
            if legacyMatch == nil, config.name == accept { legacyMatch = directory }
        }
        return isDirectory(direct) ? accept : (legacyMatch ?? accept)
    }

    /// refresh,1 のインストール時に設置先を空にする。refreshundeletemask に合致するパスは残す。
    /// マスクはターゲット相対パスへの正規表現として評価する（UKADOC）。
    private func refreshTarget(at target: URL, keepingMasks masks: [String]) throws {
        let fm = FileManager.default
        let regexes: [NSRegularExpression] = masks.compactMap { pattern in
            try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
        guard let entries = try? fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return
        }
        for entry in entries {
            let relative = entry.path.replacingOccurrences(of: target.path, with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if matchesAny(regexes: regexes, path: relative) {
                continue
            }
            try? fm.removeItem(at: entry)
        }
    }

    private func matchesAny(regexes: [NSRegularExpression], path: String) -> Bool {
        guard !regexes.isEmpty else { return false }
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        for regex in regexes {
            if regex.firstMatch(in: path, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }

    /// 同梱バルーンを balloon/<dest> へ追加インストールする。
    private func installBundledBalloon(fromExtract extractRoot: URL, balloonDirectory: String, balloonSourceDirectory: String?) throws {
        let fm = FileManager.default
        guard let srcDir = attachmentSource(in: extractRoot, source: balloonSourceDirectory,
                                            directory: balloonDirectory, typeDirectory: "balloon",
                                            prefersTypeDirectory: true) else {
            throw Error.attachedComponentSourceNotFound("balloon")
        }
        let balloonTarget = try OurinPaths.installTarget(forType: "balloon", directory: balloonDirectory)
        try fm.createDirectory(at: balloonTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ZipUtil.secureCopyTree(from: srcDir, to: balloonTarget)
        log.info("bundled balloon installed to: \(balloonTarget.path,)")
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// SSP 2.9.00 の `*.source.directory` は NAR ルート相対で `/` と `\` を許容する。
    private func attachmentSource(in root: URL, source: String?, directory: String,
                                  typeDirectory: String, prefersTypeDirectory: Bool = false) -> URL? {
        let source = source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = (source.isEmpty ? directory : source).replacingOccurrences(of: "\\", with: "/")
        guard isSafeRelativePath(name) else { return nil }
        let direct = root.appendingPathComponent(name, isDirectory: true)
        let nested = root.appendingPathComponent(typeDirectory, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        let candidates = prefersTypeDirectory && source.isEmpty ? [nested, direct] : [direct, nested]
        let resolvedRoot = root.resolvingSymlinksInPath()
        return candidates.first { candidate in
            isDirectory(candidate) && isWithinRoot(candidate.resolvingSymlinksInPath(), root: resolvedRoot)
        }
    }

    /// type=ghost / type=shell に同梱された付属コンポーネント（*.directory 系）を汎用的に展開する。
    /// UKADOC install.txt 仕様（https://ssp.shillest.net/ukadoc/manual/descript_install.html）:
    /// `*.directory` は type=ghost / type=shell の場合のみ設定可能で、
    /// balloon / headline / plugin / calendar.skin / calendar.plugin を同時インストールする。
    /// step 8（installBundledBalloon）で処理済みの type=ghost + balloon（単一・先頭）はスキップする。
    private func installAttachedComponents(fromExtract extractRoot: URL, manifest: InstallManifest) throws {
        let typeLower = manifest.type.lowercased()
        // UKADOC: *.directory は type=ghost / type=shell の場合のみ有効。
        guard typeLower == "ghost" || typeLower == "shell" else { return }
        guard !manifest.attachedComponents.isEmpty else { return }

        let ghostBalloonDir = manifest.balloonDirectory?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        for component in manifest.attachedComponents {
            // step 8 で installBundledBalloon が処理した対象と同一ならスキップ（二重展開回避）。
            // 対象: type=ghost + (数字なし) balloon + directory が balloonDirectory と一致。
            if typeLower == "ghost",
               component.type == "balloon",
               component.kindToken.lowercased() == "balloon",
               !ghostBalloonDir.isEmpty,
               component.directory == ghostBalloonDir {
                continue
            }
            try installAttachedComponent(fromExtract: extractRoot, component: component)
        }
    }

    /// 付属コンポーネント単体を展開する。
    /// ソースディレクトリ解決（UKADOC manual_install.html の構成例に基づく）:
    ///   1. `<root>/<source.directory>` （未指定なら `<directory>`）
    ///   2. `<root>/<type-prefix>/<source.directory>` （installBundledBalloon 互換フォールバック）
    private func installAttachedComponent(fromExtract extractRoot: URL, component: AttachedComponent) throws {
        let fm = FileManager.default

        // OurinPaths.installTarget が受理する type へ正規化。
        // UKADOC の *.directory の * 部分は calendar.skin（ドット区切り）だが、
        // OurinPaths.installTarget は calendar/skin（スラッシュ）を受理するためドット→スラッシュへ変換。
        let targetType = component.type.replacingOccurrences(of: ".", with: "/")

        // ソース候補:
        //   UKADOC manual_install.html では同梱物はアーカイブルート直下に置かれるのが標準。
        //   一部慣行（installBundledBalloon 互換）で <root>/<type-prefix>/<source> もフォールバック候補に入れる。
        let typePrefix = component.type.split(separator: ".").first.map(String.init)?.lowercased()
            ?? component.type.lowercased()
        guard let srcDir = attachmentSource(in: extractRoot, source: component.sourceDirectory,
                                            directory: component.directory, typeDirectory: typePrefix) else {
            throw Error.attachedComponentSourceNotFound(component.type)
        }

        let target = try OurinPaths.installTarget(forType: targetType, directory: component.directory)

        // *.refresh,1 なら設置先をクリア（refreshundeletemask 適用）
        if component.refresh, FileManager.default.fileExists(atPath: target.path) {
            try refreshTarget(at: target, keepingMasks: component.refreshUndeleteMask)
        }

        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ZipUtil.secureCopyTree(from: srcDir, to: target)
        log.info("attached component installed: \(component.type,) -> \(target.path,)")
    }

    /// updates2.dau / updates.txt / update.txt を順に解決して更新候補 URL を返す。
    /// 既存呼び出しとの互換性のために残し、MD5などの詳細情報は捨てる。
    func checkUpdates(homeURLString: String, completion: @escaping (Result<[URL], Swift.Error>) -> Void) {
        checkUpdateEntries(homeURLString: homeURLString) { result in
            completion(result.map { $0.map(\.url) })
        }
    }

    /// 更新記述子を解析し、URLと期待MD5を保持したまま返す。
    func checkUpdateEntries(homeURLString: String,
                            completion: @escaping (Result<[UpdateDescriptorEntry], Swift.Error>) -> Void) {
        let base: URL
        if let parsed = URL(string: homeURLString) {
            base = parsed
        } else {
            completion(.failure(Error.updateDescriptorNotFound))
            return
        }

        let baseWithSlash: String = homeURLString.hasSuffix("/") ? homeURLString : "\(homeURLString)/"
        let candidates = ["updates2.dau", "updates.txt", "update.txt"].compactMap { URL(string: "\(baseWithSlash)\($0)") }
        fetchUpdateDescriptor(from: candidates, baseURL: URL(string: baseWithSlash) ?? base, completion: completion)
    }

    /// 更新記述子で列挙されたファイルを実ダウンロードし設置先へ適用する。
    /// - `.nar`/`.zip` は `install(fromNar:)` でパッケージ展開（install.txt に従う）。
    /// - それ以外は `homeURLString` を基準にした相対パスで `targetRoot` 配下へ保存（増分更新）。
    /// - Parameters:
    ///   - entries: ダウンロード対象 URL（checkUpdates の結果）
    ///   - homeURLString: 相対パス算出の基準（ゴーストの homeurl）
    ///   - targetRoot: 増分ファイルの設置先ルート（通常はゴーストのルート URL）
    ///   - apply: false の場合はダウンロードと検証だけを行い、設置先を変更しない
    ///   - completion: 適用できたファイル名（lastPathComponent）の配列を返す
    func downloadAndApply(entries: [URL], homeURLString: String, targetRoot: URL,
                          apply: Bool = true,
                          completion: @escaping (Result<[String], Swift.Error>) -> Void) {
        let baseWithSlash = homeURLString.hasSuffix("/") ? homeURLString : "\(homeURLString)/"
        let detailedEntries = entries.map { entry in
            let relativePath: String?
            if entry.absoluteString.hasPrefix(baseWithSlash) {
                relativePath = String(entry.absoluteString.dropFirst(baseWithSlash.count))
            } else {
                relativePath = nil
            }
            return UpdateDescriptorEntry(url: entry, relativePath: relativePath)
        }
        downloadAndApply(entries: detailedEntries, homeURLString: homeURLString, targetRoot: targetRoot,
                         onMD5Compare: nil, apply: apply, completion: completion)
    }

    /// 更新記述子で列挙されたファイルをMD5検証後に実ダウンロードし、設置先へ適用する。
    func downloadAndApply(entries: [UpdateDescriptorEntry], homeURLString: String, targetRoot: URL,
                          onMD5Compare: ((UpdateMD5Comparison) -> Void)?,
                          apply: Bool = true,
                          completion: @escaping (Result<[String], Swift.Error>) -> Void) {
        guard !entries.isEmpty else {
            applyRemoteDeleteInstructions(homeURLString: homeURLString, targetRoot: targetRoot, apply: apply,
                                          completion: completion)
            return
        }
        let baseWithSlash = homeURLString.hasSuffix("/") ? homeURLString : "\(homeURLString)/"
        let group = DispatchGroup()
        let lock = NSLock()
        var applied: [String] = []
        var failures: [String] = []
        var firstFailure: Swift.Error?

        func recordFailure(_ filename: String, error: Swift.Error) {
            lock.lock()
            failures.append(filename)
            if firstFailure == nil { firstFailure = error }
            lock.unlock()
        }

        for entry in entries {
            group.enter()
            session.downloadTask(with: entry.url) { [self] local, response, error in
                defer { group.leave() }
                if let error {
                    self.log.warning("update download failed: \(String(describing: error),) url=\(entry.url.absoluteString,)")
                    recordFailure(entry.filename, error: Error.updateDownloadFailed(entry.filename))
                    return
                }
                guard let local else {
                    self.log.warning("update download returned no file url=\(entry.url.absoluteString,)")
                    recordFailure(entry.filename, error: Error.updateDownloadFailed(entry.filename))
                    return
                }
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
                guard (200..<300).contains(statusCode) else {
                    self.log.warning("update download failed status=\(statusCode,) url=\(entry.url.absoluteString,)")
                    recordFailure(entry.filename, error: Error.updateDownloadFailed(entry.filename))
                    return
                }
                if let expectedMD5 = entry.expectedMD5 {
                    do {
                        let downloadedMD5 = try UpdateMD5.hexDigest(ofFile: local)
                        let comparison = UpdateMD5Comparison(
                            filename: entry.filename,
                            correctMD5: expectedMD5,
                            downloadedMD5: downloadedMD5
                        )
                        onMD5Compare?(comparison)
                        guard comparison.matches else {
                            self.log.warning("update MD5 mismatch expected=\(expectedMD5,) actual=\(downloadedMD5,) file=\(entry.filename,)")
                            recordFailure(entry.filename, error: Error.updateMD5Mismatch(entry.filename))
                            return
                        }
                    } catch {
                        self.log.warning("update MD5 calculation failed: \(String(describing: error),) file=\(entry.filename,)")
                        recordFailure(entry.filename, error: Error.updateMD5Mismatch(entry.filename))
                        return
                    }
                }
                if !apply {
                    // testonly: 実体はダウンロード・検証するが、設置先は変更しない。
                    try? FileManager.default.removeItem(at: local)
                    lock.lock(); applied.append(entry.filename); lock.unlock()
                    return
                }
                let ext = entry.url.pathExtension.lowercased()
                do {
                    if ext == "nar" || ext == "zip" {
                        // パッケージ更新: 一時ファイルへ拡張子付きでコピーしてから install
                        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                            .appendingPathComponent("OurinUpd_\(UUID().uuidString).\(ext)")
                        try? FileManager.default.removeItem(at: tmp)
                        try FileManager.default.moveItem(at: local, to: tmp)
                        defer { try? FileManager.default.removeItem(at: tmp) }
                        _ = try self.install(fromNar: tmp)
                    } else {
                        // 増分ファイル更新: homeurl 基準の相対パスへ保存
                        try self.applyIncrementalFile(downloaded: local, entry: entry,
                                                      baseWithSlash: baseWithSlash, targetRoot: targetRoot)
                    }
                    lock.lock(); applied.append(entry.filename); lock.unlock()
                } catch {
                    self.log.warning("update apply failed: \(String(describing: error),) url=\(entry.url.absoluteString,)")
                    recordFailure(entry.filename, error: Error.updateDownloadFailed(entry.filename))
                    return
                }
            }.resume()
        }
        group.notify(queue: .global()) {
            lock.lock()
            let appliedResult = applied
            let failedResult = failures
            let errorResult = firstFailure
            lock.unlock()
            if let errorResult {
                completion(.failure(errorResult))
                return
            }
            if let firstFailure = failedResult.first {
                completion(.failure(Error.updateDownloadFailed(firstFailure)))
                return
            }
            self.applyRemoteDeleteInstructions(homeURLString: homeURLString, targetRoot: targetRoot, apply: apply) { result in
                switch result {
                case .success(let deleted):
                    completion(.success(appliedResult + deleted))
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    /// ベースウェア更新用に、ダウンロードした増分ファイルを実行中の .app ではなく
    /// 完全コピー済みのステージング .app へ適用する。NAR/ZIP はゴースト用の
    /// install.txt を伴うパッケージなので、ベースウェア更新では受け付けない。
    func downloadAndStage(entries: [UpdateDescriptorEntry], homeURLString: String, targetRoot: URL,
                          onMD5Compare: ((UpdateMD5Comparison) -> Void)? = nil,
                          completion: @escaping (Result<[String], Swift.Error>) -> Void) {
        guard !entries.isEmpty else { completion(.success([])); return }
        let baseWithSlash = homeURLString.hasSuffix("/") ? homeURLString : "\(homeURLString)/"
        let group = DispatchGroup()
        let lock = NSLock()
        var applied: [String] = []
        var failures: [String] = []
        var firstFailure: Swift.Error?

        func recordFailure(_ filename: String, error: Swift.Error) {
            lock.lock()
            failures.append(filename)
            if firstFailure == nil { firstFailure = error }
            lock.unlock()
        }

        for entry in entries {
            group.enter()
            session.downloadTask(with: entry.url) { [self] local, response, error in
                defer { group.leave() }
                if let error {
                    self.log.warning("baseware update download failed: \(String(describing: error),) url=\(entry.url.absoluteString,)")
                    recordFailure(entry.filename, error: Error.updateDownloadFailed(entry.filename))
                    return
                }
                guard let local else {
                    recordFailure(entry.filename, error: Error.updateDownloadFailed(entry.filename))
                    return
                }
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
                guard (200..<300).contains(statusCode) else {
                    recordFailure(entry.filename, error: Error.updateDownloadFailed(entry.filename))
                    return
                }
                if let expectedMD5 = entry.expectedMD5 {
                    do {
                        let downloadedMD5 = try UpdateMD5.hexDigest(ofFile: local)
                        let comparison = UpdateMD5Comparison(
                            filename: entry.filename,
                            correctMD5: expectedMD5,
                            downloadedMD5: downloadedMD5
                        )
                        onMD5Compare?(comparison)
                        guard comparison.matches else {
                            recordFailure(entry.filename, error: Error.updateMD5Mismatch(entry.filename))
                            return
                        }
                    } catch {
                        recordFailure(entry.filename, error: Error.updateMD5Mismatch(entry.filename))
                        return
                    }
                }
                guard entry.url.pathExtension.lowercased() != "nar",
                      entry.url.pathExtension.lowercased() != "zip" else {
                    recordFailure(entry.filename, error: Error.basewareArchiveUnsupported(entry.filename))
                    return
                }
                do {
                    try self.applyIncrementalFile(downloaded: local, entry: entry,
                                                  baseWithSlash: baseWithSlash, targetRoot: targetRoot,
                                                  preserveExistingPermissions: true)
                    lock.lock(); applied.append(entry.filename); lock.unlock()
                } catch {
                    self.log.warning("baseware update staging failed: \(String(describing: error),) file=\(entry.filename,)")
                    recordFailure(entry.filename, error: error)
                }
            }.resume()
        }
        group.notify(queue: .global()) {
            lock.lock()
            let appliedResult = applied
            let failedResult = failures
            let errorResult = firstFailure
            lock.unlock()
            if let errorResult {
                completion(.failure(errorResult))
            } else if let firstFailure = failedResult.first {
                completion(.failure(Error.updateDownloadFailed(firstFailure)))
            } else {
                completion(.success(appliedResult))
            }
        }
    }

    /// 増分更新ファイルを homeurl 基準の相対パスで targetRoot 配下へ保存する（パストラバーサル防止つき）。
    private func applyIncrementalFile(downloaded: URL, entry: UpdateDescriptorEntry,
                                      baseWithSlash: String, targetRoot: URL,
                                      preserveExistingPermissions: Bool = false) throws {
        var relative = entry.relativePath
        if relative.isEmpty || relative == entry.url.lastPathComponent {
            if entry.url.absoluteString.hasPrefix(baseWithSlash) {
                relative = String(entry.url.absoluteString.dropFirst(baseWithSlash.count))
            }
        } else if relative.hasPrefix(baseWithSlash) {
            relative = String(relative.dropFirst(baseWithSlash.count))
        } else {
            relative = entry.relativePath
        }
        relative = (relative.removingPercentEncoding ?? relative)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard isSafeRelativePath(relative) else {
            throw Error.invalidDeletePath(relative)
        }
        let lexicalDest = targetRoot.appendingPathComponent(relative)
        let parent = lexicalDest.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let rootResolved = targetRoot.resolvingSymlinksInPath().standardizedFileURL
        guard isWithinRoot(parent, root: rootResolved) else {
            throw Error.zipSlipDetected(lexicalDest.path)
        }
        let dest = parent.appendingPathComponent(lexicalDest.lastPathComponent)
        let resolved = dest.resolvingSymlinksInPath().standardizedFileURL
        guard isWithinRoot(resolved, root: rootResolved) else {
            throw Error.zipSlipDetected(dest.path)
        }
        if preserveExistingPermissions {
            let permissions: NSNumber
            if let attributes = try? FileManager.default.attributesOfItem(atPath: dest.path),
               let existing = attributes[.posixPermissions] as? NSNumber {
                permissions = existing
            } else {
                let isExecutable = dest.path.contains("/Contents/MacOS/") ||
                    dest.path.contains("/Contents/XPCServices/")
                permissions = NSNumber(value: isExecutable ? 0o755 : 0o644)
            }
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: downloaded.path)
        }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.moveItem(at: downloaded, to: dest)
    }

    /// ネットワーク更新先にある delete.txt を取得し、targetRoot からの相対パスを削除する。
    /// delete.txt が無いサーバーは正常系（更新対象が無い）として扱う。
    func applyRemoteDeleteInstructions(homeURLString: String, targetRoot: URL, apply: Bool = true,
                                       completion: @escaping (Result<[String], Swift.Error>) -> Void) {
        let baseWithSlash = homeURLString.hasSuffix("/") ? homeURLString : "\(homeURLString)/"
        guard let baseURL = URL(string: baseWithSlash), baseURL.scheme != nil,
              let deleteURL = URL(string: "delete.txt", relativeTo: baseURL)?.absoluteURL else {
            completion(.failure(Error.updateDownloadFailed("delete.txt")))
            return
        }
        session.dataTask(with: deleteURL) { [self] data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if statusCode == 404 || statusCode == 410 {
                completion(.success([]))
                return
            }
            guard let data, error == nil, (200..<300).contains(statusCode) else {
                completion(.failure(Error.updateDownloadFailed("delete.txt")))
                return
            }
            do {
                let paths = try parseDeleteInstructions(data: data)
                guard apply else {
                    completion(.success(paths))
                    return
                }
                completion(.success(try removeRelativePaths(paths, from: targetRoot)))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    private func fetchUpdateDescriptor(from candidates: [URL], baseURL: URL,
                                       completion: @escaping (Result<[UpdateDescriptorEntry], Swift.Error>) -> Void) {
        guard let current = candidates.first else {
            completion(.failure(Error.updateDescriptorNotFound))
            return
        }
        session.dataTask(with: current) { data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let data, error == nil, (200..<300).contains(statusCode) {
                guard let text = TextEncodingDetector.decode(data) else {
                    completion(.failure(Error.updateDescriptorDecodeFailed))
                    return
                }
                guard UpdateDescriptorParser.isValidDescriptor(text, baseURL: baseURL, requireMD5: true) else {
                    completion(.failure(Error.updateDescriptorInvalid))
                    return
                }
                let entries = UpdateDescriptorParser.parseEntries(text, baseURL: baseURL, requireMD5: true)
                completion(.success(entries))
                return
            }
            self.fetchUpdateDescriptor(from: Array(candidates.dropFirst()), baseURL: baseURL, completion: completion)
        }.resume()
    }

    private func applyDeleteInstructions(from extractedRoot: URL, to installTarget: URL) throws {
        let deleteTxt = extractedRoot.appendingPathComponent("delete.txt")
        guard FileManager.default.fileExists(atPath: deleteTxt.path) else { return }

        let paths = try parseDeleteInstructions(data: Data(contentsOf: deleteTxt))
        _ = try removeRelativePaths(paths, from: installTarget)
    }

    private func parseDeleteInstructions(data: Data) throws -> [String] {
        guard let text = TextEncodingDetector.decode(data) else {
            throw Error.deleteInstructionDecodeFailed
        }
        var paths: [String] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        for raw in lines {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.first == "\u{FEFF}" { line.removeFirst() }
            guard !line.isEmpty, !line.hasPrefix(";"), !line.hasPrefix("#") else { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("charset,") || lower.hasPrefix("charset:") { continue }
            let normalized = line.replacingOccurrences(of: "\\", with: "/")
            guard isSafeRelativePath(normalized) else {
                throw Error.invalidDeletePath(line)
            }
            paths.append(normalized.split(separator: "/").joined(separator: "/"))
        }
        return paths
    }

    private func removeRelativePaths(_ paths: [String], from root: URL) throws -> [String] {
        let rootResolved = root.resolvingSymlinksInPath().standardizedFileURL
        var removed: [String] = []
        let fm = FileManager.default
        for path in paths {
            let lexical = root.appendingPathComponent(path)
            let parent = lexical.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            guard isWithinRoot(parent, root: rootResolved) else {
                throw Error.invalidDeletePath(path)
            }
            let target = parent.appendingPathComponent(lexical.lastPathComponent)
            let resolved = target.resolvingSymlinksInPath().standardizedFileURL
            guard isWithinRoot(resolved, root: rootResolved) else {
                throw Error.invalidDeletePath(path)
            }
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
                removed.append(path)
            }
        }
        return removed
    }

    private func isSafeRelativePath(_ path: String) -> Bool {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty,
              !normalized.hasPrefix("/"),
              !normalized.hasPrefix("\\"),
              !normalized.contains("\0") else { return false }
        let components = normalized.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return false }
        return !components.contains { component in
            component == "." || component == ".." || component.contains(":")
        }
    }

    private func isWithinRoot(_ candidate: URL, root: URL) -> Bool {
        let candidatePath = candidate.path
        let rootPath = root.path.hasSuffix("/") ? String(root.path.dropLast()) : root.path
        return candidatePath == rootPath || candidatePath.hasPrefix(rootPath + "/")
    }
}
