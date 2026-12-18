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
/// Drives console-first UI navigation, 125Hz low-latency gameplay input (including
/// DualSense/DualShock touchpad & motion), adaptive triggers, LED lightbar,
/// stereo/trigger CoreHaptics, and macOS USB DualSense HD haptics.
final class ControllerManager: ObservableObject {
    @Published private(set) var connectedControllerName: String? = nil
    @Published private(set) var isDualSenseConnected: Bool = false
    @Published private(set) var isUSBHapticsActive: Bool = false
    @Published private(set) var detectedControllerLayout: ControllerLayout? = nil
    @Published var layoutPreference: ControllerLayoutPreference = ControllerLayoutPreference.loadFromDefaults() {
        didSet {
            layoutPreference.saveToDefaults()
        }
    }
    @Published private(set) var cancelHoldProgress: Double = 0.0
    @Published private(set) var confirmHoldProgress: Double = 0.0

    var activeControllerLayout: ControllerLayout {
        layoutPreference.resolve(detected: detectedControllerLayout)
    }

    var isStreaming = false {
        didSet {
            keyboardMouse?.isStreaming = isStreaming
            updateMotionSensorActiveState()
            if isStreaming {
                if hapticsRouter.isActive {
                    hapticsRouter.enableUSBHapticAudioViaHID()
                }
            } else {
                resetDualSenseEffects()
            }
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
            updateMotionSensorActiveState()
            if !isWindowFocused {
                resetCancelHoldIfNeeded()
                resetConfirmHoldIfNeeded()
                resetAdaptiveTriggers()
                hapticsRouter.reset()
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
    private var isSwitchingController = false
    private var pollTimer: DispatchSourceTimer?

    // CoreHaptics engines by locality (stereo handles + impulse triggers + default fallback)
    private var defaultHapticEngine: CHHapticEngine?
    private var leftHandleEngine: CHHapticEngine?
    private var rightHandleEngine: CHHapticEngine?
    private var leftTriggerEngine: CHHapticEngine?
    private var rightTriggerEngine: CHHapticEngine?

    // macOS USB 4-channel CoreAudio HD haptics router (no-op stub on iPadOS)
    private let hapticsRouter = DualSenseHapticsRouter()
    private var lastFallbackHapticTime: TimeInterval = 0
    private var lastAppliedTriggerCommand: TriggerEffectCommand?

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
        teardownHapticEngines()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func controllerDidConnect(_ notification: Notification) {
        guard let controller = notification.object as? GCController else { return }
        attach(controller: controller)
    }

    @objc private func controllerDidDisconnect(_ notification: Notification) {
        guard let controller = notification.object as? GCController else { return }
        if activeController === controller {
            teardownHapticEngines()
            lastAppliedTriggerCommand = nil
            hapticsRouter.refreshDevice()

            if let replacement = GCController.controllers().first(where: { $0 !== controller }) {
                attach(controller: replacement)
            } else {
                activeController = nil
                DispatchQueue.main.async { [weak self] in
                    self?.connectedControllerName = nil
                    self?.isDualSenseConnected = false
                    self?.isUSBHapticsActive = false
                    self?.detectedControllerLayout = nil
                }
            }
        }
    }

    private func attach(controller: GCController) {
        teardownHapticEngines()
        activeController = controller
        lastAppliedTriggerCommand = nil
        hapticsRouter.refreshDevice()

        let name = controller.vendorName ?? "Game Controller"
        let isDualSense = controller.extendedGamepad is GCDualSenseGamepad
        let usbHaptics = hapticsRouter.isActive
        let detectedLayout = ControllerLayout.detect(from: controller)

        DispatchQueue.main.async { [weak self] in
            self?.connectedControllerName = name
            self?.isDualSenseConnected = isDualSense
            self?.isUSBHapticsActive = usbHaptics
            self?.detectedControllerLayout = detectedLayout
        }

        // When a DualSense is connected over USB on macOS, avoid creating CoreHaptics engines
        // on it because GameController's CHHapticEngine switches the DualSense into legacy rumble
        // emulation mode, which mutes the USB 4-channel voice-coil haptic audio endpoint.
        if !(isDualSense && usbHaptics), let haptics = controller.haptics {
            let localities = haptics.supportedLocalities
            if localities.contains(.leftHandle) {
                leftHandleEngine = makeStartedEngine(from: haptics, locality: .leftHandle)
            }
            if localities.contains(.rightHandle) {
                rightHandleEngine = makeStartedEngine(from: haptics, locality: .rightHandle)
            }
            if localities.contains(.leftTrigger) {
                leftTriggerEngine = makeStartedEngine(from: haptics, locality: .leftTrigger)
            }
            if localities.contains(.rightTrigger) {
                rightTriggerEngine = makeStartedEngine(from: haptics, locality: .rightTrigger)
            }
            if leftHandleEngine == nil && rightHandleEngine == nil {
                defaultHapticEngine = makeStartedEngine(from: haptics, locality: .default)
            }
        }

        updateMotionSensorActiveState()
    }

    private func makeStartedEngine(from haptics: GCDeviceHaptics, locality: GCHapticsLocality) -> CHHapticEngine? {
        guard let engine = haptics.createEngine(withLocality: locality) else { return nil }
        engine.resetHandler = { [weak engine] in
            try? engine?.start()
        }
        try? engine.start()
        return engine
    }

    private func teardownHapticEngines() {
        defaultHapticEngine?.stop(completionHandler: nil)
        leftHandleEngine?.stop(completionHandler: nil)
        rightHandleEngine?.stop(completionHandler: nil)
        leftTriggerEngine?.stop(completionHandler: nil)
        rightTriggerEngine?.stop(completionHandler: nil)
        defaultHapticEngine = nil
        leftHandleEngine = nil
        rightHandleEngine = nil
        leftTriggerEngine = nil
        rightTriggerEngine = nil
    }

    private func updateMotionSensorActiveState() {
        guard let motion = activeController?.motion, motion.sensorsRequireManualActivation else { return }
        motion.sensorsActive = isStreaming && isWindowFocused
    }

    // MARK: - Rumble, HD Haptics, Adaptive Triggers & LED

    func playRumble(_ event: RumbleEvent) {
        guard isWindowFocused else { return }
        if leftHandleEngine == nil && rightHandleEngine == nil && defaultHapticEngine == nil {
            if hapticsRouter.enqueueRumble(event) {
                return
            }
        }
        let duration = max(0.03, Double(event.durationMs) / 1000.0)

        if leftHandleEngine != nil || rightHandleEngine != nil {
            if event.leftMotor > 0.01, let engine = leftHandleEngine {
                playHapticPulse(on: engine, intensity: event.leftMotor, sharpness: 0.25, duration: duration)
            }
            if event.rightMotor > 0.01, let engine = rightHandleEngine {
                playHapticPulse(on: engine, intensity: event.rightMotor, sharpness: 0.75, duration: duration)
            }
        } else if let engine = defaultHapticEngine {
            let intensityValue = max(event.leftMotor, event.rightMotor)
            if intensityValue > 0.01 {
                playHapticPulse(on: engine, intensity: intensityValue, sharpness: event.rightMotor, duration: duration)
            }
        }

        if event.leftTrigger > 0.01, let engine = leftTriggerEngine {
            playHapticPulse(on: engine, intensity: event.leftTrigger, sharpness: 0.5, duration: duration)
        }
        if event.rightTrigger > 0.01, let engine = rightTriggerEngine {
            playHapticPulse(on: engine, intensity: event.rightTrigger, sharpness: 0.5, duration: duration)
        }
    }

    /// Routes PS5 DualSense HD haptic PCM frames to the USB DualSense voice-coil actuators
    /// on macOS when available, and falls back to stereo CoreHaptics over Bluetooth / iPadOS.
    func playHapticAudio(_ frame: HapticAudioFrame) {
        guard isWindowFocused, isStreaming else { return }

        if hapticsRouter.enqueue(frame) {
            if !isUSBHapticsActive {
                DispatchQueue.main.async { [weak self] in
                    self?.isUSBHapticsActive = true
                }
            }
            return
        }

        // Fallback: synthesize stereo CoreHaptics from the 3kHz PCM waveform envelope
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFallbackHapticTime >= 0.016 else { return }

        let channels = max(1, frame.channels)
        let frameCount = frame.samples.count / channels
        guard frameCount > 0 else { return }

        var sumSqL: Float = 0
        var sumSqR: Float = 0
        var zeroCrossings = 0
        var prevSign: Int16 = 0
        let invScale: Float = 1.0 / 32768.0

        for i in 0..<frameCount {
            let sL = frame.samples[i * channels]
            let sR = channels > 1 ? frame.samples[i * channels + 1] : sL
            let fL = Float(sL) * invScale
            let fR = Float(sR) * invScale
            sumSqL += fL * fL
            sumSqR += fR * fR
            if (sL > 0 && prevSign < 0) || (sL < 0 && prevSign > 0) {
                zeroCrossings += 1
            }
            if sL != 0 { prevSign = sL }
        }

        let gain = max(0.0, min(1.0, frame.intensityScale))
        // Boost RMS slightly since haptic PCM peaks are typically well below full-scale
        let leftIntensity = min(1.0, sqrt(sumSqL / Float(frameCount)) * 2.2 * gain)
        let rightIntensity = min(1.0, sqrt(sumSqR / Float(frameCount)) * 2.2 * gain)
        guard max(leftIntensity, rightIntensity) > 0.02 else { return }

        lastFallbackHapticTime = now
        let zcr = Float(zeroCrossings) / Float(max(1, frameCount))
        let sharpness = max(0.1, min(1.0, zcr * 2.5))
        let frameDuration = max(0.025, min(0.08, Double(frameCount) / max(1.0, frame.sampleRate) * 1.4))

        if leftHandleEngine != nil || rightHandleEngine != nil {
            if leftIntensity > 0.02, let engine = leftHandleEngine {
                playHapticPulse(on: engine, intensity: leftIntensity, sharpness: sharpness, duration: frameDuration)
            }
            if rightIntensity > 0.02, let engine = rightHandleEngine {
                playHapticPulse(on: engine, intensity: rightIntensity, sharpness: sharpness, duration: frameDuration)
            }
        } else if let engine = defaultHapticEngine {
            playHapticPulse(on: engine, intensity: max(leftIntensity, rightIntensity), sharpness: sharpness, duration: frameDuration)
        }
    }

    /// Applies PS5 DualSense adaptive trigger effects received from libchiaki.
    func applyTriggerEffects(_ command: TriggerEffectCommand) {
        guard isWindowFocused, isStreaming else { return }
        guard command != lastAppliedTriggerCommand else { return }
        lastAppliedTriggerCommand = command

        guard let dualSense = activeController?.extendedGamepad as? GCDualSenseGamepad else { return }
        applyTriggerEffect(
            to: dualSense.leftTrigger,
            type: command.typeLeft,
            params: command.leftParams,
            intensityScale: command.intensityScale
        )
        applyTriggerEffect(
            to: dualSense.rightTrigger,
            type: command.typeRight,
            params: command.rightParams,
            intensityScale: command.intensityScale
        )

        // GameController's trigger HID reports can re-assert legacy rumble flags on USB DualSense;
        // re-send our clean HID 0x02 report right after so USB audio channels 3 & 4 stay active.
        if hapticsRouter.isActive {
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.025) { [weak self] in
                self?.hapticsRouter.enableUSBHapticAudioViaHID()
            }
        }
    }

    /// Updates the DualSense / DualShock lightbar color.
    func setLEDColor(_ color: ControllerLEDColor) {
        guard let light = activeController?.light else { return }
        light.color = GCColor(red: color.red, green: color.green, blue: color.blue)
    }

    func resetDualSenseEffects() {
        resetAdaptiveTriggers()
        hapticsRouter.reset()
    }

    private func resetAdaptiveTriggers() {
        lastAppliedTriggerCommand = nil
        if let dualSense = activeController?.extendedGamepad as? GCDualSenseGamepad {
            dualSense.leftTrigger.setModeOff()
            dualSense.rightTrigger.setModeOff()
        }
    }

    private func playHapticPulse(on engine: CHHapticEngine, intensity: Float, sharpness: Float, duration: Double) {
        let clampedIntensity = max(0.0, min(1.0, intensity))
        let clampedSharpness = max(0.0, min(1.0, sharpness))
        let intensityParam = CHHapticEventParameter(parameterID: .hapticIntensity, value: clampedIntensity)
        let sharpnessParam = CHHapticEventParameter(parameterID: .hapticSharpness, value: clampedSharpness)
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [intensityParam, sharpnessParam],
            relativeTime: 0,
            duration: duration
        )
        if let pattern = try? CHHapticPattern(events: [event], parameters: []),
           let player = try? engine.makePlayer(with: pattern) {
            try? player.start(atTime: CHHapticTimeImmediate)
        }
    }

    /// Translates raw Sony DualSense 11-byte trigger effect commands (1 type byte + 10 parameter bytes)
    /// into Apple's `GCDualSenseAdaptiveTrigger` API (works over both USB and Bluetooth on macOS & iPadOS).
    private func applyTriggerEffect(
        to trigger: GCDualSenseAdaptiveTrigger,
        type: UInt8,
        params: [UInt8],
        intensityScale: Float
    ) {
        let scale = max(0.0, min(1.0, intensityScale))
        guard scale > 0.001, params.count >= 7 else {
            trigger.setModeOff()
            return
        }

        switch type {
        case 0x00, 0x05:
            // Off / Reset
            trigger.setModeOff()

        case 0x01:
            // Simple Feedback (Continuous resistance from start position)
            let startPos = Float(params[0]) / 255.0
            let strength = (Float(params[1]) / 255.0) * scale
            if strength <= 0.001 {
                trigger.setModeOff()
            } else {
                trigger.setModeFeedbackWithStartPosition(startPos, resistiveStrength: strength)
            }

        case 0x02:
            // Simple Weapon (Section resistance between start and end position)
            let startPos = Float(params[0]) / 255.0
            let endPos = max(startPos + 0.05, min(1.0, Float(params[1]) / 255.0))
            let strength = (Float(params[2]) / 255.0) * scale
            if strength <= 0.001 {
                trigger.setModeOff()
            } else {
                trigger.setModeWeaponWithStartPosition(startPos, endPosition: endPos, resistiveStrength: strength)
            }

        case 0x06:
            // Simple Vibration
            let frequency = max(0.01, min(1.0, Float(params[0]) / 255.0))
            let amplitude = (Float(params[1]) / 255.0) * scale
            let startPos = Float(params[2]) / 255.0
            if amplitude <= 0.001 {
                trigger.setModeOff()
            } else {
                trigger.setModeVibrationWithStartPosition(startPos, amplitude: amplitude, frequency: frequency)
            }

        case 0x21:
            // Official Feedback / Multi-Position Feedback (10 discrete zones)
            let activeZones = UInt16(params[0]) | (UInt16(params[1]) << 8)
            let forceZones = UInt32(params[2])
                | (UInt32(params[3]) << 8)
                | (UInt32(params[4]) << 16)
                | (UInt32(params[5]) << 24)

            var strengths: [Float] = Array(repeating: 0, count: 10)
            var hasAny = false
            for i in 0..<10 {
                if (activeZones & (1 << i)) != 0 {
                    let level = (forceZones >> (3 * i)) & 0x7
                    let normalized = (Float(level + 1) / 8.0) * scale
                    strengths[i] = normalized
                    if normalized > 0.001 { hasAny = true }
                }
            }
            if !hasAny {
                trigger.setModeOff()
            } else {
                let positional = GCDualSenseAdaptiveTrigger.PositionalResistiveStrengths(values: (
                    strengths[0], strengths[1], strengths[2], strengths[3], strengths[4],
                    strengths[5], strengths[6], strengths[7], strengths[8], strengths[9]
                ))
                trigger.setModeFeedback(resistiveStrengths: positional)
            }

        case 0x22:
            // Bow (Slope resistance with snap)
            let zoneMask = UInt16(params[0]) | (UInt16(params[1]) << 8)
            let (startZone, endZone) = Self.extractStartEndZones(zoneMask)
            let startPos = Float(startZone) / 9.0
            let endPos = max(startPos + 0.1, Float(endZone) / 9.0)
            let strength = (Float((params[2] & 0x07) + 1) / 8.0) * scale
            let snapForce = (Float(((params[2] >> 3) & 0x07) + 1) / 8.0) * scale
            trigger.setModeSlopeFeedback(
                startPosition: startPos,
                endPosition: min(1.0, endPos),
                startStrength: strength,
                endStrength: max(strength, snapForce)
            )

        case 0x23:
            // Galloping (Rhythmic dual-foot pulse approximated via vibration)
            let zoneMask = UInt16(params[0]) | (UInt16(params[1]) << 8)
            let (startZone, _) = Self.extractStartEndZones(zoneMask)
            let startPos = Float(startZone) / 9.0
            let freq = max(0.02, min(1.0, Float(params[3]) / 255.0))
            let amp = 0.65 * scale
            trigger.setModeVibrationWithStartPosition(startPos, amplitude: amp, frequency: freq)

        case 0x25:
            // Official Weapon (Start zone -> End zone snap release)
            let zoneMask = UInt16(params[0]) | (UInt16(params[1]) << 8)
            let (startZone, endZone) = Self.extractStartEndZones(zoneMask)
            let startPos = max(0.0, min(0.88, Float(startZone) / 9.0))
            let endPos = max(startPos + 0.1, min(1.0, Float(endZone) / 9.0))
            let strength = (Float((params[2] & 0x07) + 1) / 8.0) * scale
            if strength <= 0.001 {
                trigger.setModeOff()
            } else {
                trigger.setModeWeaponWithStartPosition(startPos, endPosition: endPos, resistiveStrength: strength)
            }

        case 0x26:
            // Official Vibration / Multi-Position Vibration (10 discrete zones)
            let frequency = max(0.01, min(1.0, Float(params[0]) / 255.0))
            let activeZones = UInt16(params[1]) | (UInt16(params[2]) << 8)
            let ampZones = UInt32(params[3])
                | (UInt32(params[4]) << 8)
                | (UInt32(params[5]) << 16)
                | (UInt32(params[6]) << 24)

            var amplitudes: [Float] = Array(repeating: 0, count: 10)
            var hasAny = false
            for i in 0..<10 {
                if (activeZones & (1 << i)) != 0 {
                    let level = (ampZones >> (3 * i)) & 0x7
                    let normalized = (Float(level + 1) / 8.0) * scale
                    amplitudes[i] = normalized
                    if normalized > 0.001 { hasAny = true }
                }
            }
            if !hasAny {
                trigger.setModeOff()
            } else {
                let positional = GCDualSenseAdaptiveTrigger.PositionalAmplitudes(values: (
                    amplitudes[0], amplitudes[1], amplitudes[2], amplitudes[3], amplitudes[4],
                    amplitudes[5], amplitudes[6], amplitudes[7], amplitudes[8], amplitudes[9]
                ))
                trigger.setModeVibration(amplitudes: positional, frequency: frequency)
            }

        case 0x27:
            // Machine (Cyclic oscillation across start..end zones)
            let zoneMask = UInt16(params[0]) | (UInt16(params[1]) << 8)
            let (startZone, endZone) = Self.extractStartEndZones(zoneMask)
            let ampA = Float((params[2] & 0x07) + 1) / 8.0
            let ampB = Float(((params[2] >> 3) & 0x07) + 1) / 8.0
            let peakAmp = max(ampA, ampB) * scale
            let frequency = max(0.01, min(1.0, Float(params[3]) / 255.0))

            var amplitudes: [Float] = Array(repeating: 0, count: 10)
            for i in startZone...min(9, endZone) {
                amplitudes[i] = peakAmp
            }
            let positional = GCDualSenseAdaptiveTrigger.PositionalAmplitudes(values: (
                amplitudes[0], amplitudes[1], amplitudes[2], amplitudes[3], amplitudes[4],
                amplitudes[5], amplitudes[6], amplitudes[7], amplitudes[8], amplitudes[9]
            ))
            trigger.setModeVibration(amplitudes: positional, frequency: frequency)

        default:
            trigger.setModeOff()
        }
    }

    private static func extractStartEndZones(_ mask: UInt16) -> (Int, Int) {
        var first: Int? = nil
        var last: Int = 0
        for i in 0..<10 {
            if (mask & (1 << i)) != 0 {
                if first == nil { first = i }
                last = i
            }
        }
        let start = first ?? 2
        let end = max(start + 1, min(9, last))
        return (start, end)
    }

    // MARK: - 125Hz Polling & Input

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
        let controllerState: GamepadState? = activeController.flatMap { ctrl in
            ctrl.extendedGamepad.map { readState(from: $0, controller: ctrl) }
        }

        // Smartly switch active controller (and auto-detected UI layout) when the user
        // provides input on a different connected controller (e.g. DualSense vs Xbox).
        if !isSwitchingController {
            let allControllers = GCController.controllers()
            if allControllers.count > 1 {
                let activeHasInput = activeController?.extendedGamepad.map(hasActiveInput(_:)) ?? false
                if !activeHasInput,
                   let incoming = allControllers.first(where: { ctrl in
                       ctrl !== activeController && (ctrl.extendedGamepad.map(hasActiveInput(_:)) ?? false)
                   }) {
                    isSwitchingController = true
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if self.activeController !== incoming {
                            self.attach(controller: incoming)
                        }
                        self.isSwitchingController = false
                    }
                }
            }
        }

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
        let cancelPressed = (activeControllerLayout == .nintendo) ? state.a : state.b
        if cancelPressed {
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

    private func readState(from gp: GCExtendedGamepad, controller: GCController) -> GamepadState {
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

        // DualSense / DualShock touchpad
        if let ds = gp as? GCDualSenseGamepad {
            s.hasDedicatedTouchpad = true
            s.touchpadButton = ds.touchpadButton.isPressed
            s.touchPrimary = readTouchPoint(from: ds.touchpadPrimary)
            s.touchSecondary = readTouchPoint(from: ds.touchpadSecondary)
        } else if let ds4 = gp as? GCDualShockGamepad {
            s.hasDedicatedTouchpad = true
            s.touchpadButton = ds4.touchpadButton.isPressed
            s.touchPrimary = readTouchPoint(from: ds4.touchpadPrimary)
            s.touchSecondary = readTouchPoint(from: ds4.touchpadSecondary)
        }

        // Motion sensors (gyro, accelerometer, orientation)
        if isStreaming, let motion = controller.motion {
            var m = MotionState()
            m.valid = true
            if motion.hasRotationRate {
                m.gyroX = Float(motion.rotationRate.x)
                m.gyroY = Float(motion.rotationRate.y)
                m.gyroZ = Float(motion.rotationRate.z)
            }
            if motion.hasGravityAndUserAcceleration {
                m.accelX = Float(motion.gravity.x + motion.userAcceleration.x)
                m.accelY = Float(motion.gravity.y + motion.userAcceleration.y)
                m.accelZ = Float(motion.gravity.z + motion.userAcceleration.z)
            } else {
                m.accelX = Float(motion.acceleration.x)
                m.accelY = Float(motion.acceleration.y)
                m.accelZ = Float(motion.acceleration.z)
            }
            if motion.hasAttitude {
                m.orientX = Float(motion.attitude.x)
                m.orientY = Float(motion.attitude.y)
                m.orientZ = Float(motion.attitude.z)
                m.orientW = Float(motion.attitude.w)
            }
            s.motion = m
        }

        return s
    }

    private func readTouchPoint(from pad: GCControllerDirectionPad) -> TouchPoint {
        let x = pad.xAxis.value
        let y = pad.yAxis.value
        // GameController reports (0, 0) when no finger is touching the pad
        let active = abs(x) > 0.0001 || abs(y) > 0.0001
        return TouchPoint(active: active, x: x, y: y)
    }

    private func normalizeStick(_ value: Float) -> Float {
        if abs(value) < stickDeadzone { return 0 }
        let sign: Float = value >= 0 ? 1 : -1
        return sign * (abs(value) - stickDeadzone) / (1.0 - stickDeadzone)
    }

    private func hasActiveInput(_ gp: GCExtendedGamepad) -> Bool {
        if gp.buttonA.isPressed || gp.buttonB.isPressed || gp.buttonX.isPressed || gp.buttonY.isPressed
            || gp.dpad.up.isPressed || gp.dpad.down.isPressed || gp.dpad.left.isPressed || gp.dpad.right.isPressed
            || gp.leftShoulder.isPressed || gp.rightShoulder.isPressed
            || gp.buttonMenu.isPressed || (gp.buttonOptions?.isPressed ?? false)
            || (gp.buttonHome?.isPressed ?? false) {
            return true
        }
        if gp.leftTrigger.value > 0.25 || gp.rightTrigger.value > 0.25 {
            return true
        }
        if abs(gp.leftThumbstick.xAxis.value) > 0.35 || abs(gp.leftThumbstick.yAxis.value) > 0.35
            || abs(gp.rightThumbstick.xAxis.value) > 0.35 || abs(gp.rightThumbstick.yAxis.value) > 0.35 {
            return true
        }
        return false
    }

    private func handleMenuNavigation(state: GamepadState) {
        let now = ProcessInfo.processInfo.systemUptime
        let isNintendo = activeControllerLayout == .nintendo
        let confirmPressed = isNintendo ? state.b : state.a
        let prevConfirmPressed = isNintendo ? prevMenuState.b : prevMenuState.a
        let cancelPressed = isNintendo ? state.a : state.b
        let prevCancelPressed = isNintendo ? prevMenuState.a : prevMenuState.b

        let emit: (ControllerNavAction) -> Void = { [weak self] action in
            DispatchQueue.main.async {
                self?.onNavAction?(action)
            }
        }

        if state.dpadLeft && !prevMenuState.dpadLeft { emit(.left) }
        if state.dpadRight && !prevMenuState.dpadRight { emit(.right) }
        if requiresHoldToConfirm {
            if confirmPressed {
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
            if confirmPressed && !prevConfirmPressed { emit(.confirm) }
        }
        if cancelPressed && !prevCancelPressed { emit(.back) }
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
