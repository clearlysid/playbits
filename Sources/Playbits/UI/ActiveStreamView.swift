import SwiftUI

struct ActiveStreamView: View {
    @ObservedObject var appState: AppState

    init(appState: AppState) {
        self.appState = appState
    }

    var body: some View {
        GeometryReader { geo in
            let topInset = geo.safeAreaInsets.top
            #if os(macOS)
            let isWindowedTitlebar = topInset > 0
            let topBarHeight = isWindowedTitlebar ? topInset : 44
            #else
            let isWindowedTitlebar = false
            let topBarHeight: CGFloat = 44
            #endif

            ZStack {
                Color.black.ignoresSafeArea()

                MetalStreamView(filterSettings: appState.filterSettings) { renderer in
                    appState.attachRenderer(renderer)
                }
                .ignoresSafeArea()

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

                // Top stats pill + settings toggle aligned cleanly with the macOS titlebar traffic lights
                if appState.hasEnteredStream {
                    VStack(spacing: 0) {
                        HStack(alignment: .center, spacing: 12) {
                            if appState.connectionState == .connected && appState.showDebugOverlay {
                                statsPill
                            }
                            Spacer()
                            Button {
                                appState.showStreamHUD.toggle()
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 28, height: 28)
                                    .background(Circle().fill(.black.opacity(0.55)))
                            }
                            .buttonStyle(.plain)
                            .help("Stream & MetalFX Settings (Esc)")
                            .popover(
                                isPresented: $appState.showStreamHUD,
                                attachmentAnchor: .rect(.bounds),
                                arrowEdge: .bottom
                            ) {
                                metalHUDPanel
                            }
                        }
                        .frame(height: topBarHeight)
                        .padding(.leading, isWindowedTitlebar ? 80 : 16)
                        .padding(.trailing, 14)
                        Spacer()
                    }
                    #if os(macOS)
                    .ignoresSafeArea(.container, edges: .top)
                    #endif
                }
            }
        }
        .onKeyPress(.escape) {
            withAnimation(.easeInOut(duration: 0.18)) {
                appState.showStreamHUD.toggle()
            }
            return .handled
        }
    }

    private var statsDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.18))
            .frame(width: 1, height: 11)
    }

    private var statsPill: some View {
        let s = appState.streamStats
        let resolutionText = s.width > 0 ? "\(s.width)×\(s.height)" : "—×—"
        let fpsText = s.fps > 0 ? String(format: "%.0f fps", s.fps) : "-- fps"
        let rttText = s.rttMs > 0 ? String(format: "%.0f ms", s.rttMs) : "-- ms"
        let rttColor: Color = s.rttMs <= 0
            ? .white.opacity(0.45)
            : (s.rttMs < 60 ? .green : (s.rttMs < 110 ? .yellow : .orange))

        return HStack(spacing: 8) {
            Text(appState.activeConsole?.name ?? "")
                .fontWeight(.semibold)
                .lineLimit(1)

            statsDivider

            Text(verbatim: resolutionText)
                .foregroundStyle(s.width > 0 ? .white.opacity(0.9) : .white.opacity(0.45))
                .frame(width: 66, alignment: .center)

            statsDivider

            Text(verbatim: fpsText)
                .foregroundStyle(s.fps > 0 ? .white.opacity(0.9) : .white.opacity(0.45))
                .frame(width: 50, alignment: .trailing)

            statsDivider

            Text(verbatim: rttText)
                .foregroundStyle(rttColor)
                .frame(width: 44, alignment: .trailing)

            statsDivider

            Text(appState.filterSettings.useMetalFX ? "MetalFX" : "Metal")
                .foregroundStyle(.cyan)
                .frame(width: 50, alignment: .center)

            if appState.filterSettings.frameGen && FrameInterpolatorSupport.isSupported {
                statsDivider
                Text("2x FG")
                    .foregroundStyle(.purple)
                    .frame(width: 36, alignment: .center)
            }
        }
        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(Capsule().fill(.black.opacity(0.58)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.10), lineWidth: 0.75))
    }

    private var metalHUDPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Stream Settings")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if appState.streamStats.remoteAddress != "-" {
                    Text(appState.streamStats.remoteAddress)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            // Display & Upscaling switches
            VStack(spacing: 8) {
                hudToggleRow("MetalFX Upscaling", isOn: $appState.filterSettings.useMetalFX)
                if FrameInterpolatorSupport.isSupported {
                    hudToggleRow("Frame Generation (2×)", isOn: $appState.filterSettings.frameGen)
                }
                hudToggleRow("Fill Screen", isOn: $appState.filterSettings.fillScreen)
                hudToggleRow("H.264 Debanding", isOn: $appState.filterSettings.deband)
                hudToggleRow("Debug Overlay", isOn: $appState.showDebugOverlay)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))

            // Picture sliders
            VStack(spacing: 10) {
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
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))

            HStack {
                Button("Reset Filters") {
                    appState.filterSettings = MetalFilterSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Disconnect", role: .destructive) {
                    appState.showStreamHUD = false
                    appState.disconnect()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(width: 300)
        .preferredColorScheme(.dark)
    }

    private func hudToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Float>,
        range: ClosedRange<Float>
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.9))
                Spacer()
                Text(verbatim: valueText)
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }
}
