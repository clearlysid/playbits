import GameController
import SwiftUI

/// The concrete controller button glyph layout shown in the Playbits UI.
enum ControllerLayout: String, CaseIterable, Identifiable, Codable {
    case xbox
    case playstation
    case nintendo

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .xbox: return "Xbox"
        case .playstation: return "PlayStation"
        case .nintendo: return "Nintendo"
        }
    }

    /// Logical controller button used for UI hints and glyph rendering.
    enum ButtonGlyph {
        case south          // Xbox A · PlayStation Cross · Nintendo B
        case east           // Xbox B · PlayStation Circle · Nintendo A
        case west           // Xbox X · PlayStation Square · Nintendo Y
        case north          // Xbox Y · PlayStation Triangle · Nintendo X
        case confirm        // Menu confirm: Xbox A · PlayStation Cross · Nintendo A (East)
        case cancel         // Menu cancel: Xbox B · PlayStation Circle · Nintendo B (South)
        case dpadHorizontal // Left / Right navigation
    }

    /// Resolves semantic menu buttons (`.confirm`, `.cancel`) to physical face positions.
    func resolvedFaceButton(for glyph: ButtonGlyph) -> ButtonGlyph {
        switch glyph {
        case .confirm:
            return self == .nintendo ? .east : .south
        case .cancel:
            return self == .nintendo ? .south : .east
        default:
            return glyph
        }
    }

    /// Text representation for prose and HUD mapping strings.
    func label(for glyph: ButtonGlyph) -> String {
        let resolved = resolvedFaceButton(for: glyph)
        switch (self, resolved) {
        case (.xbox, .south): return "A"
        case (.xbox, .east): return "B"
        case (.xbox, .west): return "X"
        case (.xbox, .north): return "Y"
        case (.playstation, .south): return "✕"
        case (.playstation, .east): return "○"
        case (.playstation, .west): return "□"
        case (.playstation, .north): return "△"
        case (.nintendo, .south): return "B"
        case (.nintendo, .east): return "A"
        case (.nintendo, .west): return "Y"
        case (.nintendo, .north): return "X"
        case (_, .dpadHorizontal): return "← →"
        default: return ""
        }
    }

    /// SF Symbol name for PlayStation geometric shapes (`nil` for lettered layouts).
    func sfSymbolName(for glyph: ButtonGlyph) -> String? {
        guard self == .playstation else { return nil }
        switch resolvedFaceButton(for: glyph) {
        case .south: return "xmark"
        case .east: return "circle"
        case .west: return "square"
        case .north: return "triangle"
        default: return nil
        }
    }

    var leftBumperLabel: String {
        switch self {
        case .xbox: return "LB"
        case .playstation: return "L1"
        case .nintendo: return "L"
        }
    }

    var rightBumperLabel: String {
        switch self {
        case .xbox: return "RB"
        case .playstation: return "R1"
        case .nintendo: return "R"
        }
    }

    var leftTriggerLabel: String {
        switch self {
        case .xbox: return "LT"
        case .playstation: return "L2"
        case .nintendo: return "ZL"
        }
    }

    var rightTriggerLabel: String {
        switch self {
        case .xbox: return "RT"
        case .playstation: return "R2"
        case .nintendo: return "ZR"
        }
    }

    /// Detects the controller's physical button layout using GameController profile subclasses,
    /// hardware SF Symbol metadata, product category, and vendor name.
    static func detect(from controller: GCController) -> ControllerLayout {
        if let gp = controller.extendedGamepad {
            if gp is GCDualSenseGamepad || gp is GCDualShockGamepad {
                return .playstation
            }
            if gp is GCXboxGamepad {
                return .xbox
            }

            let aSymbol = (gp.buttonA.sfSymbolsName ?? "").lowercased()
            let bSymbol = (gp.buttonB.sfSymbolsName ?? "").lowercased()
            if aSymbol.contains("xmark") || bSymbol.contains("circle.circle") {
                return .playstation
            }
            if aSymbol.hasPrefix("b.circle") && bSymbol.hasPrefix("a.circle") {
                return .nintendo
            }
        }

        let descriptor = "\(controller.productCategory) \(controller.vendorName ?? "")".lowercased()
        if descriptor.contains("dualsense")
            || descriptor.contains("dualshock")
            || descriptor.contains("playstation")
            || descriptor.contains("sony")
            || descriptor.contains("ps5")
            || descriptor.contains("ps4") {
            return .playstation
        }
        if descriptor.contains("nintendo")
            || descriptor.contains("switch")
            || descriptor.contains("joy-con")
            || descriptor.contains("joycon")
            || descriptor.contains("pro controller") {
            return .nintendo
        }
        if descriptor.contains("xbox") || descriptor.contains("microsoft") {
            return .xbox
        }

        return .xbox
    }
}

/// User preference in Settings for which controller button layout to display.
enum ControllerLayoutPreference: String, CaseIterable, Identifiable, Codable {
    case auto
    case xbox
    case playstation
    case nintendo

    static let userDefaultsKey = "playbits.controllerLayoutPreference"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .xbox: return "Xbox"
        case .playstation: return "PlayStation"
        case .nintendo: return "Nintendo"
        }
    }

    func resolve(detected: ControllerLayout?) -> ControllerLayout {
        switch self {
        case .auto: return detected ?? .xbox
        case .xbox: return .xbox
        case .playstation: return .playstation
        case .nintendo: return .nintendo
        }
    }

    static func loadFromDefaults() -> ControllerLayoutPreference {
        guard let raw = UserDefaults.standard.string(forKey: userDefaultsKey),
              let pref = ControllerLayoutPreference(rawValue: raw) else {
            return .auto
        }
        return pref
    }

    func saveToDefaults() {
        UserDefaults.standard.set(rawValue, forKey: Self.userDefaultsKey)
    }
}

/// Crisp circular or capsule button prompt badge that adapts to Xbox, PlayStation, and Nintendo layouts.
struct ControllerButtonBadge: View {
    let glyph: ControllerLayout.ButtonGlyph
    let layout: ControllerLayout
    var size: CGFloat = 20

    var body: some View {
        switch glyph {
        case .dpadHorizontal:
            Text(layout.label(for: glyph))
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(.white.opacity(0.9)))
        default:
            ZStack {
                Circle()
                    .fill(.white.opacity(0.92))
                    .frame(width: size, height: size)

                if let symbolName = layout.sfSymbolName(for: glyph) {
                    Image(systemName: symbolName)
                        .font(.system(size: size * 0.52, weight: .heavy))
                        .foregroundStyle(.black)
                } else {
                    Text(layout.label(for: glyph))
                        .font(.system(size: size * 0.58, weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                }
            }
        }
    }
}
