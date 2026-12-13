import Foundation
import GameController

/// The SSP wire name is "xinput" for a physical controller, including on macOS.
enum GamepadEvent {
    private static func device(_ index: Int) -> [String: String] {
        ["padIndex": String(index), "source": index == 4 ? "keyboard" : "xinput"]
    }

    static func connection(index: Int, connected: Bool) -> ShioriEvent {
        ShioriEvent(id: connected ? .OnGamepadConnected : .OnGamepadDisconnected, refs: device(index))
    }

    static func button(index: Int, name: String, down: Bool) -> ShioriEvent {
        var refs = device(index)
        refs["button"] = name
        return ShioriEvent(id: down ? .OnGamepadButtonDown : .OnGamepadButtonUp, refs: refs)
    }

    static func axis(index: Int, name: String, raw: Int) -> ShioriEvent {
        var refs = device(index)
        refs["axis"] = name
        refs["raw"] = String(raw)
        refs["normalized"] = String(max(-1.0, Double(raw) / (name.hasSuffix("Trigger") ? 255 : 32767)))
        return ShioriEvent(id: .OnGamepadAxisMove, refs: refs)
    }
}

final class GamepadObserver {
    static let shared = GamepadObserver()
    private init() {}
    private var handler: ((ShioriEvent) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var slots: [ObjectIdentifier: Int] = [:]

    func start(_ handler: @escaping (ShioriEvent) -> Void) {
        stop()
        self.handler = handler
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            self?.connect(controller)
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let self, let controller = note.object as? GCController,
                  let index = self.slots.removeValue(forKey: ObjectIdentifier(controller)) else { return }
            self.handler?(GamepadEvent.connection(index: index, connected: false))
            for other in GCController.controllers() where other !== controller { self.connect(other) }
        })
        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        for controller in GCController.controllers() { connect(controller) }
    }

    func stop() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        slots.removeAll()
        GCController.stopWirelessControllerDiscovery()
        handler = nil
    }

    private func connect(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard slots[id] == nil, let index = (0..<4).first(where: { !slots.values.contains($0) }) else { return }
        slots[id] = index
        controller.handlerQueue = .main
        let emit: (ShioriEvent) -> Void = { [weak self, weak controller] event in
            guard controller != nil, let self, self.slots[id] == index else { return }
            self.handler?(event)
        }
        func button(_ input: GCControllerButtonInput?, _ name: String) {
            input?.pressedChangedHandler = { _, _, down in
                emit(GamepadEvent.button(index: index, name: name, down: down))
            }
        }
        func dpad(_ pad: GCControllerDirectionPad) {
            button(pad.up, "DPadUp")
            button(pad.down, "DPadDown")
            button(pad.left, "DPadLeft")
            button(pad.right, "DPadRight")
        }
        func axis(_ name: String) -> (Float) -> Void {
            var filter = GamepadAxisFilter()
            return { value in
                if let raw = filter.sample(value, trigger: name.hasSuffix("Trigger")) {
                    emit(GamepadEvent.axis(index: index, name: name, raw: raw))
                }
            }
        }
        func stick(_ pad: GCControllerDirectionPad, _ name: String) {
            let horizontal = axis(name + "X"), vertical = axis(name + "Y")
            pad.valueChangedHandler = { _, x, y in horizontal(x); vertical(y) }
        }
        if let pad = controller.extendedGamepad {
            button(pad.buttonA, "A")
            button(pad.buttonB, "B")
            button(pad.buttonX, "X")
            button(pad.buttonY, "Y")
            button(pad.leftShoulder, "LB")
            button(pad.rightShoulder, "RB")
            button(pad.leftThumbstickButton, "LSB")
            button(pad.rightThumbstickButton, "RSB")
            button(pad.buttonMenu, "Start")
            button(pad.buttonOptions, "Back")
            dpad(pad.dpad)
            stick(pad.leftThumbstick, "LeftStick")
            stick(pad.rightThumbstick, "RightStick")
            let left = axis("LeftTrigger"), right = axis("RightTrigger")
            pad.leftTrigger.valueChangedHandler = { _, value, _ in left(value) }
            pad.rightTrigger.valueChangedHandler = { _, value, _ in right(value) }
        } else if let pad = controller.microGamepad {
            dpad(pad.dpad)
            button(pad.buttonA, "A")
            button(pad.buttonX, "X")
            button(pad.buttonMenu, "Start")
        }
        emit(GamepadEvent.connection(index: index, connected: true))
    }
}

struct GamepadAxisFilter {
    private var last = 0
    mutating func sample(_ value: Float, trigger: Bool) -> Int? {
        guard value.isFinite else { return nil }
        let clamped = min(1, max(trigger ? 0 : -1, value))
        let scale: Float = trigger ? 255 : (clamped < 0 ? 32768 : 32767)
        let raw = abs(clamped) < 0.1 ? 0 : Int((clamped * scale).rounded())
        guard raw != last, raw == 0 || abs(clamped) == 1 || abs(raw - last) >= (trigger ? 2 : 256) else { return nil }
        last = raw
        return raw
    }
}
