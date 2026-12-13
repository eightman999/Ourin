import AppKit

/// Native counterpart of ryu's graph SAORI. One instance per registry/ghost.
/// Only the immutable, explicitly approved hanayu.txt snapshot is consulted.
/// No hanayud.txt, background images, DLL code, or paths from requests are used.
final class HanayuSaori {
    enum Style: String { case bar, line, radar }
    struct Sample: Sendable {
        let label: String
        let value: Int
    }
    struct Graph: Sendable {
        let title: String
        let style: Style
        let maximum: Int
        let samples: [Sample]
    }

    private let owner = UUID()
    private let settings: [String: [String: String]]
    private let ghostRoot: URL?
    private let usage: (URL) -> Sample?

    static func make(entry: WindowsDLLConfiguration.Entry, ghostRoot: URL?) throws -> HanayuSaori {
        guard entry.role == .saori, entry.allowGUI == true, entry.managed != true,
              entry.validEmulatorOptions, entry.dependencies == nil,
              (entry.path as NSString).lastPathComponent.lowercased() == "hanayu.dll" else {
            throw SaoriLoaderError.moduleLoadFailed("hanayu")
        }
        let resources = try WindowsDLLPermissions.resourceSnapshots(for: entry)
        let data = resources.first(where: { $0.path.lowercased() == "hanayu.txt" })?.bytes
        return try HanayuSaori(configuration: data, ghostRoot: ghostRoot)
    }

    init(configuration: Data?, ghostRoot: URL?, usage: @escaping (URL) -> Sample? = HanayuSaori.usageForGhost) throws {
        self.ghostRoot = ghostRoot
        self.usage = usage
        settings = try Self.parse(configuration)
    }

    // SSP 2.9.11 takes usetime from baseware statistics. Ourin keeps totals
    // per ghost, not a day-by-day history; explicitly label this distinction.
    private static func usageForGhost(_ root: URL) -> Sample? {
        var directory = root
        if root.lastPathComponent.lowercased() == "master",
           root.deletingLastPathComponent().lastPathComponent.lowercased() == "ghost" {
            directory = root.deletingLastPathComponent().deletingLastPathComponent()
        }
        let key = directory.standardizedFileURL.path
        guard let record = RateOfUseStore.shared.snapshots().first(where: { $0.id == key }) else { return nil }
        return Sample(label: "累計（分）", value: record.activeMinutes)
    }

    // The compatibility module's reader recognizes named brace blocks,
    // comma/equal separators and // comments. Parse display metadata only.
    private static func parse(_ data: Data?) throws -> [String: [String: String]] {
        guard let data else { return [:] }
        let invalid = SaoriLoaderError.moduleLoadFailed("hanayu.txt")
        guard data.count <= 256 * 1024,
              let text = String(data: data, encoding: .utf8) ?? (try? SaoriProtocol.decode(data, charset: "Shift_JIS")),
              !text.contains("\0") else { throw invalid }
        var blocks: [String: [String: String]] = [:]
        var current: String?
        var opened = false
        for raw in text.drop(while: { $0 == "\u{feff}" }).split(whereSeparator: \.isNewline) {
            let content = raw.range(of: "//").map { raw[..<$0.lowerBound] } ?? raw
            let line = content.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard line.utf8.count <= 1024 else { throw invalid }
            if line == "}" {
                guard opened else { throw invalid }
                opened = false
                current = nil
            } else if line == "{" {
                guard current != nil, !opened else { throw invalid }
                opened = true
            } else if let split = line.firstIndex(where: { $0 == "," || $0 == "=" }) {
                guard let current, opened else { throw invalid }
                let key = line[..<split].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
                if ["graph", "title", "max"].contains(key) { blocks[current, default: [:]][key] = value }
            } else {
                guard current == nil, blocks.count < 128 else { throw invalid }
                opened = line.hasSuffix("{")
                let name = line.dropLast(opened ? 1 : 0).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, blocks[name] == nil else { throw invalid }
                current = name
                blocks[name] = [:]
            }
        }
        guard current == nil else { throw invalid }
        return blocks
    }

    func handle(_ wire: String) -> String {
        guard wire.utf8.count <= 64 * 1024, let request = try? SaoriProtocol.parseRequest(wire),
              request.version == "SAORI/1.0" else { return Self.response(400) }
        if request.method == "GET", request.target?.lowercased() == "version" { return Self.response(200) }
        guard request.method == "EXECUTE", request.target == nil else { return Self.response(400) }
        // YAYA FUNCTIONEX omits SecurityLevel for local calls.
        guard request.headers.allSatisfy({ $0.key.lowercased() != "securitylevel" || $0.value.lowercased() == "local" })
        else { return Self.response(311) }
        let count = request.headers.keys.filter { $0.lowercased().hasPrefix("argument") }.count
        guard (1...130).contains(count) else { return Self.response(400) }
        let args = (0..<count).compactMap { request.headerValue("Argument\($0)") }
        guard args.count == count else { return Self.response(400) }
        if args == ["hide"] { hide(); return Self.response(200) }
        guard args[0] == "show", let ghostRoot, let graph = graph(args, ghost: ghostRoot) else {
            return Self.response(400)
        }
        DispatchQueue.main.async { [owner] in HanayuWindows.shared.show(graph, owner: owner) }
        return Self.response(200)
    }

    private func graph(_ args: [String], ghost: URL) -> Graph? {
        guard args.count >= 2, args.count.isMultiple(of: 2) else { return nil }
        let section = args[1]
        let block = settings[section]
        if args.count == 2, section == "usetime" || block?["graph"] == "usetime" {
            guard let point = usage(ghost) else { return nil }
            return Graph(title: block?["title"] ?? "使用時間", style: .bar, maximum: max(point.value, 1), samples: [point])
        }
        guard args.count >= 4, let kind = block?["graph"], let style = Style(rawValue: kind) else { return nil }
        var samples: [Sample] = []
        for index in stride(from: 2, to: args.count, by: 2) {
            guard args[index].utf8.count <= 256, let value = Int32(args[index + 1]), value >= 0 else { return nil }
            samples.append(Sample(label: args[index], value: Int(value)))
        }
        guard style != .radar || (3...16).contains(samples.count) else { return nil }
        let maximum: Int
        if let raw = block?["max"] {
            guard let value = Int32(raw), value > 0 else { return nil }
            maximum = Int(value)
        } else {
            maximum = max(samples.map(\.value).max() ?? 0, 1)
        }
        return Graph(title: block?["title"] ?? section, style: style, maximum: maximum, samples: samples)
    }

    private static func response(_ code: Int) -> String {
        SaoriProtocol.buildResponse(.init(version: "SAORI/1.0", statusCode: code,
            statusMessage: SaoriProtocol.statusMessage(for: code), headers: ["Charset": "UTF-8"], body: nil))
    }

    private func hide() {
        DispatchQueue.main.async { [owner] in HanayuWindows.shared.hide(owner: owner) }
    }

    deinit { hide() }
}

@MainActor
private final class HanayuWindows {
    static let shared = HanayuWindows()
    private var windows: [UUID: NSWindow] = [:]

    func show(_ graph: HanayuSaori.Graph, owner: UUID) {
        let window: NSWindow
        if let existing = windows[owner] { window = existing }
        else {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 350),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.minSize = NSSize(width: 380, height: 300)
            window.center()
            windows[owner] = window
        }
        window.title = "Ourin · " + String(graph.title.prefix(100))
        window.contentView = HanayuGraphView(graph: graph)
        window.orderFront(nil)
    }

    func hide(owner: UUID) {
        windows.removeValue(forKey: owner)?.close()
    }
}

@MainActor
final class HanayuGraphView: NSView {
    let graph: HanayuSaori.Graph
    init(graph: HanayuSaori.Graph) {
        self.graph = graph
        super.init(frame: NSRect(x: 0, y: 0, width: 510, height: 350))
        setAccessibilityLabel(graph.title)
        setAccessibilityHelp(graph.samples.map { "\($0.label) \($0.value)" }.joined(separator: "、"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("programmatic view") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath.fill(bounds)
        guard bounds.width > 120, bounds.height > 120 else { return }
        let area = bounds.insetBy(dx: 44, dy: 42)
        let count = graph.samples.count
        let step = area.width / CGFloat(count)
        let path = NSBezierPath()
        let color = NSColor.systemTeal
        let radar = graph.style == .radar
        let radius = min(area.width, area.height) / 2
        func position(_ index: Int, _ fraction: CGFloat) -> NSPoint {
            if radar {
                let angle = .pi / 2 - CGFloat(index) * 2 * .pi / CGFloat(count)
                return NSPoint(x: area.midX + cos(angle) * radius * fraction, y: area.midY + sin(angle) * radius * fraction)
            }
            return NSPoint(x: area.minX + step * (CGFloat(index) + 0.5), y: area.minY + area.height * fraction)
        }
        func label(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat) {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingTail
            (text as NSString).draw(in: NSRect(x: x - width / 2, y: y, width: width, height: 18),
                                    withAttributes: [.paragraphStyle: style, .foregroundColor: NSColor.labelColor,
                                                      .font: NSFont.systemFont(ofSize: 12)])
        }
        for index in 0...4 {
            let fraction = CGFloat(index) / 4
            let grid = NSBezierPath()
            if radar {
                for i in graph.samples.indices {
                    let p = position(i, fraction)
                    if i == 0 { grid.move(to: p) } else { grid.line(to: p) }
                }
                grid.close()
            } else {
                let y = area.minY + area.height * fraction
                grid.move(to: NSPoint(x: area.minX, y: y))
                grid.line(to: NSPoint(x: area.maxX, y: y))
                label(String(format: "%g", Double(graph.maximum) * Double(fraction)), x: 21, y: y - 8, width: 42)
            }
            NSColor.separatorColor.setStroke()
            grid.stroke()
        }
        for (i, sample) in graph.samples.enumerated() {
            let point = position(i, min(CGFloat(sample.value) / CGFloat(graph.maximum), 1))
            color.setFill()
            if graph.style == .bar {
                let width = min(72, step * 0.7)
                NSBezierPath.fill(NSRect(x: point.x - width / 2, y: area.minY, width: width, height: point.y - area.minY))
            } else {
                if i == 0 { path.move(to: point) } else { path.line(to: point) }
                NSBezierPath(ovalIn: NSRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)).fill()
            }
            if radar {
                let anchor = position(i, 1.16)
                label("\(sample.label) \(sample.value)", x: anchor.x, y: anchor.y - 8, width: 88)
            } else if i.isMultiple(of: max(1, Int(ceil(54 / step)))) {
                label(sample.label, x: point.x, y: area.minY - 24, width: max(54, step))
                label(String(sample.value), x: point.x, y: point.y + 4, width: max(54, step))
            }
        }
        if radar {
            path.close()
            color.withAlphaComponent(0.14).setFill()
            path.fill()
        }
        path.lineWidth = 2
        color.setStroke()
        path.stroke()
    }
}
