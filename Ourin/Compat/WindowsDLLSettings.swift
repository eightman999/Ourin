import AppKit
import CryptoKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

/// Only the settings UI writes this list. No DLL is loaded during inspection.
enum WindowsDLLPermissions {
    typealias Entry = WindowsDLLConfiguration.Entry
    typealias Role = WindowsDLLConfiguration.Role
    typealias Resource = WindowsDLLConfiguration.Resource
    private typealias Snapshot = (path: String, digest: Data, bytes: Data)
    static let extensions = ["txt", "dic", "aym", "uka", "kis", "cfg", "ini"]
    private static let key = "Ourin.WindowsDLLPermissions.v1"
    private static let limit = 256 * 1024 * 1024
    private static let lock = NSLock()

    enum Problem: String, Error {
        case path = "ローカルの DLL を選んでください。リンク経由の指定はできません。"
        case size = "空のファイルと 256 MiB を超えるファイルは登録できません。"
        case unreadable = "DLL を読み取れません。保存場所とアクセス権を確認してください。"
        case incompatible = "x86 または x64 の伺か用 DLL として認識できません。"
        case changed = "ファイルが変更されました。再確認してください。"
        case resourcePath = "DLL と同じフォルダかその下にある辞書を指定してください。リンク、隠しファイル、重複名は使用できません。"
        case resourceSize = "辞書は 1 件 8 MiB 以下、128 件・合計 32 MiB までです。"
        case resourceRead = "辞書を読み取れません。保存場所とアクセス権を確認してください。"
        case resourceType = "辞書にはテキスト形式の txt・dic・aym・uka・kis・cfg・ini だけを指定できます。"
        case saveResources = "専用保存には対応する栞と辞書が必要です。辞書を追加し、セーブと同名のファイルを外すか、専用保存をオフにしてください。"
        case pluginDatabase = "仮想 DB 名には半角英数字で始まる英数字・_・- の 1〜64 文字と .db を指定してください。DB 名やその -journal・-shm・-wal と同名の辞書やフォルダ、依存 DLL は併用できません。"
        case missingSaveUnload = "この栞には専用セーブを確定する終了関数（unload または multi_unload）がありません。"
        case missingSaveLoad = "この栞には専用セーブを読み込む起動関数（load または loadu）がありません。"
        case missingDatabaseUnload = "この DLL には専用 DB の保存を確定する終了関数（unload または multi_unload）がありません。"
        case dependencyPath = "本体 DLL と同じフォルダかその下の DLL を選んでください。相対パスは半角英数字・_・-・. と区切りの / で 128 文字まで。システム名・同名の重複・リンクは使えません。"
        case dependencySize = "依存 DLL は 1 件 32 MiB、合計 64 MiB・8 件までです。"
        case dependencyImage = "依存 DLL は本体と同じ CPU 用を選び、ネイティブ同士か .NET の IL 専用同士で組み合わせてください。"
        case managedOptions = ".NET では辞書・専用セーブ・ネイティブ DLL 用の許可は利用できません。依存 DLL は .NET 用として改めて選択してください。"
        case storage = "許可リストを保存できませんでした。"
    }

    static func explanation(_ error: Error) -> String {
        guard let limitation = error as? PEImageInfo.EmulatorLimitation else {
            return (error as? Problem)?.rawValue ?? "DLL を確認できませんでした。"
        }
        let reason: String
        switch limitation {
        case .writableExecutable: reason = "UPX 圧縮版などで使われる、実行と書き込みの両方が可能な領域があります。"
        case .clr: reason = ".NET 限定インタープリターで扱える IL 専用 DLL として認識できません。"
        case .staticTLS: reason = "静的 TLS の構成が対応範囲外です。ネイティブ DLL で、初期データとゼロ領域の合計は 1 MiB までです。"
        case .delayedImports: reason = "遅延インポート表が対応範囲外です。未バインドの RVA 形式に限り、許可した DLL と対応 API を起動前に解決します。"
        case .tableSize: reason = "PE のセクション数またはテーブルの件数が対応範囲外です。"
        case .invalidName: reason = "PE の関数名またはライブラリ名を正しく読み取れません。"
        case .invalidImage: reason = "PE ヘッダやセクションの構成に問題があります。"
        }
        return reason + "この DLL は同梱ヘルパーで実行できません。内蔵の栞に対応するゴーストは、DLL を許可せずに起動してください。"
    }

    private static func available(_ defaults: UserDefaults) -> Bool {
        defaults !== UserDefaults.standard || !GhostManager.isRunningUnderTests
    }

    private static func compatibleOptions(_ entry: Entry) -> Bool {
        guard entry.validEmulatorOptions else { return false }
        guard let dependencies = entry.dependencies else { return true }
        guard dependencies.count <= 8,
              (try? validateDependencies(dependencies.map(\.path), for: URL(fileURLWithPath: entry.path))) != nil
        else { return false }
        return dependencies.allSatisfy { $0.sha256.utf8.count == 64 && $0.sha256.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        } }
    }

    static func entries(in defaults: UserDefaults = .standard) -> [Entry] {
        guard available(defaults), let data = defaults.data(forKey: key),
              let rows = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return rows.filter {
            $0.path.hasPrefix("/") && !$0.path.contains("\0") && $0.path.lowercased().hasSuffix(".dll") &&
            $0.sha256.utf8.count == 64 && $0.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
            ($0.role == .shiori || $0.preferWindows != true) && compatibleOptions($0)
        }.map(\.normalized)
    }

    /// Read a bounded snapshot from one descriptor. Do not map a mutable file
    /// into the app, or follow symlinks even when a parent directory changes.
    static func snapshot(_ url: URL) throws -> Data {
        try readDLL(url, remaining: nil).bytes
    }

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private static func readDLL(_ url: URL, remaining: Int?) throws -> (bytes: Data, identity: FileIdentity) {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.pathExtension.lowercased() == "dll", !url.path.contains("\0"),
              let path = UkagakaModuleABI.physicalPath(for: url),
              url.path.caseInsensitiveCompare(path) == .orderedSame else { throw Problem.path }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Problem.unreadable }
        defer { Darwin.close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Problem.path }
        if let remaining {
            guard info.st_size > 0, info.st_size <= min(remaining, 32 * 1024 * 1024) else { throw Problem.dependencySize }
        } else {
            guard info.st_size > 0, info.st_size <= limit else { throw Problem.size }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try? handle.read(upToCount: Int(info.st_size) + 1),
              bytes.count == info.st_size else { throw Problem.unreadable }
        return (bytes, FileIdentity(device: info.st_dev, inode: info.st_ino))
    }

    /// Direct children or descendants only. Do not standardize away dot components.
    static func resourcePaths(_ selected: [URL], for dll: URL) throws -> [String] {
        let prefix = dll.deletingLastPathComponent().path + "/"
        let paths = try selected.map { item -> String in
            guard item.isFileURL, item.host == nil || item.host == "" || item.host == "localhost",
                  item.path.hasPrefix(prefix) else { throw Problem.resourcePath }
            return String(item.path.dropFirst(prefix.count))
        }
        try validateNames(paths)
        return paths
    }

    private static func validateNames(_ paths: [String]) throws {
        guard paths.count <= 128 else { throw Problem.resourceSize }
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\:*?<>\"|"))
        var names = Set<String>()
        for path in paths {
            let parts = path.components(separatedBy: "/")
            guard !path.isEmpty, path.utf8.count <= 512,
                  path.rangeOfCharacter(from: invalid) == nil,
                  parts.allSatisfy({ !$0.isEmpty && $0.utf8.first != 46 && $0.utf8.last != 46 &&
                      $0.last?.isWhitespace == false }),
                  names.insert(path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))).inserted
            else { throw Problem.resourcePath }
            let ext = (path as NSString).pathExtension
            guard ext.utf8.allSatisfy({ $0 < 128 }), extensions.contains(ext.lowercased()) else {
                throw Problem.resourceType
            }
        }
    }

    /// Reject binary payloads renamed to a dictionary extension. The original
    /// bytes (including CP932 and BOMs) are delivered, never a transcoded copy.
    private static func isText(_ bytes: Data) -> Bool {
        if bytes.isEmpty { return true }
        if bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff]) {
            guard bytes.count.isMultiple(of: 2), let text = String(data: bytes, encoding: .utf16) else { return false }
            return !text.utf8.contains(0)
        }
        // SOH/STX separate UKADOC fields and groups. SATORI dictionaries
        // also use ENQ as a function argument delimiter.
        guard !bytes.withUnsafeBytes({ (raw: UnsafeRawBufferPointer) in
            raw.contains {
                switch $0 {
                case 1, 2, 5, 9, 10, 12, 13, 32...: return false
                default: return true
                }
            }
        }) else { return false }
        let cp932 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringConvertWindowsCodepageToEncoding(932)
        ))
        return [String.Encoding.utf8, cp932, .japaneseEUC].contains { String(data: bytes, encoding: $0) != nil }
    }

    private static func readResource(_ path: String, root: Int32, remaining: Int) throws -> Data {
        var directory = root
        defer { if directory != root { Darwin.close(directory) } }
        let parts = path.components(separatedBy: "/")
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        var info = stat()
        for part in parts.dropLast() {
            let next = openat(directory, part, flags | O_DIRECTORY)
            guard next >= 0 else { throw Problem.resourcePath }
            if directory != root { Darwin.close(directory) }
            directory = next
            guard fstat(directory, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) == 0 else {
                throw Problem.resourcePath
            }
        }
        guard let filename = parts.last else { throw Problem.resourcePath }
        let fd = openat(directory, filename, flags)
        guard fd >= 0 else { throw Problem.resourceRead }
        defer { Darwin.close(fd) }
        var volume = statfs()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(UF_HIDDEN) == 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Problem.resourcePath }
        guard info.st_size >= 0, info.st_size <= min(remaining, 8 * 1024 * 1024) else { throw Problem.resourceSize }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes: Data
        do { bytes = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data() }
        catch { throw Problem.resourceRead }
        guard bytes.count == info.st_size else { throw Problem.resourceRead }
        guard isText(bytes) else { throw Problem.resourceType }
        return bytes
    }

    private static func snapshots(dll: String, paths: [String]) throws -> [Snapshot] {
        guard !paths.isEmpty else { return [] }
        try validateNames(paths)
        guard dll.hasPrefix("/"), !dll.contains("\0") else { throw Problem.path }
        let url = URL(fileURLWithPath: dll)
        guard url.pathExtension.lowercased() == "dll",
              UkagakaModuleABI.physicalPath(for: url) == dll else { throw Problem.path }
        let root = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard root >= 0 else { throw Problem.resourcePath }
        defer { Darwin.close(root) }
        var remaining = 32 * 1024 * 1024
        return try paths.map { path in
            let bytes = try readResource(path, root: root, remaining: remaining)
            remaining -= bytes.count
            return (path, Data(SHA256.hash(data: bytes)), bytes)
        }
    }

    /// Called by the transport before it passes immutable bytes to a guest.
    static func resourceSnapshots(for entry: Entry) throws -> [(path: String, digest: Data, bytes: Data)] {
        guard entry.managed != true || entry.resources == nil else { throw Problem.managedOptions }
        if entry.pluginDatabase != nil && !entry.allowsSaveResources { throw Problem.pluginDatabase }
        let expected = entry.resources ?? []
        let result = try snapshots(dll: entry.path, paths: expected.map(\.path))
        for (snapshot, resource) in zip(result, expected) {
            guard hex(snapshot.digest) == resource.sha256.lowercased() else { throw Problem.changed }
        }
        return result
    }

    private static let systemNames: Set<String> = [
        "kernel32", "kernelbase", "ntdll", "user32", "gdi32", "advapi32", "shell32", "shlwapi",
        "msvcrt", "ucrtbase", "mscoree", "ole32", "oleaut32", "comdlg32", "comctl32", "ws2_32",
        "wininet", "winmm", "version", "crypt32", "imm32"
    ]

    private static func validateDependencies(_ paths: [String], for dll: URL) throws {
        guard paths.count <= 8 else { throw Problem.dependencySize }
        var seen: Set<String> = [dll.lastPathComponent.lowercased()]
        for path in paths {
            let parts = path.components(separatedBy: "/")
            guard path.utf8.count <= 128, let leaf = parts.last,
                  parts.allSatisfy({ part in
                      !part.isEmpty && !part.hasPrefix(".") && !part.hasSuffix(".") && !part.contains("..") &&
                      part.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                          (48...57).contains($0) || $0 == 95 || $0 == 45 || $0 == 46 }
                  })
            else { throw Problem.dependencyPath }
            let name = leaf.lowercased()
            guard name.hasSuffix(".dll"), seen.insert(name).inserted,
                  !systemNames.contains(String(name.dropLast(4))),
                  !name.hasPrefix("api-ms-"), !name.hasPrefix("ext-ms-") else { throw Problem.dependencyPath }
        }
    }

    static func dependencyPaths(_ selected: [URL], for dll: URL) throws -> [String] {
        let prefix = dll.deletingLastPathComponent().path + "/"
        let paths = try selected.map { url -> String in
            guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
                  url.path.hasPrefix(prefix)
            else { throw Problem.dependencyPath }
            return String(url.path.dropFirst(prefix.count))
        }
        try validateDependencies(paths, for: dll)
        return paths
    }

    private static func dependencies(_ paths: [String], for dll: URL, identity: FileIdentity,
                                     owner: PEImageInfo) throws -> [Snapshot] {
        try validateDependencies(paths, for: dll)
        var remaining = 64 * 1024 * 1024
        var seen: Set<FileIdentity> = [identity]
        return try paths.map { path in
            let file = dll.deletingLastPathComponent().appendingPathComponent(path)
            if owner.supportsManagedHost {
                let name = file.lastPathComponent.lowercased()
                guard !["mscorlib.dll", "netstandard.dll", "system.dll", "presentationframework.dll"].contains(name),
                      !name.hasPrefix("system."), !name.hasPrefix("microsoft.") else { throw Problem.dependencyPath }
            }
            let (bytes, id) = try readDLL(file, remaining: remaining)
            guard seen.insert(id).inserted else { throw Problem.dependencyPath }
            guard let image = PEImageInfo.parse(bytes), image.isDLL, image.machine == owner.machine,
                  owner.supportsManagedHost ? image.supportsManagedHost : image.emulatorLimitation == nil
            else { throw Problem.dependencyImage }
            remaining -= bytes.count
            return (path, Data(SHA256.hash(data: bytes)), bytes)
        }
    }

    static func dependencySnapshots(for entry: Entry) throws -> [(path: String, digest: Data, bytes: Data)] {
        guard let expected = entry.dependencies, !expected.isEmpty else { return [] }
        guard entry.validEmulatorOptions, expected.count <= 8, entry.path.hasPrefix("/"), !entry.path.contains("\0")
        else { throw Problem.dependencyPath }
        let url = URL(fileURLWithPath: entry.path)
        let (bytes, identity) = try readDLL(url, remaining: nil)
        guard hex(Data(SHA256.hash(data: bytes))) == entry.sha256.lowercased() else { throw Problem.changed }
        guard let image = PEImageInfo.parse(bytes),
              entry.managed == true ? image.supportsManagedHost : image.supportsWindowsHost && image.emulatorLimitation == nil
        else { throw Problem.incompatible }
        let result = try dependencies(expected.map(\.path), for: url, identity: identity, owner: image)
        for (snapshot, approved) in zip(result, expected) {
            guard hex(snapshot.digest) == approved.sha256.lowercased() else { throw Problem.changed }
        }
        return result
    }

    private static func hex(_ digest: Data) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The helper prefers request even when a complete multi API is present.
    static func stateExportProblem(_ image: PEImageInfo, database: Bool, shiori: Bool) -> Problem? {
        guard database || shiori else { return nil }
        let single = image.exports.contains("request")
        guard image.exports.contains(single ? "unload" : "multi_unload") else {
            return database ? .missingDatabaseUnload : .missingSaveUnload
        }
        // supportsWindowsHost already requires multi_load or multi_loadu for the multi API.
        if shiori && single && !image.exports.contains("load") && !image.exports.contains("loadu") {
            return .missingSaveLoad
        }
        return nil
    }

    static func inspect(_ url: URL, role: Role, resourcePaths: [String] = [],
                        dependencyPaths: [String] = [], requireDatabaseUnload: Bool = false,
                        requirePrivateSaveAPI: Bool = false) throws -> Entry {
        let (bytes, identity) = try readDLL(url, remaining: nil)
        guard let image = PEImageInfo.parse(bytes), image.isDLL else { throw Problem.incompatible }
        if image.supportsManagedHost {
            guard resourcePaths.isEmpty else { throw Problem.managedOptions }
        } else {
            if let limitation = image.emulatorLimitation { throw limitation }
            guard image.supportsWindowsHost else { throw Problem.incompatible }
            if let problem = stateExportProblem(image, database: requireDatabaseUnload, shiori: requirePrivateSaveAPI) {
                throw problem
            }
        }
        let digest = hex(Data(SHA256.hash(data: bytes)))
        guard let physical = UkagakaModuleABI.physicalPath(for: url), physical.caseInsensitiveCompare(url.path) == .orderedSame else { throw Problem.path }
        var entry = Entry(role: role, path: physical, sha256: digest)
        if image.supportsManagedHost { entry.managed = true }
        if !dependencyPaths.isEmpty {
            if image.supportsManagedHost { entry.allowManagedDependencies = true }
            entry.dependencies = try dependencies(dependencyPaths, for: url, identity: identity, owner: image).map {
                Resource(path: $0.path, sha256: hex($0.digest))
            }
        }
        if !resourcePaths.isEmpty {
            entry.resources = try snapshots(dll: entry.path, paths: resourcePaths).map {
                Resource(path: $0.path, sha256: hex($0.digest))
            }
        }
        return entry
    }

    /// Recheck the exact bytes shown in the confirmation, never auto-approve an update.
    static func approve(_ selected: Entry, in defaults: UserDefaults = .standard) throws {
        guard available(defaults) else { throw Problem.storage }
        var verified = try inspect(URL(fileURLWithPath: selected.path), role: selected.role,
                                   requireDatabaseUnload: selected.pluginDatabase != nil && selected.allowsSaveResources,
                                   requirePrivateSaveAPI: selected.privateSaves == true && selected.allowsSaveResources)
        guard verified.sha256 == selected.sha256, verified.path == selected.path else { throw Problem.changed }
        guard (selected.managed == true) == (verified.managed == true) else { throw Problem.changed }
        guard compatibleOptions(selected) else {
            if selected.managed == true { throw Problem.managedOptions }
            if selected.pluginDatabase != nil { throw Problem.pluginDatabase }
            if !selected.allowsSaveResources { throw Problem.saveResources }
            throw Problem.dependencyPath
        }
        if selected.allowGUI == true { verified.allowGUI = true }
        if selected.allowManagedDialog == true { verified.allowManagedDialog = true }
        if selected.allowManagedDependencies == true { verified.allowManagedDependencies = true }
        verified.dependencies = selected.dependencies
        _ = try dependencySnapshots(for: verified)
        verified.resources = selected.resources
        verified.pluginDatabase = selected.canonicalDatabaseName
        if selected.privateSaves == true {
            verified.privateSaves = true
            guard verified.supportsPrivateSaves, verified.allowsSaveResources else { throw Problem.saveResources }
        }
        _ = try resourceSnapshots(for: verified)
        if selected.role == .shiori { verified.preferWindows = selected.preferWindows }
        lock.lock()
        defer { lock.unlock() }
        var rows = entries(in: defaults)
        rows.removeAll { $0.role == verified.role && $0.path == verified.path }
        rows.append(verified)
        try save(rows, in: defaults)
    }

    static func revoke(_ selected: Entry, in defaults: UserDefaults = .standard) throws {
        guard available(defaults) else { throw Problem.storage }
        lock.lock()
        defer { lock.unlock() }
        try save(entries(in: defaults).filter { $0.role != selected.role || $0.path != selected.path }, in: defaults)
    }

    private static func save(_ rows: [Entry], in defaults: UserDefaults) throws {
        guard let data = try? JSONEncoder().encode(rows) else { throw Problem.storage }
        defaults.set(data, forKey: key)
        guard entries(in: defaults) == rows else { throw Problem.storage }
    }
}

private extension WindowsDLLConfiguration.Role {
    var displayName: String {
        switch self {
        case .shiori: return "栞（SHIORI）"
        case .plugin: return "プラグイン（PLUGIN）"
        case .saori: return "SAORI"
        }
    }
}

struct WindowsDLLSettingsView: View {
    private typealias Entry = WindowsDLLConfiguration.Entry
    private typealias Role = WindowsDLLConfiguration.Role
    private let external = ProcessInfo.processInfo.environment["OURIN_WINDOWS_DLL_CONFIG"] != nil
    private let hasHelper = WindowsDLLConfiguration.emulatorURL != nil
    @State private var role: Role = .shiori
    @State private var entries: [Entry] = []
    @State private var matches: [String: Bool] = [:]
    @State private var unsupported: [String: String] = [:]
    @State private var editing: DLLReview?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Windows DLL").font(.title2).bold()
                    Spacer()
                    Button("桜鈴の使い方") { OurinUserGuide.open() }
                }
                Text("Wine を使わず、許可した DLL だけを同梱ヘルパーで実行します。初期状態ではすべて無効です。変更は Ourin の再起動後に反映されます。")
                Text("x86・x64 用 DLL（256 MiB 以下）では辞書・依存 DLL・確認ダイアログを個別に許可できます。.NET（32 MiB 以下）は IL 専用 DLL の一部に対応します。")
                    .foregroundColor(.secondary)
                if external {
                    Text("OURIN_WINDOWS_DLL_CONFIG で指定した設定が優先されるため、このリストは使われません。")
                        .foregroundColor(.orange)
                } else if !hasHelper {
                    Text("同梱ヘルパーが見つからないため、このアプリでは DLL を実行できません。")
                        .foregroundColor(.orange)
                }
                HStack {
                    Picker("用途", selection: $role) {
                        ForEach(Role.allCases, id: \.rawValue) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    .frame(maxWidth: 260)
                    Button("DLL を選択…", action: choose)
                }.disabled(busy || external || !hasHelper)
                Divider()
                HStack {
                    Text("許可リスト").font(.headline)
                    Spacer()
                    if busy { ProgressView().scaleEffect(0.6) }
                    Button("変更を確認", action: refresh).disabled(busy)
                }
                if let message { Text(message).foregroundColor(.red) }
                if entries.isEmpty && !busy {
                    Text("許可した DLL はありません。").foregroundColor(.secondary)
                }
                ForEach(entries.indices, id: \.self) { index in
                    row(entries[index])
                    Divider()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .onAppear { if !busy { refresh() } }
        .sheet(item: $editing) { review in
            DLLApprovalSheet(review: review) { selection in
                editing = nil
                if let selection { update(selection, allow: true) }
                else { refresh() }
            }
        }
    }

    private func row(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(entry.role.displayName + (entry.preferWindows == true ? " · 内蔵の栞より優先" : "")).bold()
            if entry.managed == true {
                Text(".NET 限定インタープリター").font(.caption)
                if entry.allowManagedDialog == true {
                    Text(".NET の確認ダイアログを許可").font(.caption)
                }
            } else if entry.allowGUI == true {
                Text("ダイアログを許可").font(.caption)
            }
            if entry.privateSaves == true {
                Text("Ourin 専用領域にセーブを保存").font(.caption).foregroundColor(.secondary)
            }
            if let database = entry.canonicalDatabaseName {
                Text("専用データベース · \(database)").font(.caption).foregroundColor(.secondary)
            }
            Text(verbatim: entry.path)
            Text(verbatim: "SHA-256  " + entry.sha256).font(.system(.caption, design: .monospaced))
            if let resources = entry.resources, !resources.isEmpty {
                DisclosureGroup("許可した辞書（\(resources.count) 件）") {
                    ForEach(resources, id: \.path) { resource in
                        Text(verbatim: resource.path).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let dependencies = entry.dependencies, !dependencies.isEmpty {
                DisclosureGroup("許可した依存 DLL（\(dependencies.count) 件）") {
                    ForEach(dependencies, id: \.path) { dependency in
                        Text(verbatim: dependency.path + "\nSHA-256  " + dependency.sha256)
                            .font(.system(.caption, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !busy, let reason = unsupported[entry.role.rawValue + entry.path] {
                Text(reason).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if !busy && unsupported[entry.role.rawValue + entry.path] == nil {
                    if let match = matches[entry.role.rawValue + entry.path] {
                        if match {
                            Text("登録時と一致").foregroundColor(.secondary)
                        } else {
                            Text("変更あり · 再許可が必要").foregroundColor(.orange)
                        }
                    } else {
                        Text("DLL または辞書を確認できません").foregroundColor(.orange)
                    }
                }
                Spacer()
                Button("再確認・変更…") {
                    review(URL(fileURLWithPath: entry.path), role: entry.role)
                }.disabled(external || !hasHelper)
                Button("許可を解除") { confirmRemoval(entry) }
            }
            .disabled(busy)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "実行を許可する DLL を選択"
        panel.allowedContentTypes = [UTType(filenameExtension: "dll")].compactMap { $0 }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        let selectedRole = role
        panel.begin { result in
            if result == .OK, let url = panel.url { review(url, role: selectedRole) }
        }
    }

    private func review(_ url: URL, role: Role) {
        let prior = entries.first { $0.path == url.path && $0.role == role }
        editing = DLLReview(url: url, role: role, prior: prior)
    }

    private func confirmRemoval(_ entry: Entry) {
        let alert = NSAlert()
        alert.messageText = "この DLL と関連ファイルの許可を解除しますか？"
        alert.informativeText = "\(entry.path)\n\(entry.role.displayName) · 辞書 \(entry.resources?.count ?? 0) 件 · 依存 DLL \(entry.dependencies?.count ?? 0) 件\n再起動後に適用します。ファイルは削除しません。"
        let resources = (entry.dependencies ?? []) + (entry.resources ?? [])
        if !resources.isEmpty {
            let list = NSScrollView(frame: NSRect(x: 0, y: 0, width: 370, height: 110))
            let text = NSTextView(frame: list.bounds)
            text.isEditable = false
            text.isVerticallyResizable = true
            text.textContainer?.widthTracksTextView = true
            text.string = resources.map(\.path).joined(separator: "\n")
            list.documentView = text
            list.hasVerticalScroller = true
            alert.accessoryView = list
        }
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "許可を解除")
        if alert.runModal() == .alertSecondButtonReturn { update(entry, allow: false) }
    }

    private func update(_ entry: Entry, allow: Bool) {
        perform({
            if allow { try WindowsDLLPermissions.approve(entry) }
            else { try WindowsDLLPermissions.revoke(entry) }
        }) { _ in refresh() }
    }

    private func refresh() {
        perform({
            let rows = WindowsDLLPermissions.entries()
            var status: [String: Bool] = [:]
            var reasons: [String: String] = [:]
            for row in rows {
                let key = row.role.rawValue + row.path
                do {
                    let actual = try WindowsDLLPermissions.inspect(
                        URL(fileURLWithPath: row.path), role: row.role, resourcePaths: row.resources?.map(\.path) ?? [],
                        dependencyPaths: row.dependencies?.map(\.path) ?? [],
                        requireDatabaseUnload: row.pluginDatabase != nil, requirePrivateSaveAPI: row.privateSaves == true
                    )
                    status[key] = actual.sha256 == row.sha256 && (actual.resources ?? []) == (row.resources ?? [])
                        && (actual.dependencies ?? []) == (row.dependencies ?? []) && (actual.managed == true) == (row.managed == true)
                } catch {
                    reasons[key] = WindowsDLLPermissions.explanation(error)
                }
            }
            return (rows, status, reasons)
        }) { snapshot in
            entries = snapshot.0
            matches = snapshot.1
            unsupported = snapshot.2
        }
    }

    private func perform<T>(_ work: @escaping () throws -> T, then finish: @escaping (T) -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                busy = false
                switch result {
                case .success(let value): finish(value)
                case .failure(let error):
                    message = WindowsDLLPermissions.explanation(error)
                }
            }
        }
    }
}

struct DLLReview: Identifiable {
    let id = UUID()
    let url: URL
    let role: WindowsDLLConfiguration.Role
    let prior: WindowsDLLConfiguration.Entry?
}

struct DLLApprovalSheet: View {
    private typealias Permissions = WindowsDLLPermissions
    let review: DLLReview
    let finish: (WindowsDLLConfiguration.Entry?) -> Void
    @State private var paths: [String] = []
    @State private var libraries: [String] = []
    @State private var allowGUI = false
    @State private var allowManagedDialog = false
    @State private var confirmManaged = false
    @State private var candidate: WindowsDLLConfiguration.Entry?
    @State private var prefer = false
    @State private var privateSaves = false
    @State private var useDatabase = false
    @State private var databaseName = ""
    @State private var busy = false
    @State private var problem: String?

    private var usesHanayu: Bool {
        review.role == .saori && review.url.lastPathComponent.lowercased() == "hanayu.dll" && candidate?.managed != true
    }

    private var proposedEntry: WindowsDLLConfiguration.Entry? {
        guard var entry = candidate else { return nil }
        if entry.role == .shiori { entry.preferWindows = prefer }
        if entry.managed == true {
            guard confirmManaged else { return nil }
            if allowManagedDialog { entry.allowManagedDialog = true }
            return entry
        }
        if usesHanayu && (!allowGUI || !libraries.isEmpty) { return nil }
        if allowGUI { entry.allowGUI = true }
        if privateSaves && entry.supportsPrivateSaves { entry.privateSaves = true }
        if useDatabase { entry.pluginDatabase = databaseName }
        return entry.normalized
    }

    private var saveConflict: Bool {
        proposedEntry?.allowsSaveResources == false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("実行の許可 · " + review.role.displayName).font(.title2).bold()
            // Keep the trust warning and actions reachable on smaller displays.
            ScrollView {
                reviewDetails
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 10)
            }
            .frame(height: min(review.role == .shiori ? 455 : 355,
                               max(200, (NSScreen.main?.visibleFrame.height ?? 720) - 260)))
            Text("再起動後に適用します。Ourin は DLL が返すスクリプトを実行する場合があります。入手元と内容を信頼できる場合だけ許可してください。")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if busy { ProgressView().scaleEffect(0.6) }
                Spacer()
                Button("キャンセル") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(review.prior == nil ? "許可" : "再許可") {
                    guard let entry = proposedEntry, !saveConflict else { return }
                    finish(entry)
                }.disabled(busy || problem != nil || proposedEntry == nil || saveConflict)
            }
        }
        .padding(20)
        .frame(width: 570)
        .onAppear {
            prefer = review.prior?.preferWindows == true
            privateSaves = review.prior?.privateSaves == true
            useDatabase = review.prior?.pluginDatabase != nil
            databaseName = review.prior?.canonicalDatabaseName ?? ""
            allowGUI = review.prior?.allowGUI == true
            verify(review.prior?.resources?.map(\.path) ?? [], review.prior?.dependencies?.map(\.path) ?? [])
        }
    }

    private var reviewDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: review.url.path).fixedSize(horizontal: false, vertical: true)
            if let candidate {
                Text(verbatim: "SHA-256  " + candidate.sha256).font(.system(.caption, design: .monospaced))
                if let prior = review.prior, prior.sha256 != candidate.sha256 {
                    Text("DLL の内容が変更されています。").foregroundColor(.orange)
                }
            }
            if review.role == .shiori {
                Toggle("内蔵の栞よりこの DLL を優先する", isOn: $prefer)
                if (candidate ?? review.prior)?.supportsPrivateSaves == true, candidate?.managed != true {
                    Toggle("この栞のセーブをOurin専用領域に残す", isOn: $privateSaves)
                        .disabled(paths.isEmpty && !privateSaves)
                    Text("辞書が必要。元のセーブは読み書きしません。正常終了時に最大4 MiBを保存し、DLLの場所・内容が変わると別の領域を使います。")
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            if candidate?.managed == true {
                Text(".NET 限定インタープリター").font(.headline)
                Text("文字列・バイト配列を使う静的な Request と、IntPtr で要求と長さを渡す一部の形式に対応します。.NET ランタイムは起動しません。辞書・専用セーブは利用できません。")
                    .fixedSize(horizontal: false, vertical: true)
                files(dependency: true).disabled(busy)
                Toggle(".NET 限定インタープリターでの実行を許可する", isOn: $confirmManaged)
                Toggle(".NET の確認ダイアログを許可", isOn: $allowManagedDialog)
                    .disabled(!confirmManaged)
                Text("MessageBox.Show の一部を Mac の画面に表示し、選んだボタンを DLL に返します。1 回の要求につき 1 回まで。操作せずに 30 秒たつと閉じます。")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            } else if candidate != nil || !libraries.isEmpty || !paths.isEmpty {
                nativeOptions
            }
            if let problem {
                Text(problem).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            } else if saveConflict {
                Text(useDatabase ? Permissions.Problem.pluginDatabase.rawValue : Permissions.Problem.saveResources.rawValue)
                    .foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var nativeOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("ダイアログを許可", isOn: $allowGUI)
            if usesHanayu {
                Text("hanayu.dll の代わりに Ourin がグラフを描きます。表示の許可が必要です。辞書で hanayu.txt を選ぶと棒・折れ線・レーダーを指定できます。usetime はこのゴーストの累計使用時間です。依存 DLL はすべて外してください。")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                if !libraries.isEmpty { files(dependency: true) }
            } else {
                Text("Ourin が macOS の確認画面を表示し、選択結果を DLL に渡します。独自の Windows 画面には対応しません。")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                files(dependency: true)
                    .disabled(useDatabase)
                if review.role == .plugin && review.url.lastPathComponent.lowercased() != "shared_value.dll" {
                    Divider()
                    Toggle("このプラグインの専用データベースを保存する", isOn: $useDatabase)
                        .disabled(!libraries.isEmpty && !useDatabase)
                    if useDatabase {
                        TextField("仮想 DB 名（例 mailBox.db）", text: $databaseName)
                            .textFieldStyle(.roundedBorder)
                    }
                    Text("SQLite 3 の DELETE 方式専用です。実ファイルは選びません。DB と一時ジャーナルの合計は 4 MiB までです。ファイルを閉じて正常終了したときに保存します。DLL の場所・内容や DB 名を変えると別の保存先になります。依存 DLL とは併用できません。")
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            files(dependency: false)
        }
        .disabled(busy)
    }

    private func files(dependency: Bool) -> some View {
        let selection = dependency ? libraries : paths
        let previous = dependency ? review.prior?.dependencies : review.prior?.resources
        let current = dependency ? candidate?.dependencies : candidate?.resources
        let label = dependency ? "依存 DLL" : "辞書"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(label)（\(selection.count) 件）").font(.headline)
                Spacer()
                Button("追加…") { chooseFiles(dependency: dependency) }
                Button("すべて外す") { replace([], dependency: dependency) }.disabled(selection.isEmpty)
                Button("再確認") { verify(paths, libraries) }
            }
            Group {
                if dependency && candidate?.managed == true {
                    Text("本体と同じ CPU の IL 専用 DLL を選びます。静的なフィールドや初期化処理のない、署名なしライブラリの公開静的メソッドに対応します。1 件 32 MiB、合計 64 MiB・8 件まで。")
                } else if dependency {
                    Text("本体と同じフォルダかその下にある同じ CPU 用の DLL を選べます。1 件 32 MiB、合計 64 MiB・8 件まで。選んだ DLL の内容も本体に渡し、同じ仮想環境で実行します。")
                } else {
                    Text("同じフォルダかその下の txt・dic・aym・uka・kis・cfg・ini の内容を DLL に渡します。1 件 8 MiB、合計 32 MiB・128 件まで。")
                }
            }
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(selection.indices, id: \.self) { index in
                let path = selection[index]
                let old = previous?.first { $0.path == path }
                let item = current?.first { $0.path == path }
                HStack {
                    Text(verbatim: path).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if let old {
                        if let item {
                            Text(item.sha256 == old.sha256 ? "一致" : "変更あり")
                                .foregroundColor(item.sha256 == old.sha256 ? .secondary : .orange)
                        }
                    } else {
                        Text("追加").foregroundColor(.secondary)
                    }
                    Button("外す") {
                        var remaining = selection
                        remaining.remove(at: index)
                        replace(remaining, dependency: dependency)
                    }
                }
                if dependency, let item {
                    Text(verbatim: "SHA-256  " + item.sha256)
                        .font(.system(.caption, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(previous ?? [], id: \.path) { old in
                if !selection.contains(old.path) {
                    Text(verbatim: "解除予定 · " + old.path).foregroundColor(.secondary)
                }
            }
        }
    }

    private func replace(_ selection: [String], dependency: Bool) {
        if dependency { verify(paths, selection) }
        else { verify(selection, libraries) }
    }

    private func chooseFiles(dependency: Bool) {
        let panel = NSOpenPanel()
        panel.title = dependency ? "実行を許可する依存 DLL を選択" : "DLL に渡す辞書を選択"
        panel.directoryURL = review.url.deletingLastPathComponent()
        panel.allowedContentTypes = (dependency ? ["dll"] : Permissions.extensions).compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK else { return }
        do {
            if dependency {
                let added = try Permissions.dependencyPaths(panel.urls, for: review.url)
                verify(paths, libraries + added)
            } else {
                let added = try Permissions.resourcePaths(panel.urls, for: review.url)
                verify(paths + added, libraries)
            }
        } catch {
            problem = (error as? Permissions.Problem)?.rawValue
        }
    }

    private func verify(_ selection: [String], _ dependencies: [String]) {
        paths = selection
        libraries = dependencies
        confirmManaged = false
        candidate = nil
        problem = nil
        busy = true
        let target = review
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try Permissions.inspect(target.url, role: target.role, resourcePaths: selection, dependencyPaths: dependencies)
            }
            DispatchQueue.main.async {
                busy = false
                switch result {
                case .success(let entry): candidate = entry
                case .failure(let error):
                    problem = Permissions.explanation(error)
                }
            }
        }
    }
}
