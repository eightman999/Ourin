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
        if !multiline, let index = options.balloonID.flatMap(Int.init),
           let image = manager?.balloonImageLoader?.loadSurface(index: index, type: "c") {
            alert.icon = image
        }
        if multiline {
            let background = textAreaBackground()
            let scroll = NSScrollView(frame: background?.inputRect ?? NSRect(x: 0, y: 0, width: 400, height: 160))
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = background == nil ? .bezelBorder : .noBorder
            scroll.drawsBackground = background == nil
            let view = TextAreaInputView(frame: NSRect(origin: .zero, size: scroll.contentSize))
            view.isRichText = false
            view.allowsUndo = true
            view.isVerticallyResizable = true
            view.autoresizingMask = [.width]
            view.textContainer?.widthTracksTextView = true
            if let background {
                view.drawsBackground = false
                view.textContainerInset = .zero
                view.textContainer?.lineFragmentPadding = 0
                view.font = background.font
                view.textColor = background.textColor
            }
            view.string = options.limited(text.replacingOccurrences(of: "\u{1}", with: "\n"))
            view.placeholder = placeholder.replacingOccurrences(of: "\u{1}", with: "\n")
            view.limit = options.limit
            view.onSubmit = { [weak self] in self?.finish(submitted: true) }
            scroll.documentView = view
            area = view
            if let background {
                let panel = NSView(frame: NSRect(origin: .zero, size: background.size))
                let picture = NSImageView(frame: panel.bounds)
                picture.image = background.image
                picture.imageScaling = .scaleAxesIndependently
                panel.addSubview(picture)
                panel.addSubview(scroll)
                alert.accessoryView = panel
            } else {
                alert.accessoryView = scroll
            }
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

    private struct TextAreaBackground {
        let image: NSImage
        let size: NSSize
        let inputRect: NSRect
        let font: NSFont
        let textColor: NSColor
    }

    private func textAreaBackground() -> TextAreaBackground? {
        guard let manager, let loader = manager.balloonImageLoader else { return nil }
        let scope = manager.currentScope
        let balloon = manager.balloonViewModels[scope]
        let inputImage = loader.loadSurface(index: options.balloonID.flatMap(Int.init) ?? 5, type: "c")
        let balloonID = balloon?.balloonID ?? manager.characterViewModels[scope]?.currentBalloonID ?? 0
        guard let image = inputImage ?? BalloonView.loadBackgroundImage(loader: loader, index: balloonID, scope: scope),
              image.size.width >= 2, image.size.height >= 2 else { return nil }

        let bounds = NSRect(origin: .zero, size: image.size)
        let config = manager.balloonConfig
        let textArea: NSRect
        if let config, inputImage != nil {
            textArea = NSRect(x: config.communicateBoxX, y: config.communicateBoxY,
                              width: max(0, config.communicateBoxWidth), height: max(0, config.communicateBoxHeight))
                .intersection(bounds)
        } else if let config {
            textArea = BalloonView.validTextRect(for: config, size: image.size)
        } else {
            textArea = bounds
        }
        guard !textArea.isEmpty else { return nil }
        let screen = manager.characterWindows[scope]?.screen ?? NSScreen.main
        let usable = screen?.visibleFrame.size ?? image.size
        let scale = min(1, usable.width * 0.85 / bounds.width, usable.height * 0.75 / bounds.height)
        let size = NSSize(width: bounds.width * scale, height: bounds.height * scale)
        let inputRect = NSRect(x: textArea.minX * scale, y: (bounds.height - textArea.maxY) * scale,
                               width: textArea.width * scale, height: textArea.height * scale)
        let style = balloon?.textStyle
        let pointSize = max(1, CGFloat(config?.fontHeight ?? 12))
        let defaultFont = config.flatMap { NSFont(name: $0.fontName, size: pointSize) } ?? .systemFont(ofSize: pointSize)
        let font = style?.measurementFont ?? defaultFont
        let sizedFont = scale < 1 ? (NSFont(descriptor: font.fontDescriptor, size: font.pointSize * scale) ?? font) : font
        return TextAreaBackground(image: image, size: size, inputRect: inputRect, font: sizedFont,
                                  textColor: style?.color ?? config?.fontColor ?? .textColor)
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
