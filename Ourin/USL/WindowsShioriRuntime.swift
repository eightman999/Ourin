import Foundation

/// The only shell data a Windows dictionary can edit is a list of numeric
/// balloon offsets for this notification. No shell file or host path is opened.
final class WindowsShellOffsets {
    static let limit = 4096
    static let directory = "C:\\Ourin\\Module\\OurinShell\\"
    private static let allowed: Set<String> = {
        let scopes = ["sakura", "kero"] + (2...15).map { "char\($0)" }
        return Set(scopes.flatMap { scope in
            ["x", "y", "xl", "xr", "yl", "yr"].map { "\(scope).balloon.offset\($0)" }
        })
    }()
    let descriptor: Data
    let references: [String]
    private let keys: [String: String]
    private(set) var edits: [String: String] = [:]

    init?(id: EventID, references: [String], settings: [String: String]) {
        var refs = references
        switch id {
        case .OnNotifyShellInfo, .OnNotifySelfInfo:
            let index = id == .OnNotifyShellInfo ? 1 : 4
            guard refs.indices.contains(index), !refs[index].isEmpty else { return nil }
            refs[index] = Self.directory
        case .OnNotifyBalloonInfo:
            break // The previous shell notification supplied the guest path.
        default:
            return nil
        }
        var keys: [String: String] = [:]
        var lines: [String] = []
        for (key, raw) in settings {
            let name = key.lowercased()
            guard Self.allowed.contains(name), let value = Int16(raw) else { continue }
            guard keys.updateValue(key, forKey: name) == nil else { return nil }
            lines.append("\(name),\(value)\r\n")
        }
        descriptor = Data(lines.sorted().joined().utf8)
        guard !descriptor.isEmpty, descriptor.count <= Self.limit else { return nil }
        self.references = refs
        self.keys = keys
    }

    /// Reject the entire update on partial writes, extra keys, duplicate keys
    /// or non-numeric values. Do not treat the reply as a shell descriptor.
    func receive(_ data: Data) {
        edits = [:]
        guard !data.isEmpty, data.count <= Self.limit, data != descriptor,
              let text = String(data: data, encoding: .ascii) else { return }
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 2, let key = keys[String(fields[0])],
                  let number = Int16(fields[1]), values.updateValue(String(number), forKey: key) == nil else { return }
        }
        if values.count == keys.count { edits = values }
    }
}

/// Keep SHIORI/2.x conversion, charset handling and the caller's deadline
/// on the macOS side. The helper only passes opaque byte strings to the DLL.
final class WindowsShioriRuntime: GhostShioriRuntime {
    let kind: ShioriRuntimeKind = .windowsDLL
    var resourceManager: ResourceManager?
    var isLoaded: Bool { module.isLoaded }
    var deferredScriptTimeout: TimeInterval? { module.hasDictionaryDependencies ? 10 : nil }
    var deferredRaiseTimeout: TimeInterval? { module.hasDictionaryDependencies ? 20 : nil }
    var supportsShellOffsets: Bool { module.hasDictionaryDependencies }

    private let lock = NSLock()
    private let module: WindowsDLL
    private var transport: Transport?
    private var backend: Shiori2CompatBackend?

    init(module: WindowsDLL) { self.module = module }

    func load(context: ShioriRuntimeLoadContext) -> Bool {
        lock.lock(); defer { lock.unlock() }
        backend?.unload()
        transport = nil
        backend = nil
        guard let url = UkagakaModuleABI.resolveCaseInsensitive(
            context.moduleName.replacingOccurrences(of: "\\", with: "/"), in: context.ghostRoot
        ), UkagakaModuleABI.physicalPath(for: url) == module.url.path, module.load() else { return false }
        let wire = Transport(module: module, options: context.communication)
        transport = wire
        backend = Shiori2CompatBackend(wrapping: wire, detectedVersion: context.communication.version)
        return true
    }

    func request(method: String, id: String, headers: [String: String], refs: [String],
                 timeout: TimeInterval) -> ShioriRuntimeResponse? {
        request(method: method, id: id, headers: headers, refs: refs, timeout: timeout, shell: nil)
    }

    func notify(id: EventID, headers: [String: String], shell: WindowsShellOffsets) -> ShioriRuntimeResponse? {
        request(method: "NOTIFY", id: id.rawValue, headers: headers, refs: shell.references, timeout: 2, shell: shell)
    }

    private func request(method: String, id: String, headers: [String: String], refs: [String],
                         timeout: TimeInterval, shell: WindowsShellOffsets?) -> ShioriRuntimeResponse? {
        lock.lock(); defer { lock.unlock() }
        guard let transport, let backend, module.isLoaded else { return nil }
        transport.shell = shell
        defer { transport.shell = nil }
        transport.deadline = ProcessInfo.processInfo.systemUptime + (timeout.isFinite ? min(60, max(0.001, timeout)) : 5)
        let version = transport.options.version ?? "SHIORI/3.0"
        // The adapter needs a 3.x event as input even for an explicitly declared 2.x DLL.
        let wire = ShioriWireCodec.makeRequest(
            method: method, id: id, headers: headers, refs: refs,
            protocolVersion: version.uppercased().hasPrefix("SHIORI/2.") ? "SHIORI/3.0" : version,
            charset: transport.options.outboundCharset
        )
        return backend.request(wire).flatMap(ShioriWireCodec.parseResponse)
    }

    func unload() {
        lock.lock(); defer { lock.unlock() }
        backend?.unload()
        backend = nil
        transport = nil
    }

    private final class Transport: ShioriBackend {
        let module: WindowsDLL
        let options: ShioriCommunicationOptions
        var shell: WindowsShellOffsets?
        var deadline: TimeInterval = 0
        init(module: WindowsDLL, options: ShioriCommunicationOptions) {
            self.module = module
            self.options = options
        }

        func request(_ text: String) -> String? {
            let charset = options.forceEncoding ?? EncodingAdapter.detectCharset(in: Data(text.utf8), default: options.outboundCharset)
            let input = EncodingAdapter.encode(text, charset: charset, escapeUnknown: options.escapeUnknown)
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            // Do not attach a descriptor to the adapter's initial version probe.
            let offsets = text.hasPrefix("GET Version ") ? nil : shell
            guard remaining > 0, let data = module.request(input, timeout: remaining, shell: offsets) else { return nil }
            let responseCharset = options.forceEncoding ?? EncodingAdapter.detectCharset(in: data, default: charset)
            guard let decoded = EncodingAdapter.decode(data, charset: responseCharset) else { return nil }
            return options.escapeUnknown ? EncodingAdapter.restoreEscapedUnicode(in: decoded) : decoded
        }

        func unload() { module.unload() }
    }
}
