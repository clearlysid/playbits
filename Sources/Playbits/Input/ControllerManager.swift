import CoreHaptics
import Foundation
import GameController

enum ControllerNavAction {
    case left
    case right
    case confirm
    case back
    case refresh
    case prevTab
    case nextTab
    case toggleHUD
}

/// Manages physical USB & Bluetooth controllers via GameController.framework.
/// Drives both console-first UI navigation and 125Hz low-latency gameplay streaming + haptics.
final class ControllerManager: ObservableObject {
    @Published private(set) var connectedControllerName: String? = nil
    @Published private(set) var cancelHoldProgress: Double = 0.0
    @Published private(set) var confirmHoldProgress: Double = 0.0

    var isStreaming = false {
        didSet {
            keyboardMouse?.isStreaming = isStreaming
        }
    }
    var isConnecting = false
    var requiresHoldToConfirm = false {
        didSet {
            if !requiresHoldToConfirm {
                resetConfirmHoldIfNeeded()
            }
        }
    }
    var isWindowFocused = true {
        didSet {
            keyboardMouse?.isWindowFocused = isWindowFocused
            if !isWindowFocused {
                resetCancelHoldIfNeeded()
                resetConfirmHoldIfNeeded()
                if isStreaming {
                    onGamepadState?(.neutral)
                }
            }
        }
    }
    var keyboardMouse: KeyboardMouseInputManager?
    var onNavAction: ((ControllerNavAction) -> Void)?
    var onCancelHoldCompleted: (() -> Void)?
    var onGamepadState: ((GamepadState) -> Void)?

    private var activeController: GCController?
    private var pollTimer: DispatchSourceTimer?
    private var hapticEngine: CHHapticEngine?

    private var lastStickNavTime: TimeInterval = 0
    private var prevMenuState = GamepadState.neutral
    private let stickDeadzone: Float = 0.12
    private var bHoldStartTime: TimeInterval? = nil
    private var bHoldTriggered = false
    private var lastReportedCancelProgress: Double = 0.0
    private let cancelHoldDuration: TimeInterval = 0.75
    private var aHoldStartTime: TimeInterval? = nil
    private var aHoldTriggered = false
    private var lastReportedConfirmProgress: Double = 0.0
    private let confirmHoldDuration: TimeInterval = 0.85

    init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidConnect(_:)),
            name: .GCControllerDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidDisconnect(_:)),
            name: .GCControllerDidDisconnect,
            object: nil
        )

        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        if let existing = GCController.controllers().first {
            attach(controller: existing)
        }
        startPolling()
    }

    deinit {
        pollTimer?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func controllerDidConnect(_ notification: Notification) {
        guard let controller = notification.object as? GCController else { return }
        attach(controller: controller)
    }

    @objc private func controllerDidDisconnect(_ notification: Notification) {
        guard let controller = notification.object as? GCController else { return }
        if activeController === controller {
            activeController = GCController.controllers().first(where: { $0 !== controller })
            DispatchQueue.main.async { [weak self] in
                self?.connectedControllerName = self?.activeController?.vendorName ?? (self?.activeController != nil ? "Game Controller" : nil)
            }
        }
    }

    private func attach(controller: GCController) {
        activeController = controller
        let name = controller.vendorName ?? "Game Controller"
        DispatchQueue.main.async { [weak self] in
            self?.connectedControllerName = name
        }

        if let haptics = controller.haptics, let engine = haptics.createEngine(withLocality: .default) {
            try? engine.start()
            hapticEngine = engine
        }
    }

    func playRumble(_ event: RumbleEvent) {
        guard isWindowFocused, let engine = hapticEngine else { return }
        let intensityValue = max(event.leftMotor, event.rightMotor)
        guard intensityValue > 0.01 else { return }

        let intensity = CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1.0, intensityValue))
        let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: min(1.0, event.rightMotor))
        let duration = max(0.03, Double(event.durationMs) / 1000.0)
        let hapticEvent = CHHapticEvent(eventType: .hapticContinuous, parameters: [intensity, sharpness], relativeTime: 0, duration: duration)

        if let pattern = try? CHHapticPattern(events: [hapticEvent], parameters: []),
           let player = try? engine.makePlayer(with: pattern) {
            try? player.start(atTime: CHHapticTimeImmediate)
        }
    }

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.playbits.controller.poll", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.pollTick()
        }
        timer.resume()
        pollTimer = timer
    }

    private func pollTick() {
        guard isWindowFocused else {
            resetCancelHoldIfNeeded()
            resetConfirmHoldIfNeeded()
            return
        }
        let controllerState: GamepadState? = activeController?.extendedGamepad.map { readState(from: $0) }

        if isStreaming {
            resetCancelHoldIfNeeded()
            resetConfirmHoldIfNeeded()
            let kmState = keyboardMouse?.sampleState() ?? .neutral
            let merged: GamepadState
            if let controllerState {
                merged = GamepadState.merged(controllerState, kmState)
            } else {
                merged = kmState
            }
            onGamepadState?(merged)
        } else if isConnecting {
            resetConfirmHoldIfNeeded()
            if let controllerState {
                handleConnectingHoldToCancel(state: controllerState)
                prevMenuState = controllerState
            } else {
                resetCancelHoldIfNeeded()
            }
        } else if let controllerState {
            resetCancelHoldIfNeeded()
            handleMenuNavigation(state: controllerState)
        } else {
            resetCancelHoldIfNeeded()
        }
    }

    private func handleConnectingHoldToCancel(state: GamepadState) {
        let now = ProcessInfo.processInfo.systemUptime
        if state.b {
            if bHoldStartTime == nil {
                bHoldStartTime = now
                bHoldTriggered = false
            }
            let elapsed = now - (bHoldStartTime ?? now)
            let progress = min(1.0, max(0.0, elapsed / cancelHoldDuration))
            if abs(progress - lastReportedCancelProgress) >= 0.015 || progress >= 1.0 {
                lastReportedCancelProgress = progress
                DispatchQueue.main.async { [weak self] in
                    self?.cancelHoldProgress = progress
                }
            }
            if progress >= 1.0 && !bHoldTriggered {
                bHoldTriggered = true
                DispatchQueue.main.async { [weak self] in
                    self?.onCancelHoldCompleted?()
                }
            }
        } else {
            resetCancelHoldIfNeeded()
        }
    }

    private func resetCancelHoldIfNeeded() {
        bHoldStartTime = nil
        bHoldTriggered = false
        if lastReportedCancelProgress != 0.0 {
            lastReportedCancelProgress = 0.0
            DispatchQueue.main.async { [weak self] in
                self?.cancelHoldProgress = 0.0
            }
        }
    }

    private func resetConfirmHoldIfNeeded() {
        aHoldStartTime = nil
        aHoldTriggered = false
        if lastReportedConfirmProgress != 0.0 {
            lastReportedConfirmProgress = 0.0
            DispatchQueue.main.async { [weak self] in
                self?.confirmHoldProgress = 0.0
            }
        }
    }

    private func readState(from gp: GCExtendedGamepad) -> GamepadState {
        var s = GamepadState()
        s.a = gp.buttonA.isPressed
        s.b = gp.buttonB.isPressed
        s.x = gp.buttonX.isPressed
        s.y = gp.buttonY.isPressed
        s.dpadUp = gp.dpad.up.isPressed
        s.dpadDown = gp.dpad.down.isPressed
        s.dpadLeft = gp.dpad.left.isPressed
        s.dpadRight = gp.dpad.right.isPressed
        s.leftShoulder = gp.leftShoulder.isPressed
        s.rightShoulder = gp.rightShoulder.isPressed
        s.leftThumb = gp.leftThumbstickButton?.isPressed ?? false
        s.rightThumb = gp.rightThumbstickButton?.isPressed ?? false
        s.menu = gp.buttonMenu.isPressed
        s.view = gp.buttonOptions?.isPressed ?? false
        s.nexus = gp.buttonHome?.isPressed ?? false

        s.leftStickX = normalizeStick(gp.leftThumbstick.xAxis.value)
        // GCController Y is +1 up / -1 down; Playbits GamepadState Y is -1 up / +1 down
        s.leftStickY = normalizeStick(-gp.leftThumbstick.yAxis.value)
        s.rightStickX = normalizeStick(gp.rightThumbstick.xAxis.value)
        s.rightStickY = normalizeStick(-gp.rightThumbstick.yAxis.value)
        s.leftTrigger = gp.leftTrigger.value
        s.rightTrigger = gp.rightTrigger.value
        return s
    }

    private func normalizeStick(_ value: Float) -> Float {
        if abs(value) < stickDeadzone { return 0 }
        let sign: Float = value >= 0 ? 1 : -1
        return sign * (abs(value) - stickDeadzone) / (1.0 - stickDeadzone)
    }

    private func handleMenuNavigation(state: GamepadState) {
        let now = ProcessInfo.processInfo.systemUptime
        let emit: (ControllerNavAction) -> Void = { [weak self] action in
            DispatchQueue.main.async {
                self?.onNavAction?(action)
            }
        }

        if state.dpadLeft && !prevMenuState.dpadLeft { emit(.left) }
        if state.dpadRight && !prevMenuState.dpadRight { emit(.right) }
        if requiresHoldToConfirm {
            if state.a {
                if aHoldStartTime == nil {
                    aHoldStartTime = now
                    aHoldTriggered = false
                }
                let elapsed = now - (aHoldStartTime ?? now)
                let progress = min(1.0, max(0.0, elapsed / confirmHoldDuration))
                if abs(progress - lastReportedConfirmProgress) >= 0.015 || progress >= 1.0 {
                    lastReportedConfirmProgress = progress
                    DispatchQueue.main.async { [weak self] in
                        self?.confirmHoldProgress = progress
                    }
                }
                if progress >= 1.0 && !aHoldTriggered {
                    aHoldTriggered = true
                    emit(.confirm)
                }
            } else {
                resetConfirmHoldIfNeeded()
            }
        } else {
            resetConfirmHoldIfNeeded()
            if state.a && !prevMenuState.a { emit(.confirm) }
        }
        if state.b && !prevMenuState.b { emit(.back) }
        if state.y && !prevMenuState.y { emit(.refresh) }
        if state.leftShoulder && !prevMenuState.leftShoulder { emit(.prevTab) }
        if state.rightShoulder && !prevMenuState.rightShoulder { emit(.nextTab) }
        if state.menu && !prevMenuState.menu { emit(.toggleHUD) }

        if now - lastStickNavTime > 0.22 {
            if state.leftStickX < -0.55 {
                lastStickNavTime = now
                emit(.left)
            } else if state.leftStickX > 0.55 {
                lastStickNavTime = now
                emit(.right)
            }
        }

        prevMenuState = state
    }
}
