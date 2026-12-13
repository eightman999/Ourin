import Foundation

/// One host per SATORI session. Native libraries and SSU stay in satori_core.
/// An installed PE selects an internal dictionary or an explicitly permitted
/// emulator module. Neither can dlopen() a guest DLL in the app process.
final class SatoriSaoriHost {
    struct Call: Decodable {
        let host_op: String
        let operation: String
        let module: String
        let local: Bool
        let arguments: [String]
    }

    struct Reply: Encodable {
        let status: Int
        var result = ""
        var values: [String] = []
    }

    private let root: URL
    private let manager: SaoriManager
    private var opened: Set<String> = []

    init(root: URL, shellFiles: ShellDescriptorCopies? = nil) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.manager = SaoriManager(registry: SaoriRegistry(hostedUnder: self.root, shellFiles: shellFiles))
    }

    deinit { manager.unloadAll() }

    func reply(to call: Call, trusted: Bool) -> Reply {
        let name = call.module.replacingOccurrences(of: "\\", with: "/")
        guard call.host_op == "saori", name.lowercased().hasSuffix(".dll"),
              !name.hasPrefix("/"), !name.contains(":"), !name.contains("\0"),
              !name.split(separator: "/").contains("..") else { return Reply(status: 400) }
        do {
            switch call.operation {
            case "open":
                guard trusted, opened.count < 32,
                      let url = UkagakaModuleABI.resolveCaseInsensitive(name, in: root),
                      url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
                      url.pathComponents.starts(with: root.pathComponents),
                      UkagakaModuleABI.isWindowsPortableExecutable(at: url) else { return Reply(status: 404) }
                _ = try manager.loadModule(named: name)
                opened.insert(name)
                return Reply(status: 200)
            case "close":
                guard trusted else { return Reply(status: 311) }
                if opened.remove(name) != nil { manager.unloadModule(named: name) }
                return Reply(status: 200)
            case "execute":
                guard trusted && call.local else { return Reply(status: 311) }
                guard opened.contains(name), call.arguments.count <= 1024,
                      !call.arguments.contains(where: { $0.utf8.contains { $0 == 13 || $0 == 10 || $0 == 0 } })
                else { return Reply(status: 400) }
                let response = try manager.execute(moduleName: name, arguments: call.arguments, securityLevel: "Local")
                guard response.version == "SAORI/1.0" else { return Reply(status: 500) }
                var values = [String]()
                for (key, value) in response.headers where key.lowercased().hasPrefix("value") {
                    guard let i = Int(key.dropFirst(5)), (0..<1024).contains(i) else { continue }
                    if values.count <= i { values += Array(repeating: "", count: i + 1 - values.count) }
                    values[i] = value
                }
                return Reply(status: response.statusCode, result: response.headerValue("Result") ?? "", values: values)
            default:
                return Reply(status: 400)
            }
        } catch {
            return Reply(status: 500)
        }
    }
}
