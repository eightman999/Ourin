import Foundation

/// Local command-line entry points used by the stdio MCP adapter.
enum OurinToolCommand: String {
    case offlineDump = "--offline-dump"
    case previewScript = "--preview-sakura"
    case inspectNar = "--inspect-nar"

    private enum Failure: LocalizedError {
        case unexpectedArguments, scriptTooLarge, invalidEncoding

        var errorDescription: String? {
            switch self {
            case .unexpectedArguments: return "Invalid command arguments."
            case .scriptTooLarge: return "The script exceeds 16 KiB."
            case .invalidEncoding: return "The script must be UTF-8."
            }
        }
    }

    func run(arguments: [String]) -> Int32 {
        do {
            let result: [String: Any]
            switch self {
            case .offlineDump:
                return try OfflineSurfaceDump(arguments: arguments).run()
            case .previewScript:
                guard arguments.isEmpty else { throw Failure.unexpectedArguments }
                let script = try Self.readScript()
                let tokens = SakuraScriptEngine().parse(script: script, expandEnvironment: false)
                result = ["text": SakuraScriptEngine.displayText(from: tokens), "tokenCount": tokens.count]
            case .inspectNar:
                guard arguments.count == 1, let path = arguments.first, path.hasPrefix("/") else {
                    throw Failure.unexpectedArguments
                }
                let url = URL(fileURLWithPath: path)
                let manifest = try NarInstaller().inspectManifest(fromNar: url)
                var fields: [String: Any] = [
                    "file": url.lastPathComponent,
                    "type": manifest.type,
                    "directory": manifest.directory,
                    "refresh": manifest.refresh,
                    "attachedComponents": manifest.attachedComponents.map {
                        ["type": $0.kindToken, "directory": $0.directory]
                    }
                ]
                fields["name"] = manifest.name
                fields["accept"] = manifest.accept
                fields["charset"] = manifest.charset
                result = fields
            }
            var data = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
            data.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: data)
            return 0
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            FileHandle.standardError.write(Data((message + "\n").utf8))
            return 1
        }
    }

    private static func readScript() throws -> String {
        let limit = 16 * 1024
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: min(4096, limit + 1 - data.count)),
              !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw Failure.scriptTooLarge }
        }
        guard let script = String(data: data, encoding: .utf8) else { throw Failure.invalidEncoding }
        return script
    }
}
