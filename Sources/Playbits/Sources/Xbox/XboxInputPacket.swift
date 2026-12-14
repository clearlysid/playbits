import Foundation

/// Binary serializer for Xbox xHome / xCloud WebRTC input data channel packets.
enum XboxInputPacket {
    private static let reportClientMetadata: UInt16 = 8
    private static let reportGamepad: UInt16 = 2

    static func makeClientMetadata(sequence: UInt32, maxTouchPoints: UInt8 = 1) -> Data {
        var data = Data(capacity: 15)
        appendUInt16LE(&data, reportClientMetadata)
        appendUInt32LE(&data, sequence)
        appendFloat64LE(&data, ProcessInfo.processInfo.systemUptime * 1000.0)
        data.append(maxTouchPoints)
        return data
    }

    static func makeGamepadFrame(sequence: UInt32, gamepadIndex: UInt8 = 0, state: GamepadState) -> Data {
        // Header (14) + frame count (1) + gamepad frame (23) = 38 bytes
        var data = Data(capacity: 38)
        appendUInt16LE(&data, reportGamepad)
        appendUInt32LE(&data, sequence)
        appendFloat64LE(&data, ProcessInfo.processInfo.systemUptime * 1000.0)

        data.append(1) // 1 gamepad frame
        data.append(gamepadIndex)

        var mask: UInt16 = 0
        if state.nexus { mask |= 2 }
        if state.menu { mask |= 4 }
        if state.view { mask |= 8 }
        if state.a { mask |= 16 }
        if state.b { mask |= 32 }
        if state.x { mask |= 64 }
        if state.y { mask |= 128 }
        if state.dpadUp { mask |= 256 }
        if state.dpadDown { mask |= 512 }
        if state.dpadLeft { mask |= 1024 }
        if state.dpadRight { mask |= 2048 }
        if state.leftShoulder { mask |= 4096 }
        if state.rightShoulder { mask |= 8192 }
        if state.leftThumb { mask |= 16384 }
        if state.rightThumb { mask |= 32768 }

        // View + Menu combo triggers Nexus for controllers without a dedicated guide button
        if state.view && state.menu {
            mask &= ~(4 | 8)
            mask |= 2
        }

        appendUInt16LE(&data, mask)
        appendInt16LE(&data, normalizeAxis(state.leftStickX))
        appendInt16LE(&data, normalizeAxis(-state.leftStickY))
        appendInt16LE(&data, normalizeAxis(state.rightStickX))
        appendInt16LE(&data, normalizeAxis(-state.rightStickY))
        appendUInt16LE(&data, normalizeTrigger(state.leftTrigger))
        appendUInt16LE(&data, normalizeTrigger(state.rightTrigger))

        appendUInt32LE(&data, 1) // PhysicalPhysicality
        appendUInt32BE(&data, 1) // VirtualPhysicality

        return data
    }

    static func parseVibration(from data: Data) -> RumbleEvent? {
        guard data.count >= 13, data[0] == 128 else { return nil }
        let leftMotor = Float(data[4]) / 100.0
        let rightMotor = Float(data[5]) / 100.0
        let leftTrigger = Float(data[6]) / 100.0
        let rightTrigger = Float(data[7]) / 100.0
        let durationMs = UInt16(data[8]) | (UInt16(data[9]) << 8)
        return RumbleEvent(
            leftMotor: leftMotor,
            rightMotor: rightMotor,
            leftTrigger: leftTrigger,
            rightTrigger: rightTrigger,
            durationMs: durationMs
        )
    }

    private static func normalizeAxis(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        return Int16(clamped * 32767.0)
    }

    private static func normalizeTrigger(_ value: Float) -> UInt16 {
        let clamped = max(0.0, min(1.0, value))
        return UInt16(clamped * 65535.0)
    }

    private static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendInt16LE(_ data: inout Data, _ value: Int16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendFloat64LE(_ data: inout Data, _ value: Double) {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
}
