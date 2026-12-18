#if os(macOS)
import AppKit
import CoreGraphics
#endif
import Foundation
import GameController

/// Captures keyboard & mouse input and translates it into a standard `GamepadState`
/// (works identically for both Xbox and PlayStation streams).
///
/// Default GTA-friendly layout:
/// - WASD: Left Stick (Move / Steer)
/// - Mouse Move (when captured): Right Stick (Camera / Aim)
/// - Left Click / Right Click: RT (R2) / LT (L2)
/// - Q / E: LB (L1) / RB (R1)
/// - Space or Shift: A (Cross)   |   C or Backspace: B (Circle)
/// - R: X (Square)               |   F: Y (Triangle)
/// - Ctrl: L3                    |   V or Middle Click: R3
/// - Arrow Keys: D-Pad           |   Tab / M: View (Touchpad)
/// - P / Enter: Menu (Options)   |   G / F1: Guide (PS / Xbox Home)
/// - Esc: Release mouse capture & toggle HUD
final class KeyboardMouseInputManager: ObservableObject {
    @Published private(set) var isMouseCaptured: Bool = false
    @Published var mouseSensitivity: Float = 1.0

    var isStreaming: Bool = false {
        didSet {
            if !isStreaming {
                DispatchQueue.main.async { [weak self] in
                    self?.releaseMouseCapture()
                }
                resetState()
            }
        }
    }

    var isWindowFocused: Bool = true {
        didSet {
            if !isWindowFocused {
                DispatchQueue.main.async { [weak self] in
                    self?.releaseMouseCapture()
                }
                resetState()
            }
        }
    }

    var onEscapePressed: (() -> Void)?

    private let lock = NSLock()
    private var pressedKeyCodes: Set<UInt16> = []
    private var modifierShift = false
    private var modifierControl = false
    private var leftMouseDown = false
    private var rightMouseDown = false
    private var middleMouseDown = false

    // Accumulated mouse delta (pixels) between 125Hz poll ticks
    private var pendingDeltaX: Double = 0
    private var pendingDeltaY: Double = 0
    // Smoothed stick velocity for responsive, jitter-free camera feel
    private var smoothedStickX: Double = 0
    private var smoothedStickY: Double = 0

    #if os(macOS)
    private var eventMonitors: [Any] = []
    private var resignObserver: NSObjectProtocol?
    #endif

    init() {
        #if os(macOS)
        installMacMonitors()
        #endif
    }

    deinit {
        #if os(macOS)
        for monitor in eventMonitors {
            NSEvent.removeMonitor(monitor)
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
        if isMouseCaptured {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
        #endif
    }

    @MainActor
    func captureMouse() {
        #if os(macOS)
        guard isStreaming, isWindowFocused, !isMouseCaptured else { return }
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
        isMouseCaptured = true
        #endif
    }

    @MainActor
    func releaseMouseCapture() {
        #if os(macOS)
        guard isMouseCaptured else { return }
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        isMouseCaptured = false
        lock.lock()
        leftMouseDown = false
        rightMouseDown = false
        middleMouseDown = false
        pendingDeltaX = 0
        pendingDeltaY = 0
        smoothedStickX = 0
        smoothedStickY = 0
        lock.unlock()
        #endif
    }

    func resetState() {
        lock.lock()
        pressedKeyCodes.removeAll()
        modifierShift = false
        modifierControl = false
        leftMouseDown = false
        rightMouseDown = false
        middleMouseDown = false
        pendingDeltaX = 0
        pendingDeltaY = 0
        smoothedStickX = 0
        smoothedStickY = 0
        lock.unlock()
    }

    /// Samples current keyboard + mouse state at 125Hz (called from ControllerManager's poll timer).
    func sampleState() -> GamepadState {
        guard isStreaming, isWindowFocused else { return .neutral }

        lock.lock()
        let keys = pressedKeyCodes
        let shift = modifierShift
        let ctrl = modifierControl
        let lmb = leftMouseDown
        let rmb = rightMouseDown
        let mmb = middleMouseDown
        let dx = pendingDeltaX
        let dy = pendingDeltaY
        pendingDeltaX = 0
        pendingDeltaY = 0
        let captured = isMouseCaptured
        let sens = mouseSensitivity

        // Convert mouse delta per 8ms tick into right-stick deflection [-1, 1]
        if captured {
            // 18 px per 8ms tick at 1.0x sensitivity = full stick deflection
            let scale = 0.055 * Double(sens)
            let targetX = max(-1.0, min(1.0, dx * scale))
            let targetY = max(-1.0, min(1.0, dy * scale))
            // Fast attack, quick release so camera stops immediately when mouse stops
            let alpha = (abs(dx) > 0.01 || abs(dy) > 0.01) ? 0.65 : 0.45
            smoothedStickX = smoothedStickX * (1.0 - alpha) + targetX * alpha
            smoothedStickY = smoothedStickY * (1.0 - alpha) + targetY * alpha
            if abs(smoothedStickX) < 0.015 { smoothedStickX = 0 }
            if abs(smoothedStickY) < 0.015 { smoothedStickY = 0 }
        } else {
            smoothedStickX = 0
            smoothedStickY = 0
        }
        let rsX = Float(smoothedStickX)
        let rsY = Float(smoothedStickY)
        lock.unlock()

        var s = GamepadState()

        // Left Stick: WASD (macOS virtual keyCodes: W=13, A=0, S=1, D=2)
        var lx: Float = 0
        var ly: Float = 0
        if keys.contains(13) { ly -= 1 } // W (up is -1 in GamepadState)
        if keys.contains(1)  { ly += 1 } // S (down is +1)
        if keys.contains(0)  { lx -= 1 } // A (left)
        if keys.contains(2)  { lx += 1 } // D (right)
        if lx != 0 && ly != 0 {
            let inv = 0.70710678 as Float
            lx *= inv
            ly *= inv
        }
        s.leftStickX = lx
        s.leftStickY = ly

        // Right Stick: Mouse movement
        s.rightStickX = rsX
        s.rightStickY = rsY

        // Triggers: Left Click = RT/R2, Right Click = LT/L2
        s.rightTrigger = lmb ? 1.0 : 0.0
        s.leftTrigger = rmb ? 1.0 : 0.0

        // Bumpers: Q=12 (LB), E=14 (RB)
        s.leftShoulder = keys.contains(12)
        s.rightShoulder = keys.contains(14)

        // Face buttons:
        // Space=49 or Shift -> A (Cross)
        // C=8 or Backspace=51 -> B (Circle)
        // R=15 -> X (Square)
        // F=3 -> Y (Triangle)
        s.a = keys.contains(49) || shift
        s.b = keys.contains(8) || keys.contains(51)
        s.x = keys.contains(15)
        s.y = keys.contains(3)

        // Thumbstick clicks: Ctrl -> L3, V=9 or Middle Click -> R3
        s.leftThumb = ctrl
        s.rightThumb = keys.contains(9) || mmb

        // D-Pad: Arrow keys (Up=126, Down=125, Left=123, Right=124)
        s.dpadUp = keys.contains(126)
        s.dpadDown = keys.contains(125)
        s.dpadLeft = keys.contains(123)
        s.dpadRight = keys.contains(124)

        // System: Tab=48 / M=46 -> View/Touchpad; P=35 / Return=36 -> Menu/Options; G=5 / F1=122 -> Nexus/Home
        s.view = keys.contains(48) || keys.contains(46)
        s.menu = keys.contains(35) || keys.contains(36)
        s.nexus = keys.contains(5) || keys.contains(122)

        return s
    }

    #if os(macOS)
    private func installMacMonitors() {
        let keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isStreaming, self.isWindowFocused else { return event }
            // Esc (53) releases mouse & toggles HUD
            if event.keyCode == 53 {
                DispatchQueue.main.async {
                    if self.isMouseCaptured {
                        self.releaseMouseCapture()
                    }
                    self.onEscapePressed?()
                }
                return nil
            }
            // Don't swallow Cmd shortcuts (e.g. Cmd+Q, Cmd+F, Cmd+M)
            if event.modifierFlags.contains(.command) {
                return event
            }
            // When HUD is open (mouse not captured), still allow keyboard play unless typing
            self.lock.lock()
            self.pressedKeyCodes.insert(event.keyCode)
            self.lock.unlock()
            return nil // Swallow keyDown so macOS doesn't play the error beep
        }

        let keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp]) { [weak self] event in
            guard let self, self.isStreaming, self.isWindowFocused else { return event }
            self.lock.lock()
            self.pressedKeyCodes.remove(event.keyCode)
            self.lock.unlock()
            return nil
        }

        let flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
            guard let self, self.isStreaming, self.isWindowFocused else { return event }
            let flags = event.modifierFlags
            self.lock.lock()
            self.modifierShift = flags.contains(.shift)
            self.modifierControl = flags.contains(.control)
            self.lock.unlock()
            return event
        }

        let mouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak self] event in
            guard let self, self.isStreaming, self.isWindowFocused, self.isMouseCaptured else { return event }
            self.lock.lock()
            self.pendingDeltaX += Double(event.deltaX)
            self.pendingDeltaY += Double(event.deltaY)
            self.lock.unlock()
            return event
        }

        let mouseButtonMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]) { [weak self] event in
            guard let self, self.isStreaming, self.isWindowFocused, self.isMouseCaptured else { return event }
            self.lock.lock()
            switch event.type {
            case .leftMouseDown: self.leftMouseDown = true
            case .leftMouseUp: self.leftMouseDown = false
            case .rightMouseDown: self.rightMouseDown = true
            case .rightMouseUp: self.rightMouseDown = false
            case .otherMouseDown: self.middleMouseDown = true
            case .otherMouseUp: self.middleMouseDown = false
            default: break
            }
            self.lock.unlock()
            return nil // Swallow clicks while captured so UI buttons aren't accidentally hit
        }

        for m in [keyDownMonitor, keyUpMonitor, flagsMonitor, mouseMoveMonitor, mouseButtonMonitor].compactMap({ $0 }) {
            eventMonitors.append(m)
        }

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.releaseMouseCapture()
            }
            self?.resetState()
        }
    }
    #endif
}

extension GamepadState {
    /// Merges physical controller state with keyboard+mouse state so both can be used seamlessly.
    static func merged(_ a: GamepadState, _ b: GamepadState) -> GamepadState {
        var s = GamepadState()
        s.nexus = a.nexus || b.nexus
        s.menu = a.menu || b.menu
        s.view = a.view || b.view
        s.touchpadButton = a.touchpadButton || b.touchpadButton
        s.hasDedicatedTouchpad = a.hasDedicatedTouchpad || b.hasDedicatedTouchpad
        s.a = a.a || b.a
        s.b = a.b || b.b
        s.x = a.x || b.x
        s.y = a.y || b.y
        s.dpadUp = a.dpadUp || b.dpadUp
        s.dpadDown = a.dpadDown || b.dpadDown
        s.dpadLeft = a.dpadLeft || b.dpadLeft
        s.dpadRight = a.dpadRight || b.dpadRight
        s.leftShoulder = a.leftShoulder || b.leftShoulder
        s.rightShoulder = a.rightShoulder || b.rightShoulder
        s.leftThumb = a.leftThumb || b.leftThumb
        s.rightThumb = a.rightThumb || b.rightThumb

        s.leftStickX = abs(a.leftStickX) >= abs(b.leftStickX) ? a.leftStickX : b.leftStickX
        s.leftStickY = abs(a.leftStickY) >= abs(b.leftStickY) ? a.leftStickY : b.leftStickY
        s.rightStickX = abs(a.rightStickX) >= abs(b.rightStickX) ? a.rightStickX : b.rightStickX
        s.rightStickY = abs(a.rightStickY) >= abs(b.rightStickY) ? a.rightStickY : b.rightStickY
        s.leftTrigger = max(a.leftTrigger, b.leftTrigger)
        s.rightTrigger = max(a.rightTrigger, b.rightTrigger)
        s.touchPrimary = a.touchPrimary.active ? a.touchPrimary : b.touchPrimary
        s.touchSecondary = a.touchSecondary.active ? a.touchSecondary : b.touchSecondary
        s.motion = a.motion.valid ? a.motion : b.motion
        return s
    }
}
