import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject var controllerManager: ControllerManager
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        self.controllerManager = appState.controllerManager
    }

    enum Tab: String, CaseIterable, Identifiable {
        case features = "Features"
        case about = "About"
        case licenses = "Licenses"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .features: return "flask.fill"
            case .about: return "info.circle.fill"
            case .licenses: return "doc.text.fill"
            }
        }
    }

    @State private var selectedTab: Tab = .features
    @State private var turnCacheCleared = false

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "Version \(short) (\(build))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Settings")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                ForEach(Tab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: tab.symbolName)
                            Text(tab.rawValue)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? Color.white.opacity(0.18) : Color.white.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            Group {
                switch selectedTab {
                case .features:
                    featuresSection
                case .about:
                    aboutSection
                case .licenses:
                    licensesSection
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            HStack {
                #if os(macOS)
                Button {
                    PlaybitsStorage.openDataFolderInFinder()
                } label: {
                    Label("Data Folder", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                #endif

                Spacer()

                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            }
        }
        .padding(24)
        .frame(width: 540, height: 470)
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            if let idx = Tab.allCases.firstIndex(of: selectedTab), idx > 0 {
                selectedTab = Tab.allCases[idx - 1]
            }
            return .handled
        }
        .onKeyPress(.rightArrow) {
            if let idx = Tab.allCases.firstIndex(of: selectedTab), idx + 1 < Tab.allCases.count {
                selectedTab = Tab.allCases[idx + 1]
            }
            return .handled
        }
    }

    private var featuresSection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Stream Upscaling")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Upscale 720p/1080p stream to native Retina resolution with 16-bit float precision")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        ForEach(UpscalerMode.availableModes) { mode in
                            let isSelected = appState.filterSettings.upscaler == mode
                            Button {
                                appState.filterSettings.upscaler = mode
                            } label: {
                                Text(mode.rawValue)
                                    .font(.system(size: 12, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .foregroundStyle(isSelected ? .white : .secondary)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(isSelected ? Color.white.opacity(0.20) : Color.white.opacity(0.05))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))

                toggleRow(
                    title: "2× Frame Generation",
                    subtitle: "Display-link paced low-latency ML / optical-flow interpolation for 120Hz playback",
                    badge: "Experimental",
                    isOn: $appState.filterSettings.frameGen
                )

                toggleRow(
                    title: "Color Debanding",
                    subtitle: "Smooths 8-bit compression banding in dark scenes",
                    isOn: $appState.filterSettings.deband
                )

                toggleRow(
                    title: "Stream Stats Overlay",
                    subtitle: "Show FPS, resolution, and stream telemetry during gameplay",
                    isOn: $appState.showDebugOverlay
                )

                controllerLayoutRow

                Divider()
                    .padding(.vertical, 2)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PlayStation NAT / Relay Cache")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Reset remembered relay routes so consoles re-test direct P2P")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(turnCacheCleared ? "Cleared" : "Reset") {
                        clearStickyTURNCache()
                        turnCacheCleared = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(turnCacheCleared)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))
            }
        }
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image("playbit_logo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 40)

                Spacer()

                Text(appVersion)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(.white.opacity(0.08)))
            }

            Text("Playbits is a native Apple Silicon & iPadOS console streaming client built with Swift, MetalFX, VideoToolbox, WebRTC, and libchiaki.")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .lineSpacing(4)

            VStack(alignment: .leading, spacing: 8) {
                infoRow(label: "Backends", value: "Xbox Remote Play, PlayStation Remote Play, GeForce NOW")
                infoRow(label: "Video Pipeline", value: "Zero-copy VideoToolbox → Neural SR / FSR 1.0 / MetalFX → 16-bit RCAS")
                infoRow(label: "NAT Traversal", value: "Direct UDP RUDP + Cloudflare Realtime TURN fallback")
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))

            Spacer(minLength: 0)
        }
    }

    private var licensesSection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                licenseRow(
                    name: "chiaki-ng (libchiaki)",
                    license: "AGPL-3.0",
                    note: "PlayStation 4 & PlayStation 5 Remote Play protocol implementation"
                )
                licenseRow(
                    name: "WebRTC (stasel/WebRTC)",
                    license: "BSD-3-Clause",
                    note: "Real-time media transport for Xbox Remote Play and GeForce NOW"
                )
                licenseRow(
                    name: "Sparkle",
                    license: "MIT",
                    note: "macOS software update framework"
                )
                licenseRow(
                    name: "OpenSSL",
                    license: "Apache-2.0",
                    note: "TLS & cryptographic primitives for libchiaki"
                )
                licenseRow(
                    name: "Opus / libcurl / libevent / miniupnpc / json-c / nanopb",
                    license: "BSD / MIT / zlib",
                    note: "Audio decoding, networking, and protocol serialization"
                )
            }
        }
    }

    private var controllerLayoutSubtitle: String {
        if controllerManager.layoutPreference == .auto {
            if let detected = controllerManager.detectedControllerLayout {
                return "Auto · Detected \(detected.displayName) controller"
            }
            return "Auto · Matches your active Xbox, PlayStation, or Nintendo controller"
        }
        return "Always show \(controllerManager.layoutPreference.displayName) button prompts"
    }

    private var controllerLayoutRow: some View {
        let activeLayout = controllerManager.activeControllerLayout
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Controller Button Prompts")
                        .font(.system(size: 13, weight: .semibold))
                    Text(controllerLayoutSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 5) {
                    ControllerButtonBadge(glyph: .south, layout: activeLayout, size: 18)
                    ControllerButtonBadge(glyph: .east, layout: activeLayout, size: 18)
                    ControllerButtonBadge(glyph: .west, layout: activeLayout, size: 18)
                    ControllerButtonBadge(glyph: .north, layout: activeLayout, size: 18)
                }
            }

            HStack(spacing: 6) {
                ForEach(ControllerLayoutPreference.allCases) { option in
                    let isSelected = controllerManager.layoutPreference == option
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            controllerManager.layoutPreference = option
                        }
                    } label: {
                        Text(option.displayName)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .foregroundStyle(isSelected ? .white : .secondary)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isSelected ? Color.white.opacity(0.20) : Color.white.opacity(0.05))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))
    }

    private func toggleRow(
        title: String,
        subtitle: String,
        badge: String? = nil,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    if let badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.orange.opacity(0.16)))
                    }
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
    }

    private func licenseRow(name: String, license: String, note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(name)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(license)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.white.opacity(0.08)))
            }
            Text(note)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))
    }

    private func clearStickyTURNCache() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("playbits.ps.prefersTURN.") {
            defaults.removeObject(forKey: key)
        }
    }
}
