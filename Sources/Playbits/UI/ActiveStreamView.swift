import SwiftUI

struct ActiveStreamView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var keyboardMouse: KeyboardMouseInputManager
    @ObservedObject var controllerManager: ControllerManager

    init(appState: AppState) {
        self.appState = appState
        self.keyboardMouse = appState.keyboardMouseManager
        self.controllerManager = appState.controllerManager
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            MetalStreamView(filterSettings: appState.filterSettings) { renderer in
                appState.attachRenderer(renderer)
            }
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture {
                #if os(macOS)
                if appState.connectionState == .connected && !appState.showStreamHUD {
                    keyboardMouse.captureMouse()
                }
                #endif
            }

            // Reconnecting / Error overlay (only after initial stream entry; initial bootup is shown on ConsolePickerView)
            if appState.hasEnteredStream {
                if case .connecting(let step) = appState.connectionState {
                    VStack(spacing: 16) {
                        ProgressView()
                            .controlSize(.large)
                        Text(step)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                        Button("Cancel") {
                            appState.disconnect()
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                    .padding(28)
                    .background(RoundedRectangle(cornerRadius: 18).fill(.black.opacity(0.75)))
                } else if case .failed(let message) = appState.connectionState {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.orange)
                        Text(message)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                        HStack(spacing: 12) {
                            if appState.activeConsole != nil {
                                Button("Reconnect") {
                                    appState.reconnectActiveSession()
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            Button("Back to Consoles") {
                                appState.disconnect()
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)
                        }
                    }
                    .padding(28)
                    .background(RoundedRectangle(cornerRadius: 18).fill(.black.opacity(0.85)))
                }
            }

            // Compact top-right stats + HUD toggle bar
            if appState.hasEnteredStream {
                VStack {
                    HStack {
                        if appState.connectionState == .connected && appState.showDebugOverlay {
                            statsPill
                        }
                        Spacer()
                        Button {
                            if !appState.showStreamHUD {
                                keyboardMouse.releaseMouseCapture()
                            }
                            appState.showStreamHUD.toggle()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(9)
                                .background(Circle().fill(.black.opacity(0.55)))
                        }
                        .buttonStyle(.plain)
                        .help("MetalFX & Stream Settings (Esc)")
                    }
                    .padding(16)
                    Spacer()
                }
            }

            // Slide-over MetalFX & Filter HUD
            if appState.showStreamHUD {
                HStack {
                    Spacer()
                    metalHUDPanel
                        .transition(.move(edge: .trailing))
                }
                .padding(16)
            }
        }
        .onKeyPress(.escape) {
            withAnimation(.easeInOut(duration: 0.18)) {
                appState.showStreamHUD.toggle()
            }
            return .handled
        }
    }

    private var statsPill: some View {
        let s = appState.streamStats
        return HStack(spacing: 12) {
            Text(appState.activeConsole?.name ?? "")
                .fontWeight(.semibold)
            if s.width > 0 {
                Text("\(s.width)×\(s.height)")
            }
            if s.fps > 0 {
                Text(String(format: "%.0f fps", s.fps))
            }
            if s.rttMs > 0 {
                Text(String(format: "%.0f ms", s.rttMs))
                    .foregroundStyle(s.rttMs < 60 ? .green : (s.rttMs < 110 ? .yellow : .orange))
            }
            Text(appState.filterSettings.useMetalFX ? "MetalFX" : "Metal")
                .foregroundStyle(.cyan)
            if appState.filterSettings.frameGen && FrameInterpolatorSupport.isSupported {
                Text("2x FG")
                    .foregroundStyle(.purple)
            }
            #if os(macOS)
            Text(keyboardMouse.isMouseCaptured ? "Mouse Locked · Esc" : "Click to lock mouse")
                .foregroundStyle(keyboardMouse.isMouseCaptured ? .white.opacity(0.65) : .white.opacity(0.85))
            #endif
        }
        .font(.system(size: 12, weight: .medium, design: .monospaced))
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(.black.opacity(0.55)))
    }

    private var metalHUDPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Playbits MetalFX")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    appState.showStreamHUD = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }

            Toggle("MetalFX Spatial Upscaling", isOn: $appState.filterSettings.useMetalFX)
            if FrameInterpolatorSupport.isSupported {
                Toggle("Frame Generation (2x)", isOn: $appState.filterSettings.frameGen)
            }
            Toggle("Fill Screen (No Black Bars)", isOn: $appState.filterSettings.fillScreen)
            Toggle("Show Debug Overlay", isOn: $appState.showDebugOverlay)
            Toggle("H.264 Debanding", isOn: $appState.filterSettings.deband)

            sliderRow(
                title: "CAS Sharpening",
                valueText: "\(Int(appState.filterSettings.sharpening * 100))%",
                value: $appState.filterSettings.sharpening,
                range: 0...1
            )

            sliderRow(
                title: "Vibrance",
                valueText: "\(Int(appState.filterSettings.vibrance * 100))%",
                value: $appState.filterSettings.vibrance,
                range: -0.5...1.0
            )

            sliderRow(
                title: "Contrast",
                valueText: "\(Int(appState.filterSettings.contrast * 100))%",
                value: $appState.filterSettings.contrast,
                range: 0.5...1.5
            )

            sliderRow(
                title: "Brightness",
                valueText: "\(Int(appState.filterSettings.brightness * 100))%",
                value: $appState.filterSettings.brightness,
                range: -0.25...0.25
            )

            #if os(macOS)
            Divider().opacity(0.25)

            sliderRow(
                title: "Mouse Sensitivity",
                valueText: String(format: "%.1fx", keyboardMouse.mouseSensitivity),
                value: $keyboardMouse.mouseSensitivity,
                range: 0.2...3.0
            )

            let layout = controllerManager.activeControllerLayout
            Text("WASD Move · Mouse Aim · LMB/RMB \(layout.rightTriggerLabel)/\(layout.leftTriggerLabel) · Space/Shift \(layout.label(for: .south)) · C \(layout.label(for: .east)) · R \(layout.label(for: .west)) · F \(layout.label(for: .north)) · Q/E \(layout.leftBumperLabel)/\(layout.rightBumperLabel) · Esc HUD")
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
            #endif

            if appState.streamStats.remoteAddress != "-" {
                Text("Peer: \(appState.streamStats.remoteAddress)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
            }

            Divider()

            HStack {
                Button("Reset") {
                    appState.filterSettings = MetalFilterSettings()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Disconnect", role: .destructive) {
                    appState.disconnect()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(18)
        .frame(width: 290)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        )
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Float>,
        range: ClosedRange<Float>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Text(valueText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
            }
            Slider(value: value, in: range)
        }
    }
}
