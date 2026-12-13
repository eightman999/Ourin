import AppKit

/// Ghosts are floating panels. Showing one must not pull the user's current
/// app to another desktop, but a clicked ghost can still receive local keys.
final class GhostInputWindow: NSPanel {
    override var canBecomeKey: Bool { true }

    convenience init(ghostContent: NSViewController) {
        // AppKit needs the panel type at creation, before it orders the
        // first surface or attaches the SwiftUI content.
        self.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                  backing: .buffered, defer: false)
        contentViewController = ghostContent
        becomesKeyOnlyIfNeeded = false
        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if #available(macOS 13, *) {
            behavior.insert(.canJoinAllApplications)
        }
        collectionBehavior = behavior
        hidesOnDeactivate = false
    }
}

/// UKADOC 2.9.45. One keyboard pad per loaded SHIORI, never a global key hook.
final class KeyboardGamepad {
    private static let buttons = ["A", "B", "X", "Y", "LB", "RB", "LSB", "RSB", "Start", "Back",
                                  "DPadUp", "DPadDown", "DPadLeft", "DPadRight"]
    private static let sticks = ["LeftStickX", "LeftStickY", "RightStickX", "RightStickY"]
    private static let triggers = ["LeftTrigger", "RightTrigger"]
    private static let modifiers = ["shift-left": 160, "shift-right": 161, "control-left": 162, "control-right": 163]
    private static let forbidden: Set<Int> = [18, 44, 121, 122]
    private var bindings: [Int: String] = [:]
    private var held: Set<Int> = []
    private var speedKeysHeld: Set<Int> = []
    private var speedKeys: Set<Int> = []

    /// A generic speed key overlaps either side, even if only one side is assigned.
    var speedsUpText: Bool {
        !speedKeysHeld.isEmpty && !speedKeys.contains(where: isAssigned)
    }

    func trackSpeedKey(_ vk: Int, down: Bool, setting: String = "control") {
        if !down {
            speedKeysHeld.remove(vk)
            return
        }
        let name = setting.lowercased()
        let keys: Set<Int>
        switch name {
        case "control", "ctrl", "vk:17": keys = [162, 163]
        case "shift", "vk:16": keys = [160, 161]
        default: keys = Set(Self.keys(name))
        }
        guard keys.contains(vk) else { return }
        speedKeys = keys
        speedKeysHeld.insert(vk)
    }
    var connected: Bool { !bindings.isEmpty }

    // Retain bindings only for the lifetime of a cached runtime, even on cache eviction.
    private static let suspended = NSMapTable<AnyObject, KeyboardGamepad>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )
    func suspend(runtime: GhostShioriRuntime) {
        Self.suspended.setObject(self, forKey: runtime)
    }
    static func restore(runtime: GhostShioriRuntime) -> KeyboardGamepad? {
        let pad = suspended.object(forKey: runtime)
        suspended.removeObject(forKey: runtime)
        return pad
    }

    private static func keys(_ name: String) -> [Int] {
        let key = name.lowercased()
        if let vk = modifiers[key] { return [vk] }
        if key.hasPrefix("vk:"), let vk = Int(key.dropFirst(3)),
           (SspKeyMapping.keyNames[vk] != nil || modifiers.values.contains(vk)), !forbidden.contains(vk) {
            return [vk]
        }
        return SspKeyMapping.keyNames.compactMap { code, label in
            label == key && !forbidden.contains(code) ? code : nil
        }
    }

    private static func target(_ raw: String) -> String? {
        let name = raw.lowercased()
        if let button = buttons.first(where: { $0.lowercased() == name }) { return button }
        if let trigger = triggers.first(where: { $0.lowercased() == name || $0.lowercased() + "+" == name }) {
            return trigger
        }
        if let sign = name.last, sign == "-" || sign == "+",
           let stick = sticks.first(where: { $0.lowercased() == name.dropLast() }) {
            return stick + String(sign)
        }
        return nil
    }

    private func binding(_ vk: Int) -> String? {
        if let specific = bindings[vk] { return specific }
        switch vk {
        case 160, 161: return bindings[16]
        case 162, 163: return bindings[17]
        default: return nil
        }
    }

    func isAssigned(_ vk: Int) -> Bool { binding(vk) != nil }
    private var active: Set<String> { Set(held.compactMap(binding)) }

    func command(_ args: [String], security: ShioriSecurityContext) -> [ShioriEvent] {
        guard security.level == "local", args.count >= 2, args[0].lowercased() == "gamepad" else { return [] }
        let previous = active
        let wasConnected = connected
        switch args[1].lowercased() {
        case "keyassign":
            guard args.count == 4, let target = Self.target(args[3]) else {
                Log.error("[Gamepad] Invalid keyassign target")
                return []
            }
            let keys = Self.keys(args[2])
            guard !keys.isEmpty else {
                Log.error("[Gamepad] Unknown or reserved key")
                return []
            }
            for key in keys { bindings[key] = target }
        case "keyunassign" where args.count == 3:
            for key in Self.keys(args[2]) { bindings[key] = nil }
        case "keyclear" where args.count == 2:
            bindings.removeAll()
        default: return []
        }
        held = held.filter(isAssigned)
        var events = changes(from: previous)
        if connected != wasConnected {
            events.append(GamepadEvent.connection(index: 4, connected: connected))
        }
        return events
    }

    func key(_ vk: Int, down: Bool) -> [ShioriEvent] {
        guard isAssigned(vk), held.contains(vk) != down else { return [] }
        let previous = active
        if down { held.insert(vk) } else { held.remove(vk) }
        return changes(from: previous)
    }

    func releaseAll() -> [ShioriEvent] {
        speedKeysHeld.removeAll()
        guard !held.isEmpty else { return [] }
        let previous = active
        held.removeAll()
        return changes(from: previous)
    }

    private func changes(from previous: Set<String>) -> [ShioriEvent] {
        let current = active
        guard current != previous else { return [] }
        var releases: [ShioriEvent] = [], presses: [ShioriEvent] = []
        for button in Self.buttons where current.contains(button) != previous.contains(button) {
            let down = current.contains(button)
            let event = GamepadEvent.button(index: 4, name: button, down: down)
            if down { presses.append(event) } else { releases.append(event) }
        }
        for axis in Self.sticks + Self.triggers {
            func value(_ set: Set<String>) -> Int {
                if set.contains(axis) { return 255 }
                return (set.contains(axis + "+") ? 32767 : 0) - (set.contains(axis + "-") ? 32767 : 0)
            }
            let raw = value(current)
            guard raw != value(previous) else { continue }
            let event = GamepadEvent.axis(index: 4, name: axis, raw: raw)
            if raw == 0 { releases.append(event) } else { presses.append(event) }
        }
        return releases + presses
    }
}

extension GhostManager {
    func sendKeyboardGamepad(_ events: [ShioriEvent]) {
        for event in events {
            EventBridge.shared.requestScript(event.id, params: event.params, to: self, deferPlayback: true)
        }
    }

    // OnInitialize is NOTIFY. Interpret only allowed gamepad tags, never its Value or arbitrary script.
    func initializeKeyboardGamepad(_ response: ShioriRuntimeResponse?) {
        guard let response, response.ok,
              let script = response.headers?.first(where: { $0.key.lowercased() == "valuenotify" })?.value else { return }
        for case let .command(name, args) in sakuraEngine.parse(script: script, expandEnvironment: false) where name == "!" {
            sendKeyboardGamepad(keyboardGamepad.command(args, security: .local))
        }
    }
}
