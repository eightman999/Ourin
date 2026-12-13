import Foundation

/// A closed set of choices. Only these IDs and plain text reach the native
/// presenter. The guest cannot supply button labels, URLs or a native handle.
struct WindowsDLLDialog: Codable {
    static let marker = 0xffff_ffd0
    let source: String
    let style: UInt32
    let caption: String
    let message: String

    struct Choice {
        let id: Int
        let title: String
    }

    // ODL1 task-dialog style. Only the six system choices are representable.
    private var isTaskDialog: Bool { style & 0x10000 != 0 }
    var defaultButtonIndex: Int { Int((style >> 8) & (isTaskDialog ? 7 : 3)) }

    var choices: [Choice] {
        let ids: [Int]
        if isTaskDialog {
            ids = [1, 6, 7, 2, 4, 8].enumerated().compactMap { bit, id in
                (style & (1 << bit)) == 0 ? nil : id
            }
        } else {
            switch style & 15 {
            case 0: ids = [1]
            case 1: ids = [1, 2]
            case 2: ids = [3, 4, 5]
            case 3: ids = [6, 7, 2]
            case 4: ids = [6, 7]
            case 5: ids = [4, 2]
            case 6: ids = [2, 10, 11]
            default: return []
            }
        }
        let titles = [1: "OK", 2: "キャンセル", 3: "中止", 4: "再試行", 5: "無視",
                      6: "はい", 7: "いいえ", 8: "閉じる", 10: "再実行", 11: "続行"]
        return ids.compactMap { id in titles[id].map { Choice(id: id, title: $0) } }
    }

    var isValid: Bool {
        let validStyle = isTaskDialog ? style & ~UInt32(0x1073f) == 0 && defaultButtonIndex < choices.count
                                      : style & ~UInt32(0x37f) == 0 && !choices.isEmpty
        return validStyle &&
        !source.isEmpty && source.utf8.count <= 255 && !source.contains("/") &&
        caption.utf8.count <= 512 && message.utf8.count <= 8192 &&
        ![source, caption, message].contains { $0.contains("\0") }
    }

    /// Do not let directional overrides disguise the origin of a message.
    static func plainText(_ text: String, multiline: Bool = false) -> String {
        var clean = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if multiline && (scalar == "\n" || scalar == "\t") {
                clean.append(scalar)
            } else if CharacterSet.controlCharacters.contains(scalar)
                        || CharacterSet.newlines.contains(scalar) || scalar.properties.isBidiControl {
                clean.append(" ")
            } else {
                clean.append(scalar)
            }
        }
        return String(clean)
    }

    #if !OURIN_DIALOG_HELPER
    // A separate AppKit process can handle input even while an older SHIORI
    // waits synchronously on the main thread. No nested app run loop or DLL
    // callbacks while the module's lock is held.
    private static let slot = NSLock()

    func present() -> UInt32 {
        guard isValid, Self.slot.try() else { return 0 }
        defer { Self.slot.unlock() }
        guard let root = UkagakaModuleABI.physicalPath(for: Bundle.main.bundleURL),
              let data = try? JSONEncoder().encode(self), data.count <= 65536 else { return 0 }
        let helper = URL(fileURLWithPath: root).appendingPathComponent("Contents/Helpers/ourin-dll-dialog")
        guard UkagakaModuleABI.physicalPath(for: helper) == helper.path,
              (try? helper.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: helper.path) else { return 0 }

        let task = Process(), pipe = Pipe()
        task.executableURL = helper
        task.standardInput = pipe
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.environment = ["PATH": "/usr/bin:/bin", "LANG": "ja_JP.UTF-8"]
        let writer = pipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { return 0 }
        defer {
            try? writer.close()
            if task.isRunning {
                task.terminate()
                for _ in 0..<20 where task.isRunning { usleep(5_000) }
                if task.isRunning { kill(task.processIdentifier, SIGKILL) }
            }
        }
        do {
            try task.run()
            pipe.fileHandleForReading.closeFile()
            try writer.write(contentsOf: data)
            try writer.close()
        } catch { return 0 }
        let end = ProcessInfo.processInfo.systemUptime + 33
        while task.isRunning && ProcessInfo.processInfo.systemUptime < end { usleep(20_000) }
        guard !task.isRunning, task.terminationReason == .exit else { return 0 }
        let choice = Int(task.terminationStatus) - 100
        return choices.contains(where: { $0.id == choice }) ? UInt32(choice) : 0
    }
    #endif
}
