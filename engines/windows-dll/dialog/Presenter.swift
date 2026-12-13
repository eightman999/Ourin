import AppKit

/// This small AppKit program has no access to guest code or the ghost folder.
/// Only a bounded, plain-text prompt is received. There is no text input.
@MainActor
enum DLLDialogPresenter {
    static func show(_ item: WindowsDLLDialog, timeLimit: TimeInterval = 30) -> Int {
        guard item.isValid else { return 0 }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let owner = getppid()
        let alert = NSAlert()
        alert.messageText = "Ourin  ·  Windows DLL"
        alert.informativeText = "呼び出し元  " + WindowsDLLDialog.plainText(item.source)
            + "\nこの選択は DLL に返されます。30 秒で応答せず閉じます。"
        alert.icon = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "DLL のメッセージ")
        let buttons = item.choices
        for choice in buttons {
            let button = alert.addButton(withTitle: choice.title)
            button.keyEquivalent = choice.id == 2 ? "\u{1b}" : ""
        }
        let preferred = item.defaultButtonIndex
        if buttons.indices.contains(preferred) {
            alert.window.defaultButtonCell = alert.buttons[preferred].cell as? NSButtonCell
        } else {
            alert.window.defaultButtonCell = nil
        }
        // The caller's caption stays inside this region, away from the name
        // of the program. Long messages scroll instead of resizing the window.
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 355, height: 148))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 6, height: 8)
        text.textContainer?.widthTracksTextView = true
        let caption = WindowsDLLDialog.plainText(item.caption)
        let message = WindowsDLLDialog.plainText(item.message.replacingOccurrences(of: "\r\n", with: "\n"), multiline: true)
        let content = NSMutableAttributedString()
        if !caption.isEmpty {
            content.append(NSAttributedString(string: caption + "\n\n", attributes: [
                .font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.labelColor
            ]))
        }
        content.append(NSAttributedString(string: message, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor
        ]))
        text.textStorage?.setAttributedString(content)
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.window.title = "Ourin"
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let limit = ProcessInfo.processInfo.systemUptime + min(30, timeLimit)
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            if getppid() != owner || ProcessInfo.processInfo.systemUptime >= limit {
                NSApplication.shared.abortModal()
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        application.activate(ignoringOtherApps: true)
        let outcome = alert.runModal()
        let i = outcome.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard buttons.indices.contains(i) else { return 0 }
        return buttons[i].id
    }
}
