import Foundation

/// Windows の PE 形式 DLL のヘッダを読み、CPU 種別・エクスポート・インポート DLL を取り出す。
///
/// macOS から直接ロードできない Windows コードを実行せずに検査する。
struct PEImageInfo: Equatable {
    enum Machine: String {
        case x86, x64, arm64, unknown

        init(rawMachine: UInt16) {
            switch rawMachine {
            case 0x014C: self = .x86
            case 0x8664: self = .x64
            case 0xAA64: self = .arm64
            default: self = .unknown
            }
        }
    }

    /// The portable host deliberately supports a subset of the Windows loader.
    /// A limitation here does not invalidate metadata, a native port or the Wine ABI.
    enum EmulatorLimitation: String, Error, Equatable {
        case writableExecutable, clr, staticTLS, delayedImports
        case invalidImage, tableSize, invalidName
    }

    let machine: Machine
    let isDLL: Bool
    let exports: [String]
    let imports: [String]
    /// 本体に埋め込まれたエンジン名（改名された yaya.dll 等の判定用）。
    let embeddedEngine: PluginEngineKind?
    let emulatorLimitation: EmulatorLimitation?
    /// Structural preflight only. The IL interpreter validates Request and
    /// every instruction before use. No CLR or native entry point is started.
    let supportsManagedHost: Bool

    /// 伺かモジュール共通の ABI（`load` / `unload` / `request`）を備えるか。
    var exportsUkagakaModuleABI: Bool {
        let names = Set(exports.map { $0.lowercased() })
        return names.contains("request") && (names.contains("load") || names.contains("loadu"))
    }

    /// GetProcAddress is case-sensitive. Stateless request-only libraries
    /// and the optional multi-instance ABI are both supported by the host.
    var supportsWindowsHost: Bool {
        guard isDLL, machine == .x86 || machine == .x64 else { return false }
        let names = Set(exports)
        return names.contains("request") || (names.contains("multi_request")
            && names.contains("multi_unload")
            && (names.contains("multi_loadu") || names.contains("multi_load")))
    }

    static func read(from url: URL) -> PEImageInfo? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return parse(data)
    }

    static func parse(_ data: Data) -> PEImageInfo? {
        guard (0x40...256 * 1024 * 1024).contains(data.count) else { return nil }
        let bytes = [UInt8](data)
        func u16(_ offset: Int) -> UInt16? {
            guard offset >= 0, offset + 2 <= bytes.count else { return nil }
            return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        }
        func u32(_ offset: Int) -> UInt32? {
            guard let lo = u16(offset), let hi = u16(offset + 2) else { return nil }
            return UInt32(lo) | UInt32(hi) << 16
        }
        guard bytes.count >= 0x40, bytes[0] == 0x4D, bytes[1] == 0x5A,
              let peOffset = u32(0x3C).map(Int.init),
              u32(peOffset) == 0x0000_4550,
              let rawMachine = u16(peOffset + 4),
              let sectionCount = u16(peOffset + 6).map(Int.init),
              let optionalSize = u16(peOffset + 20).map(Int.init),
              let characteristics = u16(peOffset + 22) else { return nil }
        let optional = peOffset + 24
        guard let magic = u16(optional) else { return nil }
        let directories: Int
        switch magic {
        case 0x10B: directories = optional + 96
        case 0x20B: directories = optional + 112
        default: return nil
        }

        let sectionTable = optional + optionalSize
        guard directories <= sectionTable, sectionTable <= bytes.count,
              let count = u32(directories - 4).map(Int.init) else { return nil }
        let capacity = (sectionTable - directories) / 8
        var limitation: EmulatorLimitation?
        func reject(_ reason: EmulatorLimitation) {
            if limitation == nil { limitation = reason }
        }

        // Match goblin's interpretation: an entry is absent only if both
        // fields are zero. Do not read past NumberOfRvaAndSizes into padding.
        func present(_ index: Int) -> Bool {
            guard index < count, index < capacity else { return false }
            let offset = directories + 8 * index
            return u32(offset) != 0 || u32(offset + 4) != 0
        }
        if !(1...96).contains(sectionCount) || count > 16 { reject(.tableSize) }
        // A dependency can have only DllMain. Ignore absent exports, but do not
        // allow a legacy undeclared export table to authorize a primary module.
        if count > capacity || (count == 0 && capacity > 0 && u32(directories) != 0) ||
            (rawMachine == 0x014c && magic != 0x10b) || (rawMachine == 0x8664 && magic != 0x20b) {
            reject(.invalidImage)
        }

        struct Section {
            let virtualAddress: Int, virtualSize: Int, rawPointer: Int, rawSize: Int
            let flags: UInt32
            var writable: Bool { flags & 0x8000_0000 != 0 }
        }
        var sections: [Section] = []
        for index in 0..<min(sectionCount, 96) {
            let base = sectionTable + index * 40
            guard let vsize = u32(base + 8), let vaddr = u32(base + 12),
                  let rsize = u32(base + 16), let rptr = u32(base + 20),
                  let flags = u32(base + 36) else {
                reject(.invalidImage)
                break
            }
            let size = Int(max(vsize, rsize))
            guard size != 0 else { continue }
            if flags & 0xa000_0000 == 0xa000_0000 { reject(.writableExecutable) }
            if rsize > 0 && Int(rptr) + Int(rsize) > bytes.count { reject(.invalidImage) }
            sections.append(Section(virtualAddress: Int(vaddr), virtualSize: size,
                                    rawPointer: Int(rptr), rawSize: Int(rsize), flags: flags))
        }

        // Never use an arbitrary RVA as an unbounded string or table scan.
        func rawRange(_ rva: UInt32) -> Range<Int>? {
            let rva = Int(rva)
            for section in sections where rva >= section.virtualAddress && rva < section.virtualAddress + section.virtualSize {
                let delta = rva - section.virtualAddress
                let start = section.rawPointer + delta
                let end = min(section.rawPointer + section.rawSize, bytes.count)
                return start < end ? start..<end : nil
            }
            return nil
        }
        // The TLS directory uses an RVA, but its fields are absolute addresses.
        // The helper checks relocated callbacks and import-slot overlaps before execution.
        func validNativeTLS() -> Bool {
            let width = magic == 0x20b ? 8 : 4
            func pointer(_ at: Int) -> UInt64? {
                guard let lo = u32(at) else { return nil }
                if width == 4 { return UInt64(lo) }
                guard let hi = u32(at + 4) else { return nil }
                return UInt64(hi) << 32 | UInt64(lo)
            }
            let entry = directories + 9 * 8
            let ceiling: UInt64 = width == 8 ? 1 << 47 : 1 << 32
            guard !present(14), let rva = u32(entry), rva != 0,
                  let size = u32(entry + 4), Int(size) == width * 4 + 8,
                  let imageSize = u32(optional + 56), (4096...134_217_728).contains(imageSize),
                  rva <= imageSize - size,
                  let base = pointer(optional + (width == 8 ? 24 : 28)),
                  base >= 0x10000, base % 4096 == 0, base <= ceiling - UInt64(imageSize),
                  let range = rawRange(rva), range.count >= Int(size) else { return false }
            let at = range.lowerBound
            guard let start = pointer(at), let end = pointer(at + width), end >= start,
                  let index = pointer(at + 2 * width), index >= base, index != 0,
                  let callbacks = pointer(at + 3 * width),
                  let zero = u32(at + 4 * width), let flags = u32(at + 4 * width + 4),
                  flags & ~0xf0_0000 == 0, flags <= 0xe0_0000 else { return false }
            let length = end - start
            guard length <= 1_048_576, UInt64(zero) <= 1_048_576 - length,
                  index - base <= UInt64(imageSize - 4) else { return false }
            let slot = Int(index - base)
            guard sections.contains(where: { $0.writable && slot >= $0.virtualAddress &&
                slot + 4 <= $0.virtualAddress + $0.virtualSize }) else { return false }
            func backed(_ address: UInt64, _ count: UInt64) -> Bool {
                if address == 0 { return count == 0 }
                guard address >= base, address - base < UInt64(imageSize),
                      address - base + count <= UInt64(imageSize),
                      let raw = rawRange(UInt32(address - base)) else { return false }
                return raw.count >= Int(count)
            }
            return backed(start, length) && (callbacks == 0 || backed(callbacks, UInt64(width)))
        }
        if present(9), !validNativeTLS() { reject(.staticTLS) }

        func nameAt(_ rva: UInt32) -> String? {
            guard let range = rawRange(rva),
                  let end = bytes[range].prefix(1025).firstIndex(of: 0),
                  end > range.lowerBound else { return nil }
            let name = bytes[range.lowerBound..<end]
            guard name.allSatisfy({ (32...126).contains($0) }) else { return nil }
            return String(decoding: name, as: UTF8.self)
        }

        // Preserve metadata inspection for older descriptors which omit the
        // directory count but still provide export/import tables.
        var exports: [String] = []
        if capacity > 0, let exportRVA = u32(directories), exportRVA != 0,
           let table = rawRange(exportRVA), table.count >= 40,
           let nameCount = u32(table.lowerBound + 24),
           let namesRVA = u32(table.lowerBound + 32), let names = rawRange(namesRVA) {
            if nameCount > 4096 || (u32(table.lowerBound + 20) ?? 0) > 4096 { reject(.tableSize) }
            if Int(nameCount) > names.count / 4 { reject(.invalidImage) }
            for index in 0..<min(Int(nameCount), names.count / 4, 4096) {
                guard let nameRVA = u32(names.lowerBound + index * 4), let name = nameAt(nameRVA) else {
                    reject(.invalidName)
                    continue
                }
                exports.append(name)
            }
        }

        var imports: [String] = []
        if capacity > 1, let importRVA = u32(directories + 8), importRVA != 0,
           let table = rawRange(importRVA) {
            // The original imports.count bound did not advance on invalid names.
            for index in 0..<min(table.count / 20, 2049) {
                guard let rva = u32(table.lowerBound + index * 20 + 12), rva != 0 else { break }
                if index >= 2048 { reject(.tableSize); break }
                guard let name = nameAt(rva) else {
                    reject(.invalidName)
                    continue
                }
                if name.utf8.count > 128 { reject(.invalidName) }
                imports.append(name)
            }
        }

        // Only unbound RVA descriptors can be linked eagerly. The emulator
        // checks the relocated targets, approved peers and API names before load.
        func delayLibraries() -> [String]? {
            let width = magic == 0x20b ? 8 : 4
            let flag = UInt64(1) << (width * 8 - 1)
            let directory = directories + 13 * 8
            func section(_ rva: UInt32) -> Section? {
                sections.first { Int(rva) >= $0.virtualAddress && Int(rva) < $0.virtualAddress + $0.virtualSize }
            }
            func metadata(_ rva: UInt32) -> Range<Int>? {
                guard let s = section(rva), s.flags & 0xe000_0000 == 0x4000_0000 else { return nil }
                return rawRange(rva)
            }
            func pointer(_ at: Int) -> UInt64? {
                guard let lo = u32(at) else { return nil }
                if width == 4 { return UInt64(lo) }
                guard let hi = u32(at + 4) else { return nil }
                return UInt64(hi) << 32 | UInt64(lo)
            }
            guard !present(14), let rva = u32(directory), rva % 4 == 0,
                  let size = u32(directory + 4).map(Int.init), (64...2080).contains(size), size % 32 == 0,
                  let table = metadata(rva), size <= table.count,
                  let base = pointer(optional + (width == 8 ? 24 : 28)) else { return nil }
            let end = table.lowerBound + size - 32
            guard bytes[end..<(end + 32)].allSatisfy({ $0 == 0 }) else { return nil }
            var libraries: [String] = [], slots = Set<Int>()
            var total = 0
            // Regular and delay imports share one symbol limit. No pointer in
            // the normal IAT may double as a delayed IAT or a module handle.
            if present(1) {
                guard let normal = u32(directories + 8), let descriptors = rawRange(normal),
                      let length = u32(directories + 12).map(Int.init), length >= 20 else { return nil }
                var terminated = false
                for index in 0..<min(length / 20, descriptors.count / 20, 2049) {
                    let row = descriptors.lowerBound + index * 20
                    guard let name = u32(row + 12) else { return nil }
                    if name == 0 { terminated = true; break }
                    guard let lookup = u32(row), let target = u32(row + 16), target != 0,
                          Int(target) % width == 0, let entries = rawRange(lookup == 0 ? target : lookup)
                    else { return nil }
                    var offset = 0
                    while true {
                        guard offset + width <= entries.count,
                              let value = pointer(entries.lowerBound + offset) else { return nil }
                        if value == 0 { break }
                        total += 1
                        guard total <= 2048, slots.insert(Int(target) + offset).inserted else { return nil }
                        offset += width
                    }
                }
                guard terminated else { return nil }
            }
            for at in stride(from: table.lowerBound, to: end, by: 32) {
                guard u32(at) == 1, bytes[(at + 20)..<(at + 32)].allSatisfy({ $0 == 0 }),
                      let name = u32(at + 4), metadata(name) != nil, let library = nameAt(name),
                      library.utf8.count <= 128, !library.contains(" "),
                      let handle = u32(at + 8), Int(handle) % width == 0,
                      let storage = section(handle), storage.writable,
                      Int(handle) + width <= storage.virtualAddress + storage.virtualSize,
                      slots.insert(Int(handle)).inserted,
                      let iat = u32(at + 12), Int(iat) % width == 0,
                      section(iat)?.writable == true, let addresses = rawRange(iat),
                      let names = u32(at + 16), Int(names) % width == 0,
                      let entries = metadata(names) else { return nil }
                if let initial = rawRange(handle), !bytes[initial].prefix(width).allSatisfy({ $0 == 0 }) { return nil }
                var offset = 0
                while true {
                    guard offset + width <= min(entries.count, addresses.count),
                          let value = pointer(entries.lowerBound + offset),
                          let thunk = pointer(addresses.lowerBound + offset),
                          slots.insert(Int(iat) + offset).inserted else { return nil }
                    if value == 0 {
                        guard offset > 0, thunk == 0 else { return nil }
                        break
                    }
                    total += 1
                    guard total <= 2048, thunk >= base, let code = UInt32(exactly: thunk - base),
                          let target = section(code), target.flags & 0x2000_0000 != 0 else { return nil }
                    if value & flag != 0 {
                        guard (1...65535).contains(value ^ flag) else { return nil }
                    } else {
                        guard let hint = UInt32(exactly: value), hint <= UInt32.max - 2,
                              let range = metadata(hint), range.count > 2,
                              let symbol = nameAt(hint + 2), symbol.utf8.count <= 256,
                              !symbol.contains(" ") else { return nil }
                    }
                    offset += width
                }
                libraries.append(library)
            }
            return libraries
        }
        if present(13) {
            if let delayed = delayLibraries() { imports.append(contentsOf: delayed) }
            else { reject(.delayedImports) }
        }

        func hasManagedTables(_ start: Int, length: Int) -> Bool {
            guard length >= 24, bytes[start + 6] == 0, // compact indices
                  let low = u32(start + 8), let high = u32(start + 12), high >> 13 == 0 else { return false }
            let mask = UInt64(high) << 32 | UInt64(low)
            // Module, MethodDef and Assembly are required. Do not admit P/Invoke.
            let required: UInt64 = 0x1_0000_0041
            guard mask & required == required, 24 + 4 * mask.nonzeroBitCount <= length else { return false }
            var cursor = start + 24
            for table in 0..<45 where mask & (1 << table) != 0 {
                guard let rows = u32(cursor), rows < 2048 else { return false }
                switch table {
                case 0, 32: if rows != 1 { return false }
                case 4: if rows > 128 { return false }
                case 6: if rows == 0 { return false }
                case 28: if rows > 0 { return false }
                default: break
                }
                cursor += 4
            }
            return true
        }
        func hasILMetadata() -> Bool {
            let directory = directories + 14 * 8
            guard present(14), data.count <= 32 * 1024 * 1024, limitation == nil, characteristics & 0x2000 != 0,
                  rawMachine == 0x14c || rawMachine == 0x8664,
                  let rva = u32(directory), let size = u32(directory + 4),
                  let header = rawRange(rva), size >= 72, size <= header.count else { return false }
            let start = header.lowerBound
            guard u32(start) == 72, let flags = u32(start + 16),
                  flags & 0x11 == 1, // COMIMAGE_FLAGS_ILONLY, no native entry point
                  bytes[(start + 40)..<(start + 72)].allSatisfy({ $0 == 0 }),
                  let metadataRVA = u32(start + 8), let metadataSize = u32(start + 12),
                  let metadata = rawRange(metadataRVA), metadataSize >= 20,
                  metadataSize <= metadata.count else { return false }
            let root = metadata.lowerBound
            let end = root + Int(metadataSize)
            guard u32(root) == 0x424a5342, // BSJB
                  let length = u32(root + 12), (1...256).contains(length),
                  root + 20 + Int(length) <= end else { return false }
            var cursor = root + 20 + ((Int(length) + 3) & ~3)
            guard cursor <= end, let streams = u16(cursor - 2), (3...16).contains(streams) else { return false }
            var seen = Set<String>()
            var firstStream = end
            for _ in 0..<streams {
                guard cursor + 9 <= firstStream,
                      let offset = u32(cursor), let length = u32(cursor + 4),
                      Int(offset) + Int(length) <= Int(metadataSize),
                      let terminator = bytes[(cursor + 8)..<min(cursor + 40, firstStream)].firstIndex(of: 0),
                      let name = String(bytes: bytes[(cursor + 8)..<terminator], encoding: .ascii),
                      !name.isEmpty, seen.insert(name).inserted else { return false }
                if name == "#~" {
                    guard hasManagedTables(root + Int(offset), length: Int(length)) else { return false }
                } else if name == "#Strings" || name == "#Blob" {
                    guard length > 0 else { return false }
                }
                firstStream = min(firstStream, root + Int(offset))
                cursor = root + ((terminator - root + 4) & ~3)
                guard cursor <= firstStream else { return false }
            }
            return seen.contains("#Strings") && seen.contains("#Blob")
                && seen.contains("#~")
        }
        let managed = hasILMetadata()
        if present(14) { reject(.clr) }
        return PEImageInfo(
            machine: Machine(rawMachine: rawMachine),
            isDLL: characteristics & 0x2000 != 0,
            exports: exports,
            imports: imports,
            embeddedEngine: embeddedEngine(in: data),
            emulatorLimitation: limitation,
            supportsManagedHost: managed
        )
    }

    /// 本体に残るエンジン固有の文字列で判定する（ファイル名だけに頼らない）。
    private static func embeddedEngine(in data: Data) -> PluginEngineKind? {
        let markers: [(PluginEngineKind, String)] = [
            (.yaya, "YAYA"),
            (.kagari, "KAGARI"),
            (.kagari, "kagari")
        ]
        for (kind, marker) in markers where data.range(of: Data(marker.utf8)) != nil {
            return kind
        }
        return nil
    }
}

/// SSP 形式のプラグインフォルダ（descript.txt + Windows DLL）を、Ourin が読み込める `.plugin` バンドルへ変換する。
///
/// - 本体 DLL が汎用エンジン（YAYA / KAGARI）なら、DLL の隣に `<DLL名>.plugin` を作り、
///   Info.plist の `OurinPluginEngine` で内蔵エンジンを指定する。処理は同梱の辞書・スクリプトがそのまま担う。
/// - 独自のネイティブコード DLL は機械語の変換ができないため変換しない。結果に CPU 種別・エクスポート・
///   インポート DLL を残し、macOS 向けに作り直したモジュール（`.dylib` / `.plugin`）を置けば読み込まれる。
///
/// 元の DLL・descript.txt・辞書には手を加えない。
enum DLLPluginConverter {
    static let formatVersion = 1
    static let engineKey = "OurinPluginEngine"
    static let originalModuleKey = "OurinOriginalModule"

    enum Outcome: Equatable {
        /// 内蔵エンジンで動く `.plugin` を作成した（または作成済みで最新）。
        case converted(bundleURL: URL, engine: PluginEngineKind)
        /// macOS 向けモジュールが既にある。
        case nativeModuleExists(URL)
        /// ネイティブコードの DLL で、内蔵エンジンへ置き換えられない。
        case unsupported(reason: String)
    }

    struct Report: Equatable {
        let pluginDirectory: URL
        let moduleName: String
        let image: PEImageInfo?
        let outcome: Outcome
    }

    /// プラグインフォルダを調べ、必要なら `.plugin` を作る。
    @discardableResult
    static func convert(pluginDirectory: URL, fileManager: FileManager = .default) -> Report? {
        guard let descript = LegacyDescriptor.readDictionary(from: pluginDirectory.appendingPathComponent("descript.txt")),
              let moduleName = (descript["filename"] ?? descript["dllname"])?.trimmingCharacters(in: .whitespaces),
              !moduleName.isEmpty else { return nil }

        let relative = moduleName.replacingOccurrences(of: "\\", with: "/")
        let moduleURL = UkagakaModuleABI.resolveCaseInsensitive(relative, in: pluginDirectory)
            ?? pluginDirectory.appendingPathComponent(relative)
        let image = PEImageInfo.read(from: moduleURL)

        for candidate in UkagakaModuleABI.nativeModuleCandidates(forDLLName: moduleName) {
            guard let url = UkagakaModuleABI.resolveCaseInsensitive(candidate, in: pluginDirectory),
                  !UkagakaModuleABI.isWindowsPortableExecutable(at: url) else { continue }
            if let engine = engineKind(ofBundleAt: url) {
                return Report(pluginDirectory: pluginDirectory, moduleName: moduleName, image: image,
                              outcome: .converted(bundleURL: url, engine: engine))
            }
            return Report(pluginDirectory: pluginDirectory, moduleName: moduleName, image: image,
                          outcome: .nativeModuleExists(url))
        }

        let engine = PluginEngineKind.recognize(moduleName: moduleName) ?? image?.embeddedEngine
        guard let engine else {
            return Report(pluginDirectory: pluginDirectory, moduleName: moduleName, image: image,
                          outcome: .unsupported(reason: unsupportedReason(moduleName: moduleName, image: image)))
        }
        if let image, !image.exportsUkagakaModuleABI {
            return Report(pluginDirectory: pluginDirectory, moduleName: moduleName, image: image,
                          outcome: .unsupported(reason: "\(moduleName) は load/request をエクスポートしていない"))
        }

        let bundleURL = moduleURL.deletingPathExtension().appendingPathExtension("plugin")
        do {
            try writeBundle(at: bundleURL, engine: engine, moduleName: moduleName,
                            pluginID: descript["id"] ?? "", pluginName: descript["name"] ?? "",
                            image: image, fileManager: fileManager)
        } catch {
            return Report(pluginDirectory: pluginDirectory, moduleName: moduleName, image: image,
                          outcome: .unsupported(reason: "変換先を書き込めない: \(error.localizedDescription)"))
        }
        return Report(pluginDirectory: pluginDirectory, moduleName: moduleName, image: image,
                      outcome: .converted(bundleURL: bundleURL, engine: engine))
    }

    /// `.plugin` の Info.plist に内蔵エンジンの指定があればその種別を返す。
    static func engineKind(ofBundleAt url: URL) -> PluginEngineKind? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let raw = info[engineKey] as? String else { return nil }
        return PluginEngineKind(rawValue: raw.lowercased())
    }

    private static func writeBundle(at bundleURL: URL, engine: PluginEngineKind, moduleName: String,
                                    pluginID: String, pluginName: String, image: PEImageInfo?,
                                    fileManager: FileManager) throws {
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try fileManager.createDirectory(at: contents, withIntermediateDirectories: true)
        let identifierSuffix = pluginID.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? String($0) : "-" }
            .joined()
        var info: [String: Any] = [
            "CFBundleIdentifier": "jp.ourin.converted-plugin." + (identifierSuffix.isEmpty ? "unknown" : identifierSuffix),
            "CFBundleName": pluginName.isEmpty ? bundleURL.deletingPathExtension().lastPathComponent : pluginName,
            "CFBundlePackageType": "BNDL",
            "CFBundleInfoDictionaryVersion": "6.0",
            engineKey: engine.rawValue,
            originalModuleKey: moduleName,
            "OurinConverterVersion": formatVersion
        ]
        if let image {
            info["OurinOriginalMachine"] = image.machine.rawValue
            info["OurinOriginalExports"] = image.exports
            info["OurinOriginalImports"] = image.imports
        }
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
    }

    private static func unsupportedReason(moduleName: String, image: PEImageInfo?) -> String {
        guard let image else {
            return "\(moduleName) が見つからないか PE 形式ではない"
        }
        let imports = image.imports.prefix(8).joined(separator: ", ")
        return "\(moduleName) は \(image.machine.rawValue) 向けの独自コード（import: \(imports)）。内蔵エンジンへの自動変換は対象外"
    }
}
