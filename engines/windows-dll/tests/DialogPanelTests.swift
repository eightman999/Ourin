import AppKit

/// Runs in a disposable process. No UI scripting, Accessibility access, or
/// other application's windows are involved. The production entry point is
/// not linked into this test executable.
@main
@MainActor
enum PanelTests {
    static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    static func click(_ title: String, request: WindowsDLLDialog, expected: Int, checkDefault: Bool = false) {
        var seen = false
        let check = Timer(timeInterval: 0.20, repeats: true) { timer in
            guard let window = NSApplication.shared.modalWindow, window.isVisible, window.windowNumber > 0,
                  let contents = window.contentView,
                  NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else { return }
            let elements = MainActor.assumeIsolated { descendants(contents) }
            guard let button = elements.compactMap({ $0 as? NSButton }).first(where: { $0.title == title && $0.isEnabled }),
                  let text = elements.compactMap({ $0 as? NSTextView }).first(where: {
                      $0.string.contains(checkDefault ? request.message : "桜と鈴")
                  }) else { return }
            precondition(!text.isEditable && !text.string.contains("\u{202e}"))
            if checkDefault { precondition(window.defaultButtonCell === button.cell) }
            seen = true
            timer.invalidate()
            button.performClick(nil)
        }
        RunLoop.main.add(check, forMode: .modalPanel)
        defer { check.invalidate() }
        let result = DLLDialogPresenter.show(request, timeLimit: 4)
        guard seen, result == expected else {
            print("FAIL visible=\(seen) result=\(result) expected=\(expected)")
            exit(1)
        }
        print("PASS \(title) -> \(result)")
    }

    static func main() {
        // Only in this test executable. The production presenter has no
        // simulated-input option. Accept the in-tree fixtures' prompts only.
        if CommandLine.arguments.dropFirst().first == "--wire" {
            guard let dialog = try? JSONDecoder().decode(WindowsDLLDialog.self, from: FileHandle.standardInput.readDataToEndOfFile()),
                  dialog.isValid, dialog.source == "fixture.dll",
                  ["質問\n\n確認しますか？", "確認しますか？", "本文", "続けますか？",
                   "質問\n\n確認しますか？\n\n補足情報\n\n注意事項",
                   "質問\n\n確認しますか？\n\n注意事項\n\n補足情報",
                   "質問\n\n確認しますか？\n\nA表Z\n\n末尾"].contains(dialog.message),
                  dialog.choices.indices.contains(dialog.defaultButtonIndex) else { exit(2) }
            let choice = dialog.choices[dialog.defaultButtonIndex]
            click(choice.title, request: dialog, expected: choice.id, checkDefault: true)
            return
        }
        let request = WindowsDLLDialog(source: "dialog.dll", style: 0x123, caption: "確認", message: "\u{202e}桜と鈴\r\nテスト")
        click("いいえ", request: request, expected: 7)
        click("はい", request: request, expected: 6)
        click("キャンセル", request: request, expected: 2)
        let task = WindowsDLLDialog(source: "task.dll", style: 0x1053f, caption: "選択", message: "桜と鈴")
        click("閉じる", request: task, expected: 8)
        click("キャンセル", request: task, expected: 2)
        guard DLLDialogPresenter.show(request, timeLimit: 0.25) == 0 else { exit(1) }
        print("PASS timeout -> 0")
    }
}
