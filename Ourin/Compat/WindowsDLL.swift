import CryptoKit
import Darwin
import Foundation

/// Opt-in only. Approval belongs to Settings or the launcher, never to a NAR,
/// descript.txt, SHIORI request, or SSTP caller. Wine is not a security sandbox.
struct WindowsDLLConfiguration: Decodable {
    enum Role: String, Codable, CaseIterable, Hashable { case shiori, plugin, saori }
    enum Backend: String, Decodable { case emulator, wine }
    struct Resource: Codable, Equatable {
        let path: String
        let sha256: String
    }
    struct Entry: Codable, Equatable {
        let role: Role
        let path: String
        let sha256: String
        var preferWindows: Bool?
        var resources: [Resource]?
        var privateSaves: Bool?
        var dependencies: [Resource]?
        var allowGUI: Bool?
        var managed: Bool?
        /// Distinct from allowGUI: a previously invalid native/managed
        /// combination must not gain permission when upgrading the app.
        var allowManagedDialog: Bool?
        /// Keep previously invalid managed + native dependency grants invalid.
        var allowManagedDependencies: Bool?
        /// Explicit guest name only. It is never resolved against a host directory.
        var pluginDatabase: String?

        var canonicalDatabaseName: String? {
            pluginDatabase.flatMap(WindowsDLLState.databaseName)
        }

        var normalized: Self {
            var value = self
            if let canonicalDatabaseName { value.pluginDatabase = canonicalDatabaseName }
            return value
        }

        var supportsPluginDatabase: Bool {
            role == .plugin && managed != true && privateSaves != true && dependencies == nil &&
                (path as NSString).lastPathComponent.lowercased() != "shared_value.dll"
        }

        var permitsDialog: Bool {
            managed == true ? allowManagedDialog == true : allowGUI == true
        }

        /// A managed module cannot also act as a native PE or access private files.
        var validEmulatorOptions: Bool {
            guard dependencies.map({ (1...8).contains($0.count) }) ?? true else { return false }
            if managed == true {
                return (allowManagedDependencies == true) == (dependencies != nil) &&
                    allowGUI != true && resources == nil && privateSaves != true && pluginDatabase == nil
            }
            return allowManagedDialog != true && allowManagedDependencies != true && allowsSaveResources
        }

        var validWineOptions: Bool {
            resources == nil && privateSaves == nil && dependencies == nil && allowGUI == nil && managed == nil &&
                allowManagedDialog == nil && allowManagedDependencies == nil && pluginDatabase == nil
        }

        var saveKind: WindowsDLLState.Kind? {
            guard role == .shiori else { return nil }
            switch (path as NSString).lastPathComponent.lowercased() {
            case "yaya.dll", "aya.dll", "aya5.dll": return .yaya
            case "satori.dll", "satoriya.dll": return .satori
            default: return nil
            }
        }

        var supportsPrivateSaves: Bool { saveKind != nil }

        /// A mutable save must never shadow a separately approved read-only file.
        var allowsSaveResources: Bool {
            if pluginDatabase != nil {
                guard supportsPluginDatabase, let canonicalDatabaseName else { return false }
                let reserved = WindowsDLLState.Kind.pluginDatabase(canonicalDatabaseName).reservedNames
                return !(resources ?? []).contains { item in
                    let first = item.path.prefix { $0 != "/" && $0 != "\\" }.lowercased()
                    return reserved.contains(first)
                }
            }
            guard privateSaves == true else { return true }
            guard let saveKind, let resources, !resources.isEmpty else { return false }
            let reserved = saveKind.reservedNames
            return !resources.contains { item in
                let first = item.path.prefix { $0 != "/" }.lowercased()
                return reserved.contains(first)
            }
        }
    }
    let wine: String?
    let prefix: String?
    let helpers: String?
    let modules: [Entry]
    let backend: Backend

    init(wine: String? = nil, prefix: String? = nil, helpers: String? = nil, modules: [Entry],
         backend: Backend = .wine) {
        self.wine = wine
        self.prefix = prefix
        self.helpers = helpers
        self.modules = modules
        self.backend = backend
    }

    init(from decoder: Decoder) throws {
        enum Key: CodingKey { case backend, modules, wine, prefix, helpers }
        let values = try decoder.container(keyedBy: Key.self)
        // Original Wine manifests have three explicit paths and no backend.
        backend = try values.contains(.backend) ? values.decode(Backend.self, forKey: .backend) : .wine
        modules = try values.decode([Entry].self, forKey: .modules).map(\.normalized)
        wine = try values.decodeIfPresent(String.self, forKey: .wine)
        prefix = try values.decodeIfPresent(String.self, forKey: .prefix)
        helpers = try values.decodeIfPresent(String.self, forKey: .helpers)
        switch backend {
        case .emulator:
            guard !values.contains(.wine), !values.contains(.prefix), !values.contains(.helpers) else {
                throw DecodingError.dataCorruptedError(forKey: .backend, in: values, debugDescription: "Mixed hosts")
            }
            guard modules.allSatisfy(\.validEmulatorOptions) else {
                throw DecodingError.dataCorruptedError(forKey: .modules, in: values, debugDescription: "Invalid DLL options")
            }
        case .wine:
            guard let wine, let prefix, let helpers, modules.allSatisfy(\.validWineOptions),
                  [wine, prefix, helpers].allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
                throw DecodingError.dataCorruptedError(forKey: .wine, in: values, debugDescription: "Missing host paths")
            }
        }
    }

    /// The emulator path cannot be overridden by a package or manifest.
    static var emulatorURL: URL? {
        guard let base = UkagakaModuleABI.physicalPath(for: Bundle.main.bundleURL) else { return nil }
        let main = URL(fileURLWithPath: base)
        let url = main.appendingPathComponent("Contents/Helpers/ourin-dll-emulator")
        guard let physical = UkagakaModuleABI.physicalPath(for: url),
              physical == url.path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: physical) else { return nil }
        return url
    }

    static let current: Self? = {
        guard let path = ProcessInfo.processInfo.environment["OURIN_WINDOWS_DLL_CONFIG"] else {
            let entries = WindowsDLLPermissions.entries()
            return entries.isEmpty ? nil : Self(modules: entries, backend: .emulator)
        }
        guard path.hasPrefix("/"), let stream = FileHandle(forReadingAtPath: path),
              let data = try? stream.read(upToCount: 1_048_577), data.count <= 1_048_576,
              let config = try? JSONDecoder().decode(Self.self, from: data) else {
            NSLog("[WindowsDLL] Invalid host configuration")
            return nil
        }
        if config.backend == .wine {
            guard let wine = config.wine, let prefix = config.prefix,
                  FileManager.default.isExecutableFile(atPath: wine),
                  FileManager.default.fileExists(atPath: prefix + "/system.reg") else {
                NSLog("[WindowsDLL] Unavailable Wine configuration")
                return nil
            }
        }
        return config
    }()

    /// Resolve only an exact, approved local module. A symlink must not change
    /// the DLL's directory (which also controls the dependency search path).
    func resolve(_ name: String, in root: URL, role: Role, onlyIfPreferred: Bool = false) -> WindowsDLL? {
        let raw = name.replacingOccurrences(of: "\\", with: "/")
        let path = raw.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
        guard !raw.hasPrefix("/"), !path.contains(":"), !path.contains("\0"),
              !path.split(separator: "/").contains(".."), path.lowercased().hasSuffix(".dll"),
              let directory = UkagakaModuleABI.physicalPath(for: root),
              let url = UkagakaModuleABI.resolveCaseInsensitive(path, in: URL(fileURLWithPath: directory)),
              let physical = UkagakaModuleABI.physicalPath(for: url),
              physical.hasPrefix(directory + "/"),
              // URL.standardizedFileURL drops /private from /private/{tmp,var}.
              // Keep the same POSIX spelling used by realpath and the launcher.
              url.path.caseInsensitiveCompare(physical) == .orderedSame,
              let entry = modules.first(where: { $0.role == role && $0.path == physical }),
              !onlyIfPreferred || entry.preferWindows == true,
              let data = try? WindowsDLLPermissions.snapshot(url) else { return nil }
        let digest = Data(SHA256.hash(data: data))
        guard entry.sha256.lowercased() == digest.map({ String(format: "%02x", $0) }).joined(),
              let image = PEImageInfo.parse(data),
              entry.managed == true ? image.supportsManagedHost : image.supportsWindowsHost else {
            NSLog("[WindowsDLL] Checksum, architecture or UKADOC exports did not match: %@", url.lastPathComponent)
            return nil
        }
        if backend == .emulator {
            if entry.managed != true, let limitation = image.emulatorLimitation {
                NSLog("[WindowsDLL] Unsupported by emulator: %@ (%@)", url.lastPathComponent, limitation.rawValue)
                return nil
            }
            guard entry.validEmulatorOptions, let host = Self.emulatorURL else { return nil }
            if let problem = WindowsDLLPermissions.stateExportProblem(
                image, database: entry.pluginDatabase != nil, shiori: entry.privateSaves == true
            ) {
                NSLog("[WindowsDLL] %@", problem.rawValue)
                return nil
            }
            return WindowsDLL(url: URL(fileURLWithPath: physical), digest: digest, host: host, entry: entry)
        }
        guard entry.validWineOptions, let wine, let prefix, let helpers else { return nil }
        let host = URL(fileURLWithPath: helpers)
            .appendingPathComponent(image.machine == .x86 ? "ourin-dll32.exe" : "ourin-dll64.exe")
        guard FileManager.default.isReadableFile(atPath: host.path) else { return nil }
        return WindowsDLL(url: URL(fileURLWithPath: physical), digest: digest, host: host,
                          wine: URL(fileURLWithPath: wine), prefix: prefix)
    }
}

/// One long-lived, serialized Win32 module. A partial frame or timeout
/// permanently drops the transport so late answers cannot cross requests.
final class WindowsDLL {
    let url: URL
    private let digest: Data
    private let host: URL
    private let entry: WindowsDLLConfiguration.Entry?
    private let wine: URL?
    private let prefix: String?
    var backend: WindowsDLLConfiguration.Backend { wine == nil ? .emulator : .wine }
    // A SHIORI can initialize a second dictionary engine, sometimes lazily
    // during its first translation. Do not extend other modules' deadlines.
    var hasDictionaryDependencies: Bool {
        backend == .emulator && entry?.role == .shiori &&
            entry?.resources?.isEmpty == false && entry?.dependencies?.isEmpty == false
    }
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var state: WindowsDLLState?
    var emulatorStateURL: URL? { state?.url }
    private static let limit = 16 * 1024 * 1024
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    fileprivate init(url: URL, digest: Data, host: URL, entry: WindowsDLLConfiguration.Entry? = nil,
                     wine: URL? = nil, prefix: String? = nil) {
        self.url = url
        self.digest = digest
        self.host = host
        self.entry = entry
        self.wine = wine
        self.prefix = prefix
    }

    var isLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning == true
    }

    func load(retryIfCreated stateFile: URL? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if process?.isRunning == true { return true }
        if backend == .emulator {
            state = nil
            guard let entry, entry.validEmulatorOptions else { return false }
            let kind: WindowsDLLState.Kind?
            if let database = entry.canonicalDatabaseName {
                guard stateFile == nil else { return false }
                kind = .pluginDatabase(database)
            } else if entry.privateSaves == true {
                kind = entry.saveKind
            } else {
                kind = entry.managed != true && stateFile != nil && entry.role == .plugin ? .sharedValue : nil
            }
            if let kind {
                do { state = try WindowsDLLState(module: url, digest: digest, kind: kind) }
                catch {
                    NSLog("[WindowsDLL] Private state unavailable")
                    return false
                }
            }
            let first = state?.saved == nil
            let result = launch()
            if result == 8, kind == .sharedValue, first, state?.saved != nil { return launch() == 0 }
            return result == 0
        }
        let missing = stateFile.flatMap { FileManager.default.fileExists(atPath: $0.path) ? nil : $0 }
        let result = launch()
        if result == 0 { return true }
        // Only a DLL-declared load failure (8), never a timeout or a crash,
        // can retry after the DLL itself creates its first-run data.
        if result == 8, let missing,
           let file = try? missing.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           file.isRegularFile == true, file.isSymbolicLink == false, (file.fileSize ?? 0) > 0 {
            NSLog("[WindowsDLL] Retrying after first-run initialization: %@", url.lastPathComponent)
            return launch() == 0
        }
        return false
    }

    /// Returns the helper's status, or nil for a failed transport.
    private func launch() -> Int? {
        stop(graceful: false)
        let child = Process(), stdin = Pipe(), stdout = Pipe()
        let handshake: Data
        let image: Data?
        var resources: [(path: String, digest: Data, bytes: Data)] = []
        var dependencies: [(path: String, digest: Data, bytes: Data)] = []
        if let wine, let prefix {
            image = nil
            child.executableURL = wine
            child.arguments = [host.path]
            child.environment = [
                "PATH": "/usr/bin:/bin", "HOME": prefix, "WINEPREFIX": prefix,
                "LANG": "ja_JP.UTF-8", "WINEDEBUG": "-all", "WINEDLLOVERRIDES": "mscoree,mshtml="
            ]
            child.standardError = FileHandle.nullDevice
            handshake = digest + Data(url.path.utf8)
        } else {
            // Pass immutable bytes, never a host directory or search path.
            guard let entry, entry.validEmulatorOptions, let bytes = try? WindowsDLLPermissions.snapshot(url),
                  Data(SHA256.hash(data: bytes)) == digest,
                  let snapshots = try? WindowsDLLPermissions.resourceSnapshots(for: entry),
                  let libraries = try? WindowsDLLPermissions.dependencySnapshots(for: entry),
                  libraries.count == (entry.dependencies?.count ?? 0) else {
                NSLog("[WindowsDLL] Changed or unreadable module, dependency or dictionary")
                return nil
            }
            resources = snapshots
            dependencies = libraries
            image = bytes
            child.executableURL = host
            child.environment = ["LANG": "C", "PATH": "/usr/bin:/bin"]
            child.standardError = FileHandle.standardError
            var header = Data("ODL1".utf8)
            // ODL1 bits 0..7: Shared Value, dictionaries, private SHIORI saves,
            // native dependencies, managed IL, dialogs, plugin database, IL libraries.
            let store = state?.kind.wireFlag ?? 0
            var flags: UInt8 = store | (resources.isEmpty ? 0 : 2)
            if !dependencies.isEmpty { flags |= entry.allowManagedDependencies == true ? 128 : 8 }
            if entry.managed == true { flags |= 16 }
            if entry.permitsDialog { flags |= 32 }
            header.append(flags)
            header.append(digest)
            header.append(contentsOf: url.lastPathComponent.utf8)
            handshake = header
        }
        child.currentDirectoryURL = host.deletingLastPathComponent()
        child.standardInput = stdin
        child.standardOutput = stdout
        do { try child.run() } catch {
            NSLog("[WindowsDLL] Could not launch %@: %@", backend.rawValue, error.localizedDescription)
            return nil
        }
        process = child
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        stdin.fileHandleForReading.closeFile()
        stdout.fileHandleForWriting.closeFile()
        let writer = stdin.fileHandleForWriting.fileDescriptor
        for fd in [writer, stdout.fileHandleForReading.fileDescriptor] {
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) != -1 else {
                stop(graceful: false)
                return nil
            }
        }
        // Legacy SHIORI can parse a large dictionary synchronously in load().
        let dictionaryTimeout: TimeInterval = hasDictionaryDependencies ? 60 : 30
        var deadline = now + (entry?.role == .shiori && !resources.isEmpty ? dictionaryTimeout : 15)
        let databaseName = state?.kind.databaseName
        guard fcntl(writer, F_SETNOSIGPIPE, 1) != -1,
              writeFrame(handshake, until: deadline),
              image.map({ writeFrame($0, until: deadline) }) ?? true,
              databaseName.map({ writeFrame(Data($0.utf8), until: deadline) }) ?? true,
              state.map({ writeFrame($0.saved ?? Data(), until: deadline) }) ?? true,
              sendResources(resources, until: deadline),
              sendResources(dependencies, until: deadline),
              let status = readReply(until: &deadline) else {
            NSLog("[WindowsDLL] Host initialization failed: %@", url.lastPathComponent)
            stop(graceful: false)
            return nil
        }
        if status != 0 {
            if status == 8, state?.kind == .sharedValue, state?.saved == nil {
                receiveState(from: child, until: deadline)
            }
            NSLog("[WindowsDLL] Host returned %ld for %@", status, url.lastPathComponent)
            stop(graceful: false)
        }
        return status
    }

    func request(_ data: Data, timeout: TimeInterval = 5, shell: WindowsShellOffsets? = nil) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard !data.isEmpty, data.count <= Self.limit, process?.isRunning == true else { return nil }
        var deadline = now + (timeout.isFinite ? min(60, max(0.001, timeout)) : 5)
        if shell != nil || (hasDictionaryDependencies && timeout.isFinite && timeout > 10) {
            // Host-only prefixes outside the request size range. Shell changes
            // have a separate data frame. A long raise changes this call alone.
            guard hasDictionaryDependencies, let input else { return nil }
            var marker = UInt32(shell == nil ? 0xffff_ffed : 0xffff_ffee).littleEndian
            guard transfer(input.fileDescriptor, buffer: &marker, count: 4, writing: true, until: deadline),
                  shell.map({ writeFrame($0.descriptor, until: deadline) }) ?? true else {
                stop(graceful: false)
                return nil
            }
        }
        guard writeFrame(data, until: deadline), let count = readReply(until: &deadline), count <= Self.limit,
              let response = read(count, until: deadline) else {
            NSLog("[WindowsDLL] Timed out or invalid response: %@", url.lastPathComponent)
            stop(graceful: false)
            return nil
        }
        if let shell {
            guard let size = readWord(until: deadline), size <= WindowsShellOffsets.limit,
                  let bytes = read(size, until: deadline) else {
                stop(graceful: false)
                return nil
            }
            shell.receive(bytes)
        }
        return response
    }

    private func transfer(_ fd: Int32, buffer: UnsafeMutableRawPointer, count: Int,
                          writing: Bool, until deadline: TimeInterval) -> Bool {
        var offset = 0
        let events = Int16(writing ? POLLOUT : POLLIN)
        while offset < count {
            let remaining = deadline - now
            guard remaining > 0 else { return false }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32(min(100, max(1, remaining * 1000))))
            if result < 0 && errno == EINTR { continue }
            if result == 0 && process?.isRunning == true { continue }
            guard result > 0, descriptor.revents & events != 0 else { return false }
            let cursor = buffer.advanced(by: offset)
            let n = writing ? Darwin.write(fd, cursor, count - offset) : Darwin.read(fd, cursor, count - offset)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { return false }
            offset += n
        }
        return true
    }

    private func writeFrame(_ data: Data, until deadline: TimeInterval) -> Bool {
        guard let input else { return false }
        var n = UInt32(data.count).littleEndian
        guard transfer(input.fileDescriptor, buffer: &n, count: 4, writing: true, until: deadline) else { return false }
        return data.isEmpty || data.withUnsafeBytes { bytes in
            transfer(input.fileDescriptor, buffer: UnsafeMutableRawPointer(mutating: bytes.baseAddress!),
                     count: bytes.count, writing: true, until: deadline)
        }
    }

    private func sendResources(_ files: [(path: String, digest: Data, bytes: Data)],
                               until deadline: TimeInterval) -> Bool {
        guard !files.isEmpty else { return true }
        for file in files {
            guard writeFrame(file.digest + Data(file.path.utf8), until: deadline),
                  writeFrame(file.bytes, until: deadline) else { return false }
        }
        return writeFrame(Data(), until: deadline)
    }

    private func read(_ count: Int, until deadline: TimeInterval) -> Data? {
        guard let output else { return nil }
        if count == 0 { return Data() }
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { bytes in
            transfer(output.fileDescriptor, buffer: bytes.baseAddress!, count: bytes.count, writing: false, until: deadline)
        }
        return ok ? data : nil
    }

    private func readWord(until deadline: TimeInterval) -> Int? {
        read(4, until: deadline)?.reversed().reduce(0) { ($0 << 8) | Int($1) }
    }

    /// The sentinel is reserved outside the size/status range. Never interpret
    /// a byte pattern *within* the DLL's response as a presentation request.
    private func readReply(until deadline: inout TimeInterval, closing: Bool = false) -> Int? {
        guard let word = readWord(until: deadline) else { return nil }
        if word != WindowsDLLDialog.marker { return word }
        guard backend == .emulator, entry?.permitsDialog == true,
              let writer = input?.fileDescriptor,
              let flags = readWord(until: deadline),
              let titleSize = readWord(until: deadline), titleSize <= 512,
              let titleData = read(titleSize, until: deadline), let title = String(data: titleData, encoding: .utf8),
              let size = readWord(until: deadline), size <= 8192,
              let bytes = read(size, until: deadline), let body = String(data: bytes, encoding: .utf8) else { return nil }
        let dialog = WindowsDLLDialog(source: url.lastPathComponent, style: UInt32(flags), caption: title, message: body)
        guard dialog.isValid else { return nil }
        let start = now
        // Shutdown cannot present UI. Never report an affirmative choice for
        // cancellation, inability to present, timeouts or missing helpers.
        var selection = closing ? UInt32(0) : dialog.present().littleEndian
        deadline += min(35, now - start)
        guard transfer(writer, buffer: &selection, count: 4, writing: true, until: deadline),
              let value = readWord(until: deadline), value != WindowsDLLDialog.marker else { return nil }
        return value
    }

    private func receiveState(from child: Process, until deadline: TimeInterval) {
        guard let state else { return }
        guard let count = readWord(until: deadline), count <= WindowsDLLState.limit,
              let bytes = read(count, until: deadline) else {
            NSLog("[WindowsDLL] Missing or invalid private state, previous save preserved")
            return
        }
        while child.isRunning && now < deadline { usleep(5_000) }
        guard !child.isRunning, child.terminationReason == .exit, child.terminationStatus == 0 else {
            NSLog("[WindowsDLL] Incomplete shutdown, previous save preserved")
            return
        }
        // Only a clean shutdown may acknowledge an unchanged OSV1 / ODB1 frame.
        if bytes.isEmpty && state.kind != .sharedValue { return }
        do { try state.save(bytes) }
        catch { NSLog("[WindowsDLL] Cannot update private state, previous save preserved") }
    }

    func unload() {
        lock.lock(); defer { lock.unlock() }
        stop(graceful: true)
    }

    private func stop(graceful: Bool) {
        guard let child = process else { return }
        if graceful {
            var deadline = now + 2
            if child.isRunning, writeFrame(Data(), until: deadline), readReply(until: &deadline, closing: true) == 0 {
                receiveState(from: child, until: deadline)
                while child.isRunning && now < deadline { usleep(5_000) }
            } else if state?.kind == .yaya || state?.kind == .satori {
                NSLog("[WindowsDLL] SHIORI did not finalize its private save. Previous data preserved.")
            } else if state?.kind.databaseName != nil {
                NSLog("[WindowsDLL] Plugin did not finalize its private database. Previous data preserved.")
            }
        }
        try? input?.close()
        try? output?.close()
        if child.isRunning {
            child.terminate()
            let deadline = now + 0.2
            while child.isRunning && now < deadline { usleep(5_000) }
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
        process = nil
        input = nil
        output = nil
    }

    deinit { stop(graceful: true) }
}
