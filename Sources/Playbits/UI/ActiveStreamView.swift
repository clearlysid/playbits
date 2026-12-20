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
        let t = appState.rendererTelemetry
        let resolutionText = s.width > 0 ? "\(s.width)×\(s.height)" : "—×—"
        let fgActive = appState.filterSettings.frameGen && FrameInterpolatorSupport.isSupported
        let fpsText: String = {
            if fgActive && t.presentedFps > 0 {
                let isDeduped30 = appState.filterSettings.smartDedupe && t.fgUniqueSourceFps > 0 && t.fgUniqueSourceFps < s.fps * 0.78
                let inFps: String
                if isDeduped30 {
                    inFps = String(format: "%.0f*", t.fgUniqueSourceFps)
                } else {
                    inFps = s.fps > 0 ? String(format: "%.0f", s.fps) : "--"
                }
                return String(format: "%@→%.0f fps", inFps, t.presentedFps)
            }
            if t.presentedFps > 0 {
                return String(format: "%.0f fps", t.presentedFps)
            }
            return s.fps > 0 ? String(format: "%.0f fps", s.fps) : "-- fps"
        }()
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

            statsDivider

            Text(verbatim: fpsText)
                .foregroundStyle(fgActive && t.interpolatedFps > 5 ? .green : (s.fps > 0 ? .white.opacity(0.9) : .white.opacity(0.45)))

            statsDivider

            Text(verbatim: rttText)
                .foregroundStyle(rttColor)

            statsDivider

            Text(t.activeUpscalerLabel)
                .foregroundStyle(.cyan)

            if fgActive {
                statsDivider
                let fgLabel = t.fgLastError != nil
                    ? "FG ERR"
                    : (t.fgProcessMs > 0 ? String(format: "2× %.1fms", t.fgProcessMs) : "2× FG")
                Text(verbatim: fgLabel)
                    .foregroundStyle(t.fgLastError != nil ? .orange : .purple)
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
        let s = appState.streamStats
        let t = appState.rendererTelemetry

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Stream & Fidelity")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if s.remoteAddress != "-" {
                    Text(s.remoteAddress)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            // Live pipeline telemetry strip
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: "In: \(s.width)×\(s.height) @ \(String(format: "%.0f", s.fps)) fps")
                    Spacer()
                    Text(verbatim: "Out: \(t.outputWidth)×\(t.outputHeight) @ \(String(format: "%.0f", t.presentedFps)) fps")
                        .foregroundStyle(.cyan)
                }
                HStack {
                    Text(verbatim: "Display: \(t.displayMaxFPS)Hz")
                    Spacer()
                    Text(verbatim: "Thermal: \(t.thermalLabel)")
                        .foregroundStyle(t.isThermallyElevated ? .orange : .secondary)
                }
                if appState.filterSettings.frameGen && FrameInterpolatorSupport.isSupported {
                    HStack(spacing: 6) {
                        Text(verbatim: "FG: \(t.fgEngineLabel)")
                            .foregroundStyle(.purple)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(verbatim: String(format: "+%.0f · %.1fms · %d drop", t.interpolatedFps, t.fgProcessMs, t.fgDroppedCount))
                            .foregroundStyle(t.interpolatedFps > 5 ? .green : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    if appState.filterSettings.smartDedupe && t.fgUniqueSourceFps > 0 {
                        HStack {
                            Text(verbatim: String(format: "Unique: %.0f fps", t.fgUniqueSourceFps))
                            Spacer()
                            Text(verbatim: "Dupes skipped: \(t.fgDuplicateSkipCount)")
                        }
                    }
                    if let err = t.fgLastError {
                        Text(verbatim: "FG Error: \(err)")
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
            }
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white.opacity(0.05)))

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 10) {
                    // Upscaling controls
                    VStack(alignment: .leading, spacing: 8) {
                        Text("UPSCALING")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)

                        segmentedRow(
                            options: UpscalerMode.availableModes,
                            selection: $appState.filterSettings.upscaler,
                            label: { $0.rawValue }
                        )

                        if appState.filterSettings.upscaler != .off {
                            HStack {
                                Text("Max Resolution")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.9))
                                Spacer()
                                segmentedRow(
                                    options: UpscaleResolutionCap.allCases,
                                    selection: $appState.filterSettings.upscaleCap,
                                    label: { $0.label }
                                )
                                .frame(width: 158)
                            }
                        }

                        hudToggleRow("Fill Screen", isOn: $appState.filterSettings.fillScreen)
                        hudToggleRow("4:2:0 Chroma Siting Fix", isOn: $appState.filterSettings.chromaSiting)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))

                    // Frame Generation controls
                    if FrameInterpolatorSupport.isSupported {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("FRAME GENERATION")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)

                            hudToggleRow("2× Frame Generation", isOn: $appState.filterSettings.frameGen)

                            if appState.filterSettings.frameGen {
                                if FrameInterpolatorSupport.isLowLatencySupported && FrameInterpolatorSupport.isOpticalFlowSupported {
                                    segmentedRow(
                                        options: FrameGenEngine.allCases,
                                        selection: $appState.filterSettings.frameGenEngine,
                                        label: { $0.rawValue }
                                    )
                                }

                                HStack {
                                    Text("Display Rate Cap")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.primary.opacity(0.9))
                                    Spacer()
                                    segmentedRow(
                                        options: [60, 120],
                                        selection: $appState.filterSettings.frameGenTargetFPS,
                                        label: { "\($0) Hz" }
                                    )
                                    .frame(width: 124)
                                }

                                hudToggleRow("Smart 30fps Dedupe", isOn: $appState.filterSettings.smartDedupe)

                                if appState.filterSettings.smartDedupe && t.displayMaxFPS >= 100 {
                                    HStack {
                                        Text("30fps Target")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(.primary.opacity(0.9))
                                        Spacer()
                                        segmentedRow(
                                            options: [false, true],
                                            selection: $appState.filterSettings.target30fps4x,
                                            label: { $0 ? "4× (120)" : "2× (60)" }
                                        )
                                        .frame(width: 144)
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))
                    }

                    // Sharpening & Debanding controls
                    VStack(alignment: .leading, spacing: 9) {
                        Text("SHARPENING & DEBANDING")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)

                        sliderRow(
                            title: "RCAS Sharpening",
                            valueText: "\(Int(appState.filterSettings.sharpening * 100))%",
                            value: $appState.filterSettings.sharpening,
                            range: 0...1
                        )

                        hudToggleRow("Temporal Debanding", isOn: $appState.filterSettings.deband)

                        if appState.filterSettings.deband {
                            sliderRow(
                                title: "Deband Strength",
                                valueText: "\(Int(appState.filterSettings.debandStrength * 100))%",
                                value: $appState.filterSettings.debandStrength,
                                range: 0...1
                            )
                            sliderRow(
                                title: "Deband Threshold",
                                valueText: String(format: "%.1f%%", appState.filterSettings.debandThreshold * 100),
                                value: $appState.filterSettings.debandThreshold,
                                range: 0.005...0.08
                            )
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))

                    // Color Grading controls
                    VStack(alignment: .leading, spacing: 9) {
                        Text("COLOR")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)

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

                    // Overlay toggle
                    VStack(spacing: 8) {
                        hudToggleRow("Debug Overlay", isOn: $appState.showDebugOverlay)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white.opacity(0.06)))
                }
            }
            .frame(maxHeight: 460)

            HStack {
                Button("Reset Defaults") {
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
        .frame(width: 336)
        .preferredColorScheme(.dark)
    }

    private func segmentedRow<T: Hashable>(
        options: [T],
        selection: Binding<T>,
        label: @escaping (T) -> String
    ) -> some View {
        HStack(spacing: 4) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection.wrappedValue == option
                Button {
                    selection.wrappedValue = option
                } label: {
                    Text(label(option))
                        .font(.system(size: 11, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? Color.white.opacity(0.22) : Color.white.opacity(0.05))
                        )
                }
                .buttonStyle(.plain)
            }
        }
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
