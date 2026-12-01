import AppKit
import Testing
@testable import Ourin

@MainActor
struct EventPayloadPropertyTests {
    private func sequences<T>(_ items: [T]) -> [[T]] {
        [[]] + items.map { [$0] } + items.flatMap { first in items.map { [first, $0] } }
    }

    // Fixes: 4b3f3a3, 1ec2fcb, 7a37f6f.
    @Test func fileAndDirectoryReferencesPreserveEachKindsInputOrder() throws {
        let root = try TestGhostFixture.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let specs = [("文章.txt", "text/plain"), ("絵.png", "image/png"), ("資料", ""), ("追加", "")]
        let inputs = specs.map { (root.appendingPathComponent($0.0, isDirectory: $0.1.isEmpty), $0.1) }
        for (url, mime) in inputs {
            if mime.isEmpty {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try Data().write(to: url)
            }
        }
        for list in sequences(inputs) {
            let partition = DragDropReceiverView.classifyFileURLs(list.map { $0.0 })
            let files = list.filter { !$0.1.isEmpty }
            let directories = list.filter { $0.1.isEmpty }.map { $0.0 }
            #expect(partition.files == files.map { $0.0 })
            #expect(partition.directories == directories)
            for scope in [0, 1, 10] {
                let filePaths = files.map { $0.0.path }.joined(separator: "\u{1}")
                let dirPaths = directories.map(\.path).joined(separator: "\u{1}")
                let mimeTypes = files.map { $0.1 }.joined(separator: "\u{1}")
                let dropped = DragDropReceiverView.fileDropReferences(for: partition.files, scopeID: scope)
                let hovering = DragDropReceiverView.fileDroppingReferences(for: partition.files, scopeID: scope)
                let dirs = DragDropReceiverView.directoryDropReferences(for: partition.directories, scopeID: scope)
                #expect(EventReferenceTable.params(forEvent: "OnFileDrop", refs: dropped) ==
                        ["Reference0": filePaths, "Reference1": String(scope), "Reference2": mimeTypes])
                #expect(EventReferenceTable.params(forEvent: "OnFileDropping", refs: hovering) ==
                        ["Reference0": filePaths, "Reference1": String(scope)])
                #expect(EventReferenceTable.params(forEvent: "OnDirectoryDrop", refs: dirs) ==
                        ["Reference0": dirPaths, "Reference1": String(scope)])
            }
        }
    }

    // Fixes: 2c608a0.
    @Test func otherObjectsKeepNamesAndTypeIDsInParallel() {
        let objects = [("資料", "org.example.document"), ("鈴", "org.example.bell")]
        for list in sequences(objects) {
            let items = list.map { name, type in
                let item = NSPasteboardItem()
                item.setString(name, forType: NSPasteboard.PasteboardType(type))
                return item
            }
            let named = DragDropReceiverView.otherObjectDropReferences(for: items, scopeID: 2)
            let wire = EventReferenceTable.params(forEvent: "OnOtherObjectDropped", refs: named)
            #expect(wire == ["Reference0": "2",
                             "Reference1": list.map { $0.0 }.joined(separator: "\u{1}"),
                             "Reference2": list.map { $0.1 }.joined(separator: "\u{1}")])
        }
    }

    // Fixes: 13c71c3.
    @Test func aggregatedUpdatesRetainOneNumberedReferencePerTarget() {
        let ghost = UpdateResultRecord(target: "ghost", targetName: "桜", reason: "changed", fileList: "a,b", failedFile: nil)
        let shell = UpdateResultRecord(target: "shell", targetName: "鈴", reason: "none", fileList: "", failedFile: nil)
        let balloon = UpdateResultRecord(target: "balloon", targetName: "雲", reason: "network", fileList: "", failedFile: "b.txt")
        let examples = [(ghost, ["ghost", "OK", "2"]), (shell, ["shell", "OK", "0"]), (balloon, ["balloon", "NG", "network", "b.txt"])]
        for list in sequences(examples) {
            let result = GhostManager.updateResultEventPayload(records: list.map { $0.0 })
            #expect(result.basic.count == list.count)
            #expect(result.extended.count == list.count)
            for (i, pair) in list.enumerated() {
                let (record, fields) = pair
                #expect(result.basic["Reference\(i)"] == fields.joined(separator: "\u{1}"))
                #expect(result.extended["Reference\(i)"] == ([record.targetName] + fields).joined(separator: "\u{1}"))
            }
        }
    }

    // Fixes: 96da994.
    @Test func choiceDispatchPreservesLabelsAndReferences() {
        for refs in sequences(["", "桜", "OnReference"]) {
            for label in ["", "選択肢"] {
                for id in ["OnTest", "On鈴"] {
                    #expect(GhostManager.choiceSelectionDispatch(title: label, action: .event(id: id, references: refs))
                            == .directEvent(id: id, references: refs))
                }
                for id in ["Select", "鈴", "onTest"] {
                    #expect(GhostManager.choiceSelectionDispatch(title: label, action: .event(id: id, references: refs))
                            == .choiceEvents(label: label, choiceID: id, extendedReferences: refs))
                }
            }
        }
    }

    // Each row pins the fields changed by its historical fix, independently of the runtime table.
    // Fixes: 31b39d6, 7f40091, 057d3e6, 97ba39f, 7da9536, d1cd10e, 6eceabf, 1b72550, 3736195, 1102e7e.
    // Fixes: a2cc14e, 09910be, c2e7418, 7aae994, ace21d0, 258508f, 03c2f3c, 73f9a95, 8c50dad, bfb532b.
    @Test func legacyEventFieldsKeepTheirWireSlotsWithOptionalReferences() throws {
        let contracts: [(EventID, [Int: String])] = [
            (.OnBoot, [0: "shellName", 6: "haltReason", 7: "previousGhostName"]),
            (.OnVanished, [0: "ghostName", 1: "vanishSelectedScript", 2: "vanishedGhostName", 7: "shellName"]),
            (.OnGhostCallComplete, [0: "calledGhostMainName", 1: "calledBootScript", 7: "calledShellName"]),
            (.OnOtherGhostBooted, [0: "ghostName", 2: "ghostNameSSP", 7: "shellName"]),
            (.OnOtherGhostChanged, [0: "prevGhostName", 1: "nextGhostName", 14: "prevShellName", 15: "nextShellName"]),
            (.OnSysResume, [0: "reason"]),
            (.OnLanguageChange, [0: "languageName", 1: "languageID", 2: "resourcePath", 3: "helpURL"]),
            (.OnSSTPBreak, [0: "script", 1: "scope", 2: "breakPosition"]),
            (.OnRaisePluginFailure, [0: "reason", 1: "plugin", 2: "event"]),
            (.OnUpdateProcessExec, [0: "executionReason"]),
            (.OnUpdateOnDownloadBegin, [0: "filename", 1: "fileIndex", 2: "fileCountMinusOne", 3: "targetType", 4: "executionReason"]),
            (.OnArchiveComplete, [0: "eventID", 1: "fileCount", 2: "compressedSize", 3: "uncompressedSize"]),
            (.OnExtractArchiveFailure, [0: "eventID", 1: "error"]),
            (.OnWallpaperChange, [0: "filePath"]),
            (.OnReadmeOpenFailure, [0: "type", 1: "name", 2: "path"]),
            (.OnAnchorSelectEx, [0: "label", 1: "anchorID", 2: "extInfo"]),
            (.OnBalloonTimeout, [0: "displayedScript", 1: "remainingTime"]),
            (.OnVoiceRecognitionWord, [0: "scopeID", 1: "word"]),
            (.OnRSSComplete, [0: "siteName", 1: "url", 2: "item"]),
            (.OnMusicPlay, [0: "title", 1: "artist"])
        ]
        for (event, fields) in contracts {
            let declared = try #require(EventReferenceTable.specs[event.rawValue]?.references)
            for (slot, label) in fields {
                try #require(declared.firstIndex(of: label) == slot, "\(event.rawValue).\(label)")
            }
            var cases: [(input: [String: String], wire: [String: String])] = [([:], [:])]
            for (slot, label) in fields.sorted(by: { $0.key < $1.key }) {
                let key = "Reference\(slot)"
                let value = slot.isMultiple(of: 2) ? "" : "鈴\(slot)"
                let previous = cases
                for (input, expected) in previous {
                    var wire = expected
                    wire[key] = value
                    for name in [label, key] {
                        var withField = input
                        withField[name] = value
                        cases.append((withField, wire))
                    }
                }
            }
            for (input, wire) in cases {
                #expect(ShioriEvent(id: event, refs: input).params == wire, "\(event.rawValue) \(input)")
            }
        }
    }
}
