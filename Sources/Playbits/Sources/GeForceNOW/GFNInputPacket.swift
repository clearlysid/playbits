import Foundation
import QuartzCore

/// Encodes binary input packets for GeForce NOW WebRTC data channels (`input_channel_v1` and
/// `input_channel_partially_reliable`) supporting both protocol v2 and v3+ framing.
final class GFNInputEncoder {
    private static let inputHeartbeat: UInt32 = 2
    private static let inputGamepad: UInt32 = 12

    // Standard XInput button bitmask (matches GFN protocol)
    private static let dpadUp: UInt16 = 0x0001
    private static let dpadDown: UInt16 = 0x0002
    private static let dpadLeft: UInt16 = 0x0004
    private static let dpadRight: UInt16 = 0x0008
    private static let start: UInt16 = 0x0010
    private static let back: UInt16 = 0x0020
    private static let leftThumb: UInt16 = 0x0040
    private static let rightThumb: UInt16 = 0x0080
    private static let leftShoulder: UInt16 = 0x0100
    private static let rightShoulder: UInt16 = 0x0200
    private static let guide: UInt16 = 0x0400
    private static let buttonA: UInt16 = 0x1000
    private static let buttonB: UInt16 = 0x2000
    private static let buttonX: UInt16 = 0x4000
    private static let buttonY: UInt16 = 0x8000

    var protocolVersion: Int = 2
    private var sessionStartTime: CFTimeInterval = CACurrentMediaTime()
    private var gamepadSeq: UInt16 = 1

    func startSessionClock() {
        sessionStartTime = CACurrentMediaTime()
        gamepadSeq = 1
    }

    private func timestampUs() -> UInt64 {
        let elapsed = max(0, CACurrentMediaTime() - sessionStartTime)
        return UInt64(elapsed * 1_000_000.0)
    }

    /// Heartbeat is always raw 4-byte LE `2` (never wrapped in v3 header).
    func encodeHeartbeat() -> Data {
        var data = Data(capacity: 4)
        var val = Self.inputHeartbeat.littleEndian
        withUnsafeBytes(of: &val) { data.append(contentsOf: $0) }
        return data
    }

    func encodeGamepadState(_ state: GamepadState, controllerId: UInt16 = 0, usePartiallyReliable: Bool) -> Data {
        var buttons: UInt16 = 0
        if state.dpadUp { buttons |= Self.dpadUp }
        if state.dpadDown { buttons |= Self.dpadDown }
        if state.dpadLeft { buttons |= Self.dpadLeft }
        if state.dpadRight { buttons |= Self.dpadRight }
        if state.menu { buttons |= Self.start }
        if state.view { buttons |= Self.back }
        if state.leftThumb { buttons |= Self.leftThumb }
        if state.rightThumb { buttons |= Self.rightThumb }
        if state.leftShoulder { buttons |= Self.leftShoulder }
        if state.rightShoulder { buttons |= Self.rightShoulder }
        if state.nexus { buttons |= Self.guide }
        if state.a { buttons |= Self.buttonA }
        if state.b { buttons |= Self.buttonB }
        if state.x { buttons |= Self.buttonX }
        if state.y { buttons |= Self.buttonY }

        let lt = UInt16(max(0, min(255, Int(round(state.leftTrigger * 255.0)))))
        let rt = UInt16(max(0, min(255, Int(round(state.rightTrigger * 255.0)))))
        let packedTriggers: UInt16 = (lt & 0xFF) | ((rt & 0xFF) << 8)

        let lx = clampInt16(state.leftStickX)
        let ly = clampInt16(-state.leftStickY)
        let rx = clampInt16(state.rightStickX)
        let ry = clampInt16(-state.rightStickY)

        let ts = timestampUs()
        // Bitmap: bit 0 = gamepad 0 connected, bit 8 = XInput-style controller
        let bitmap: UInt16 = (1 << controllerId) | (1 << (controllerId + 8))

        // 38-byte GFN gamepad payload
        var payload = Data(capacity: 38)
        appendLE(&payload, Self.inputGamepad)     // 0x00: type = 12
        appendLE(&payload, UInt16(26))            // 0x04: payload size = 26
        appendLE(&payload, controllerId & 0x03)   // 0x06: gamepad index
        appendLE(&payload, bitmap)                // 0x08: connected + xinput bitmap
        appendLE(&payload, UInt16(20))            // 0x0A: inner payload size = 20
        appendLE(&payload, buttons)               // 0x0C: XInput buttons
        appendLE(&payload, packedTriggers)        // 0x0E: packed LT/RT
        appendLE(&payload, lx)                    // 0x10: LX
        appendLE(&payload, ly)                    // 0x12: LY
        appendLE(&payload, rx)                    // 0x14: RX
        appendLE(&payload, ry)                    // 0x16: RY
        appendLE(&payload, UInt16(0))             // 0x18: reserved
        appendLE(&payload, UInt16(85))            // 0x1A: magic 0x55
        appendLE(&payload, UInt16(0))             // 0x1C: reserved
        appendLE(&payload, ts)                    // 0x1E: timestamp (u64 LE)

        if protocolVersion <= 2 {
            return payload
        }

        if usePartiallyReliable {
            let seq = gamepadSeq
            gamepadSeq &+= 1
            // [0x23][8B ts BE][0x26][1B idx][2B seq BE][0x21][2B size BE][payload]
            var wrapped = Data(capacity: 16 + payload.count)
            wrapped.append(0x23)
            appendBE(&wrapped, ts)
            wrapped.append(0x26)
            wrapped.append(UInt8(controllerId & 0xFF))
            appendBE(&wrapped, seq)
            wrapped.append(0x21)
            appendBE(&wrapped, UInt16(payload.count))
            wrapped.append(payload)
            return wrapped
        } else {
            // [0x23][8B ts BE][0x21][2B size BE][payload]
            var wrapped = Data(capacity: 12 + payload.count)
            wrapped.append(0x23)
            appendBE(&wrapped, ts)
            wrapped.append(0x21)
            appendBE(&wrapped, UInt16(payload.count))
            wrapped.append(payload)
            return wrapped
        }
    }

    private func clampInt16(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        return Int16(max(-32768, min(32767, Int(round(clamped * 32767.0)))))
    }

    private func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
}
