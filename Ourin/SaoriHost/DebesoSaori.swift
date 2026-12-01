import Darwin
import Foundation

/// Communicates with the bundled SQLite 2 compatibility process.
final class DebesoSaori {
    private struct Reply: Decodable {
        var ready: Bool?
        var status: Int?
        var result: String?
        var values: [String]?
    }

    private let ghostRoot: URL
    private let executable: URL
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var pending = Data()
    private let maximumRequest = 64 * 1024 + 64
    private let maximumResponse = 1024 * 1024

    init(ghostRoot: URL, executable: URL) {
        self.ghostRoot = ghostRoot
        self.executable = executable
    }

    deinit { stop() }

    func handle(_ wire: String) -> String {
        guard wire.utf8.count <= maximumRequest,
              let request = try? SaoriProtocol.parseRequest(wire),
              request.version.caseInsensitiveCompare("SAORI/1.0") == .orderedSame else {
            return response(status: 400)
        }
        let command: String
        if request.method.uppercased() == "GET", request.target?.lowercased() == "version" {
            command = "V\n"
        } else if request.method.uppercased() == "EXECUTE", request.target == nil {
            var arguments: [String] = []
            while let argument = request.headerValue("Argument\(arguments.count)") {
                arguments.append(argument)
            }
            command = (["Q"] + arguments.map(Self.hex)).joined(separator: "\t") + "\n"
        } else {
            return response(status: 400)
        }
        guard command.utf8.count <= maximumRequest else { return response(status: 400) }

        lock.lock()
        defer { lock.unlock() }
        guard startIfNecessary() else { return response(status: 500) }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        guard write(Data(command.utf8), deadline: deadline),
              let reply = readReply(deadline: deadline),
              let status = reply.status, (200...599).contains(status) else {
            // A query may have committed before a transport failure. Never retry it here.
            stop()
            return response(status: 500)
        }
        return response(status: status, result: reply.result, values: reply.values ?? [])
    }

    private func startIfNecessary() -> Bool {
        if process?.isRunning == true { return true }
        stop()
        let child = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        child.executableURL = executable
        child.arguments = ["--ghost-root", ghostRoot.path]
        child.currentDirectoryURL = ghostRoot
        child.environment = ["TMPDIR": FileManager.default.temporaryDirectory.path]
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { return false }
        stdin.fileHandleForReading.closeFile()
        stdout.fileHandleForWriting.closeFile()
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        process = child
        let inputFD = stdin.fileHandleForWriting.fileDescriptor
        let outputFD = stdout.fileHandleForReading.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        guard fcntl(inputFD, F_SETNOSIGPIPE, 1) != -1,
              setNonBlocking(inputFD), setNonBlocking(outputFD),
              readReply(deadline: deadline)?.ready == true else {
            stop()
            return false
        }
        return true
    }

    private func stop() {
        try? input?.close()
        try? output?.close()
        input = nil
        output = nil
        pending.removeAll()
        if let child = process, child.isRunning {
            // EOF permits a normal SQLite close after the last response.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
        process = nil
    }

    private func setNonBlocking(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        return flags != -1 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1
    }

    private func ready(_ fd: Int32, events: Int16, deadline: TimeInterval) -> Bool {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return false }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, Int32((remaining * 1000).rounded(.up)))
            if result > 0 { return descriptor.revents & events != 0 }
            if result == 0 || errno != EINTR { return false }
        }
    }

    private func write(_ bytes: Data, deadline: TimeInterval) -> Bool {
        guard let fd = input?.fileDescriptor else { return false }
        return bytes.withUnsafeBytes { buffer in
            guard let address = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                guard ready(fd, events: Int16(POLLOUT), deadline: deadline) else { return false }
                let count = Darwin.write(fd, address.advanced(by: offset), buffer.count - offset)
                if count > 0 {
                    offset += count
                } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                    return false
                }
            }
            return true
        }
    }

    private func readReply(deadline: TimeInterval) -> Reply? {
        guard let fd = output?.fileDescriptor else { return nil }
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            if let newline = pending.firstIndex(of: 10) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                return try? JSONDecoder().decode(Reply.self, from: line)
            }
            guard pending.count <= maximumResponse,
                  ready(fd, events: Int16(POLLIN), deadline: deadline) else { return nil }
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(fd, bytes.baseAddress, min(bytes.count, maximumResponse + 1 - pending.count))
            }
            if count > 0 {
                pending.append(contentsOf: buffer.prefix(count))
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                return nil
            }
        }
    }

    private static func hex(_ value: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: value.utf8.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    private func response(status: Int, result: String? = nil, values: [String] = []) -> String {
        // Keep database line breaks from introducing additional SAORI headers.
        func singleLine(_ text: String) -> String {
            text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }
        var headers = ["Charset": "UTF-8"]
        if let result { headers["Result"] = singleLine(result) }
        for (index, value) in values.enumerated() { headers["Value\(index)"] = singleLine(value) }
        return SaoriProtocol.buildResponse(.init(version: "SAORI/1.0", statusCode: status,
            statusMessage: SaoriProtocol.statusMessage(for: status), headers: headers, body: nil))
    }
}
