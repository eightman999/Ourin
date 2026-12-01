import AppKit

extension GhostManager {
    func openScriptTextDialog(id: String, multiline: Bool, timeoutMs: Int?, text: String,
                              placeholder: String, options: InputDialogOptions) {
        if !multiline {
            _ = requestDialogEvent(eventID: "OnInputbox.autocomplete", references: [id, text])
        }
        closeScriptTextDialogs(id: id, multiline: multiline)
        let dialog = ScriptTextDialog(manager: self, id: id, multiline: multiline, options: options, timeoutMs: timeoutMs)
        scriptTextDialogs.append(dialog)
        dialog.present(text: text, placeholder: placeholder)
    }

    func closeScriptTextDialogs(id: String, multiline: Bool) {
        for dialog in scriptTextDialogs where dialog.multiline == multiline &&
            (id == "__SYSTEM_ALL_INPUT__" || dialog.id.caseInsensitiveCompare(id) == .orderedSame) {
            dialog.dismiss()
        }
    }
}

/// Modeless so a subsequent SakuraScript close command can run while the user is typing.
final class ScriptTextDialog: NSObject, NSTextFieldDelegate {
    let id: String
    let multiline: Bool
    let alert = NSAlert()
    private weak var manager: GhostManager?
    private let options: GhostManager.InputDialogOptions
    private let timeoutMs: Int?
    private var timer: Timer?
    private var field: NSTextField?
    private var area: TextAreaInputView?

    init(manager: GhostManager, id: String, multiline: Bool, options: GhostManager.InputDialogOptions, timeoutMs: Int?) {
        self.manager = manager
        self.id = id
        self.multiline = multiline
        self.options = options
        self.timeoutMs = timeoutMs
    }

    func present(text: String, placeholder: String) {
        alert.messageText = NSLocalizedString("Input", comment: "input dialog title")
        if let index = options.balloonID.flatMap(Int.init) ?? (multiline ? 5 : nil),
           let image = manager?.balloonImageLoader?.loadSurface(index: index, type: "c") {
            alert.icon = image
        }
        if multiline {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 160))
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            let view = TextAreaInputView(frame: scroll.bounds)
            view.isRichText = false
            view.allowsUndo = true
            view.isVerticallyResizable = true
            view.autoresizingMask = [.width]
            view.textContainer?.widthTracksTextView = true
            view.string = options.limited(text.replacingOccurrences(of: "\u{1}", with: "\n"))
            view.placeholder = placeholder.replacingOccurrences(of: "\u{1}", with: "\n")
            view.limit = options.limit
            view.onSubmit = { [weak self] in self?.finish(submitted: true) }
            scroll.documentView = view
            area = view
            alert.accessoryView = scroll
        } else {
            let view = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
            view.stringValue = options.limited(text)
            view.placeholderString = placeholder
            view.delegate = self
            field = view
            alert.accessoryView = view
        }
        for label in [NSLocalizedString("OK", comment: "OK"), NSLocalizedString("Cancel", comment: "Cancel")] {
            let button = alert.addButton(withTitle: label)
            button.target = self
            button.action = #selector(pressed(_:))
        }
        alert.layout()
        let window = alert.window
        window.level = .floating
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(area as NSView? ?? field)
        restartTimeout()
    }

    func controlTextDidChange(_ notification: Notification) {
        if let field, let limit = options.limit, field.stringValue.count > limit {
            field.stringValue = options.limited(field.stringValue)
        }
    }

    @objc private func pressed(_ button: NSButton) {
        finish(submitted: button === alert.buttons.first)
    }

    private func restartTimeout() {
        timer?.invalidate()
        guard let timeoutMs, timeoutMs > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Double(timeoutMs) / 1000, repeats: false) { [weak self] _ in
            self?.finish(submitted: false, timedOut: true)
        }
    }

    func dismiss() {
        timer?.invalidate()
        timer = nil
        alert.window.orderOut(nil)
        manager?.scriptTextDialogs.removeAll { $0 === self }
    }

    private func finish(submitted: Bool, timedOut: Bool = false) {
        guard let manager, manager.scriptTextDialogs.contains(where: { $0 === self }) else { return }
        let text = options.limited(area?.string ?? field?.stringValue ?? "")
        if submitted && options.noClose {
            if !options.noClear {
                area?.string = ""
                field?.stringValue = ""
            }
            restartTimeout()
        } else {
            dismiss()
        }
        if multiline {
            let wire = text.replacingOccurrences(of: "\r\n", with: "\u{1}")
                .replacingOccurrences(of: "\r", with: "\u{1}").replacingOccurrences(of: "\n", with: "\u{1}")
            if !submitted {
                _ = manager.requestDialogEvent(eventID: "OnTextAreaInputCancel", references: [id, timedOut ? "timeout" : "close", wire] + options.references)
            } else if id.lowercased().hasPrefix("on") {
                _ = manager.requestDialogEvent(eventID: id, references: [wire, ""] + options.references)
            } else {
                _ = manager.requestDialogEvent(eventID: "OnTextAreaInput", references: [id, wire, ""] + options.references)
            }
        } else if submitted {
            manager.emitUserInput(id: id, value: text, options: options)
        } else {
            manager.emitUserInputCancel(id: id, timedOut: timedOut, options: options)
        }
    }
}

/// textareabox の入力欄。Ctrl+Return（⌘+Return）で決定し、--limit を改行込みで数え、空欄に placeholder を出す。
final class TextAreaInputView: NSTextView {
    var onSubmit: (() -> Void)?
    var limit: Int?
    var placeholder: String = "" {
        didSet { needsDisplay = true }
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isReturn, modifiers.contains(.control) || modifiers.contains(.command) {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else { return false }
        guard let limit, let replacementString else { return true }
        let current = string as NSString
        let next = current.replacingCharacters(in: affectedCharRange, with: replacementString)
        return next.count <= limit
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let inset = textContainerInset
        let padding = textContainer?.lineFragmentPadding ?? 0
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.placeholderTextColor
        ]
        (placeholder as NSString).draw(
            in: NSRect(x: inset.width + padding, y: inset.height,
                       width: bounds.width - inset.width * 2 - padding * 2,
                       height: bounds.height - inset.height * 2),
            withAttributes: attributes
        )
    }
}
