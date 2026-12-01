import AppKit

enum FillDesktopAction: Equatable, Sendable {
    case color(red: UInt8, green: UInt8, blue: UInt8)
    case reset

    init?(wireValue: [UInt8]) {
        switch wireValue.count {
        case 0: self = .reset
        case 3: self = .color(red: wireValue[0], green: wireValue[1], blue: wireValue[2])
        default: return nil
        }
    }

    @MainActor
    var displayColor: NSColor? {
        guard case let .color(red, green, blue) = self else { return nil }
        return NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
                       blue: CGFloat(blue) / 255, alpha: 1)
    }
}

final class FillDesktopSaori {
    private let presentation = FillDesktopPresentation()

    func handle(_ wire: String) -> String {
        Self.handle(wire, apply: presentation.apply)
    }

    static func handle(_ wire: String, apply: (FillDesktopAction) -> Void) -> String {
        guard let request = try? SaoriProtocol.parseRequest(wire), request.version == "SAORI/1.0" else {
            return response(400)
        }
        if request.method == "GET", request.target?.lowercased() == "version" {
            return response(200)
        }
        guard request.method == "EXECUTE", request.target == nil else { return response(400) }
        let securityLevels = request.headers.filter { $0.key.lowercased() == "securitylevel" }.values
        guard !securityLevels.isEmpty, securityLevels.allSatisfy({ $0.lowercased() == "local" }) else {
            return response(311)
        }

        let arguments = request.headers.compactMap { name, value -> (Int, String)? in
            let lowercased = name.lowercased()
            guard lowercased.hasPrefix("argument"), let index = Int(lowercased.dropFirst(8)), index >= 0 else {
                return nil
            }
            return (index, value)
        }.sorted { $0.0 < $1.0 }
        let color = arguments.count == 3 ? arguments.map { component($0.1) } : []
        guard let action = FillDesktopAction(wireValue: color) else { return response(400) }
        apply(action)
        return response(200, includesResult: true)
    }

    /// The Windows module reads three decimal components and clamps them to byte range.
    private static func component(_ value: String) -> UInt8 {
        value.withCString { UInt8(clamping: strtol($0, nil, 10)) }
    }

    private static func response(_ code: Int, includesResult: Bool = false) -> String {
        var headers = ["Charset": "Shift_JIS"]
        if includesResult { headers["Result"] = "" }
        return SaoriProtocol.buildResponse(.init(
            version: "SAORI/1.0", statusCode: code, statusMessage: SaoriProtocol.statusMessage(for: code),
            headers: headers, body: nil
        ))
    }
}

final class FillDesktopPresentation {
    static let windowIdentifier = NSUserInterfaceItemIdentifier("OurinFillDesktop")

    private let owner = UUID()
    private let testEffect: ((FillDesktopAction) -> Void)?

    init(testEffect: ((FillDesktopAction) -> Void)? = nil) {
        self.testEffect = testEffect
    }

    func apply(_ effect: FillDesktopAction) {
        if let testEffect {
            testEffect(effect)
            return
        }
        DispatchQueue.main.async { [owner] in
            FillDesktopWindows.shared.apply(effect, owner: owner)
        }
    }

    func remove() {
        guard testEffect == nil else { return }
        DispatchQueue.main.async { [owner] in
            FillDesktopWindows.shared.remove(owner: owner)
        }
    }

    deinit { remove() }
}

@MainActor
final class FillDesktopColorView: NSView {
    var color: NSColor {
        didSet { needsDisplay = true }
    }

    init(frame: NSRect, color: NSColor) {
        self.color = color
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("programmatic view") }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath.fill(dirtyRect)
    }
}

/// Color the primary desktop with a noninteractive window above the wallpaper
/// and below desktop icons. Closing the window reveals the existing desktop.
@MainActor
private final class FillDesktopWindows {
    static let shared = FillDesktopWindows()

    private var owner: UUID?
    private var color: NSColor?
    private var overlay: (window: NSWindow, view: FillDesktopColorView)?
    private var screenObserver: NSObjectProtocol?

    func apply(_ effect: FillDesktopAction, owner: UUID) {
        guard let color = effect.displayColor else {
            clear()
            return
        }
        self.owner = owner
        self.color = color
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                DispatchQueue.main.async { self?.show() }
            }
        }
        show()
    }

    func remove(owner: UUID) {
        if self.owner == owner { clear() }
    }

    private func clear() {
        owner = nil
        color = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        overlay?.window.orderOut(nil)
        overlay = nil
    }

    private func show() {
        guard let color else { return }
        // The original FillRect uses SM_CXSCREEN and SM_CYSCREEN, the primary screen.
        guard let screen = NSScreen.screens.first else {
            overlay?.window.orderOut(nil)
            return
        }
        if overlay == nil {
            let desktop = CGWindowLevelForKey(.desktopWindow)
            let icons = CGWindowLevelForKey(.desktopIconWindow)
            let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered,
                                  defer: false, screen: nil)
            window.identifier = FillDesktopPresentation.windowIdentifier
            window.level = .init(rawValue: Int(min(desktop + 1, icons - 1)))
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.isReleasedWhenClosed = false
            let view = FillDesktopColorView(frame: NSRect(origin: .zero, size: screen.frame.size), color: color)
            window.contentView = view
            overlay = (window, view)
        }
        overlay?.view.color = color
        overlay?.window.setFrame(screen.frame, display: true)
        overlay?.window.orderFrontRegardless()
    }
}
