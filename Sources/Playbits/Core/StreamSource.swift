import CoreVideo
import Foundation
import SwiftUI

public enum ConsolePlatform: String, CaseIterable, Identifiable, Codable, Sendable {
    case xbox
    case playstation
    case geforceNow
    case pc

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .xbox: return "Xbox"
        case .playstation: return "PlayStation"
        case .geforceNow: return "GeForce NOW"
        case .pc: return "PC / Moonlight"
        }
    }

    public var symbolName: String {
        switch self {
        case .xbox: return "xbox.logo"
        case .playstation: return "playstation.logo"
        case .geforceNow: return "bolt.fill"
        case .pc: return "desktopcomputer"
        }
    }

    public var accentColor: Color {
        switch self {
        case .xbox: return Color(red: 0.06, green: 0.49, blue: 0.06)
        case .playstation: return Color(red: 0.0, green: 0.27, blue: 0.67)
        case .geforceNow: return Color(red: 0.46, green: 0.72, blue: 0.0)
        case .pc: return Color(red: 0.35, green: 0.34, blue: 0.84)
        }
    }
}

public struct StreamConsole: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let model: String
    public let platform: ConsolePlatform
    public let powerState: String
    public let subtitle: String
    public let accountId: String?
    public let liveStatus: String?

    public init(
        id: String,
        name: String,
        model: String,
        platform: ConsolePlatform,
        powerState: String,
        subtitle: String = "",
        accountId: String? = nil,
        liveStatus: String? = nil
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.platform = platform
        self.powerState = powerState
        self.subtitle = subtitle
        self.accountId = accountId
        self.liveStatus = liveStatus
    }

    public var isAwake: Bool {
        let state = powerState.lowercased()
        return state == "on" || state == "connectedstandby" || state == "standby" || state.contains("remote") || state.contains("ready")
    }

    public var isInGame: Bool {
        liveStatus?.hasPrefix("Playing ") == true
    }

    public var displayModel: String {
        switch model {
        case "XboxSeriesX": return "Xbox Series X"
        case "XboxSeriesS": return "Xbox Series S"
        case "XboxOneX": return "Xbox One X"
        case "XboxOneS": return "Xbox One S"
        case "XboxOne": return "Xbox One"
        case "PlayStation 5", "PS5": return "PlayStation 5"
        case "PlayStation 4", "PS4": return "PlayStation 4"
        default:
            // Insert spaces before capital letters in CamelCase strings like "XboxSeriesX"
            var result = ""
            for (idx, ch) in model.enumerated() {
                if idx > 0 && ch.isUppercase && !model[model.index(model.startIndex, offsetBy: idx - 1)].isWhitespace {
                    result.append(" ")
                }
                result.append(ch)
            }
            return result
        }
    }
}

public struct GamepadState: Equatable, Sendable {
    public var nexus: Bool = false
    public var menu: Bool = false
    public var view: Bool = false
    public var a: Bool = false
    public var b: Bool = false
    public var x: Bool = false
    public var y: Bool = false
    public var dpadUp: Bool = false
    public var dpadDown: Bool = false
    public var dpadLeft: Bool = false
    public var dpadRight: Bool = false
    public var leftShoulder: Bool = false
    public var rightShoulder: Bool = false
    public var leftThumb: Bool = false
    public var rightThumb: Bool = false

    public var leftStickX: Float = 0    // -1 (left) ... +1 (right)
    public var leftStickY: Float = 0    // -1 (up)   ... +1 (down)
    public var rightStickX: Float = 0   // -1 (left) ... +1 (right)
    public var rightStickY: Float = 0   // -1 (up)   ... +1 (down)
    public var leftTrigger: Float = 0   // 0 ... 1
    public var rightTrigger: Float = 0  // 0 ... 1

    public init() {}

    public static let neutral = GamepadState()
}

public struct RumbleEvent: Sendable {
    public let leftMotor: Float
    public let rightMotor: Float
    public let leftTrigger: Float
    public let rightTrigger: Float
    public let durationMs: UInt16
}

public struct StreamStats: Equatable, Sendable {
    public var rttMs: Double = 0
    public var fps: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var codec: String = "-"
    public var remoteAddress: String = "-"

    public init() {}
}

public enum StreamConnectionState: Equatable, Sendable {
    case idle
    case connecting(String)
    case needsLoginPIN(pinIncorrect: Bool)
    case connected
    case failed(String)

    public var label: String {
        switch self {
        case .idle: return "Idle"
        case .connecting(let step): return step
        case .needsLoginPIN(let incorrect): return incorrect ? "Incorrect PIN — try again" : "Enter PlayStation Login PIN"
        case .connected: return "Connected"
        case .failed(let message): return "Error: \(message)"
        }
    }
}

public protocol StreamSession: AnyObject {
    var console: StreamConsole { get }
    var onVideoFrame: ((CVPixelBuffer) -> Void)? { get set }
    var onStateChange: ((StreamConnectionState) -> Void)? { get set }
    var onStatsUpdate: ((StreamStats) -> Void)? { get set }
    var onRumble: ((RumbleEvent) -> Void)? { get set }
    var supportsInPlaceReconnect: Bool { get }

    func start()
    func stop()
    func reconnect()
    func updateGamepadState(_ state: GamepadState)
    func submitLoginPIN(_ pin: String)
}

public extension StreamSession {
    var supportsInPlaceReconnect: Bool { false }
    func reconnect() {}
    func submitLoginPIN(_ pin: String) {}
}

public protocol StreamSource: AnyObject {
    var platform: ConsolePlatform { get }
    var isAvailable: Bool { get }
    var statusText: String { get }

    func fetchConsoles() async throws -> [StreamConsole]
    func createSession(for console: StreamConsole) -> StreamSession
}
