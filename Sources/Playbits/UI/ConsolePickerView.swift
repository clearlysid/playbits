#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import SwiftUI

struct ConsolePickerView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var controllerManager: ControllerManager
    @State private var loginPIN: String = ""
    @FocusState private var isPINFieldFocused: Bool

    private var isConnecting: Bool {
        appState.activeConsole != nil
    }

    #if os(macOS)
    private static let backdropImage: NSImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "backdrop", withExtension: "jpg") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    private static let logoImage: NSImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "playbit_logo", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()
    #elseif os(iOS)
    private static let backdropImage: UIImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "backdrop", withExtension: "jpg") else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }()

    private static let logoImage: UIImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "playbit_logo", withExtension: "png") else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }()
    #endif

    @ViewBuilder
    private var backdropSwiftUIImage: some View {
        #if os(macOS)
        if let img = Self.backdropImage {
            Image(nsImage: img).resizable()
        }
        #elseif os(iOS)
        if let img = Self.backdropImage {
            Image(uiImage: img).resizable()
        }
        #endif
    }

    @ViewBuilder
    private var logoSwiftUIImage: some View {
        #if os(macOS)
        if let img = Self.logoImage {
            Image(nsImage: img).resizable().interpolation(.high)
        }
        #elseif os(iOS)
        if let img = Self.logoImage {
            Image(uiImage: img).resizable().interpolation(.high)
        }
        #endif
    }

    var body: some View {
        ZStack {
            // Full-bleed GTA 6 backdrop with Xbox-style bottom vignette
            GeometryReader { geo in
                if Self.backdropImage != nil {
                    backdropSwiftUIImage
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Color(red: 0.06, green: 0.07, blue: 0.10)
                }
            }
            .ignoresSafeArea()

            // Subtle top & strong bottom gradient so artwork shines up top and cards pop at the bottom
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.35), location: 0.0),
                    .init(color: .black.opacity(0.05), location: 0.30),
                    .init(color: .black.opacity(0.45), location: 0.62),
                    .init(color: .black.opacity(0.88), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 44)
                    .padding(.top, 30)
                    .opacity(isConnecting ? 0 : 1)
                    .offset(y: isConnecting ? -18 : 0)
                    .allowsHitTesting(!isConnecting)
                    .animation(.easeInOut(duration: 0.34), value: isConnecting)

                Spacer(minLength: 0)

                contentArea
                    .padding(.bottom, 8)

                controllerLegendBar
                    .padding(.horizontal, 44)
                    .padding(.bottom, 22)
            }
        }
        .animation(.spring(response: 0.52, dampingFraction: 0.86), value: isConnecting)
        .onAppear {
            Task { await appState.refreshConsoles() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if appState.activeConsole == nil {
                Task { await appState.refreshConsoles(silent: true) }
            }
        }
        #elseif os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if appState.activeConsole == nil {
                Task { await appState.refreshConsoles(silent: true) }
            }
        }
        #endif
        .onKeyPress(.leftArrow) {
            guard !isConnecting else { return .ignored }
            appState.handleNavAction(.left)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard !isConnecting else { return .ignored }
            appState.handleNavAction(.right)
            return .handled
        }
        .onKeyPress(.return) {
            guard !isConnecting else { return .ignored }
            appState.handleNavAction(.confirm)
            return .handled
        }
        .onKeyPress(.escape) {
            guard isConnecting else { return .ignored }
            withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                appState.disconnect()
            }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "rR")) { _ in
            guard !isConnecting else { return .ignored }
            appState.handleNavAction(.refresh)
            return .handled
        }
        .sheet(isPresented: $appState.showAddConsoleSheet) {
            AddConsoleSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showPairPlayStationSheet) {
            PairPlayStationSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showPSNLoginSheet) {
            PSNLoginSheet(appState: appState)
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 18) {
                if Self.logoImage != nil {
                    logoSwiftUIImage
                        .aspectRatio(contentMode: .fit)
                        .frame(height: 48)
                        .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
                }

                Text("Stream games from yours or your friends' consoles or game subscriptions. Good luck, have fun!")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineSpacing(6)
                    .frame(maxWidth: 420, alignment: .leading)
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 1)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        let consoles = appState.consoles
        if appState.isLoadingConsoles && consoles.isEmpty {
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("Discovering consoles…")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
            }
            .padding(.horizontal, 44)
            .padding(.vertical, 40)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .center, spacing: 22) {
                    ForEach(Array(consoles.enumerated()), id: \.element.id) { index, console in
                        let isSelectedActive = appState.activeConsole?.id == console.id
                        if !isConnecting || isSelectedActive {
                            ConsoleCardView(
                                console: console,
                                isFocused: isConnecting ? isSelectedActive : (index == appState.selectedIndex),
                                isConnecting: isSelectedActive
                            )
                            .transition(
                                .asymmetric(
                                    insertion: .opacity.combined(with: .offset(y: -48)),
                                    removal: .opacity.combined(with: .offset(y: -48))
                                )
                            )
                            .onTapGesture {
                                guard !isConnecting else { return }
                                appState.selectedIndex = index
                                appState.connect(to: console)
                            }
                        }
                    }

                    if !isConnecting {
                        AddConsoleCardView(isFocused: appState.selectedIndex == consoles.count)
                            .transition(
                                .asymmetric(
                                    insertion: .opacity.combined(with: .offset(y: -48)),
                                    removal: .opacity.combined(with: .offset(y: -48))
                                )
                            )
                            .onTapGesture {
                                appState.selectedIndex = consoles.count
                                appState.showAddConsoleSheet = true
                            }
                    }

                    if isConnecting {
                        bootupStatusView
                            .padding(.leading, 18)
                            .transition(.opacity.combined(with: .offset(y: 16)))
                    }
                }
                .padding(.horizontal, 44)
                .padding(.vertical, 28)
            }
            .scrollDisabled(isConnecting)
            .scrollClipDisabled()
        }
    }

    @ViewBuilder
    private var bootupStatusView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .needsLoginPIN(let pinIncorrect) = appState.connectionState {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    Text("Enter PlayStation Login PIN")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.white)
                }

                if pinIncorrect {
                    Text("Incorrect PIN — please try again.")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.orange)
                } else {
                    Text("This PS5 profile has a 4-digit passcode enabled.")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                }

                HStack(spacing: 10) {
                    SecureField("4-digit PIN", text: $loginPIN)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                        .focused($isPINFieldFocused)
                        .onSubmit {
                            let pin = loginPIN
                            loginPIN = ""
                            appState.submitLoginPIN(pin)
                        }

                    Button("Unlock") {
                        let pin = loginPIN
                        loginPIN = ""
                        appState.submitLoginPIN(pin)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(loginPIN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Back") {
                        loginPIN = ""
                        withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                            appState.disconnect()
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .controlSize(.regular)
                }
                .padding(.top, 2)
                .onAppear {
                    loginPIN = ""
                    isPINFieldFocused = true
                }
            } else if case .failed(let message) = appState.connectionState {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text("Connection Failed")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.white)
                }

                Text(message)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)

                HStack(spacing: 12) {
                    if let console = appState.activeConsole {
                        Button("Try Again") {
                            appState.connect(to: console)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    Button("Back") {
                        withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                            appState.disconnect()
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            } else {
                let visibleSteps = Array(appState.bootupSteps.suffix(4))
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(visibleSteps.enumerated()), id: \.element) { idx, step in
                        let isCurrent = idx == visibleSteps.count - 1
                        HStack(spacing: 10) {
                            if isCurrent {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                    .frame(width: 16, height: 16)
                            } else {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.45))
                                    .frame(width: 16, height: 16)
                            }

                            Text(step)
                                .font(.system(size: isCurrent ? 17 : 14, weight: isCurrent ? .semibold : .medium))
                                .foregroundStyle(.white.opacity(isCurrent ? 0.95 : 0.48))
                                .shadow(color: .black.opacity(0.55), radius: 6, y: 1)
                        }
                        .transition(.opacity.combined(with: .offset(y: 8)))
                    }
                }
                .animation(.easeOut(duration: 0.28), value: appState.bootupSteps)
            }
        }
        .frame(maxWidth: 460, minHeight: 168, alignment: .leading)
    }

    private var controllerLegendBar: some View {
        HStack(spacing: 22) {
            if isConnecting {
                holdToCancelLegendItem
                    .transition(.opacity)
            } else {
                legendItem(badge: "A", label: "Select")
                    .transition(.opacity)
                legendItem(badge: "← →", label: "Navigate")
                    .transition(.opacity)
            }
            Spacer()
        }
        .animation(.easeInOut(duration: 0.25), value: isConnecting)
    }

    private var holdToCancelLegendItem: some View {
        let progress = controllerManager.cancelHoldProgress
        return Button {
            withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                appState.disconnect()
            }
        } label: {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .stroke(.white.opacity(0.28), lineWidth: 2)
                        .frame(width: 24, height: 24)

                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 24, height: 24)
                        .animation(.linear(duration: 0.04), value: progress)

                    Text("B")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(.white.opacity(0.92)))
                }

                Text("Hold B to cancel")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func legendItem(badge: String, label: String) -> some View {
        HStack(spacing: 7) {
            Text(badge)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(.white.opacity(0.9)))
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
        }
    }
}

private struct ConsoleCardView: View {
    let console: StreamConsole
    let isFocused: Bool
    var isConnecting: Bool = false
    @State private var pulseGlow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: console.platform.symbolName)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(11)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(console.platform.accentColor.gradient)
                    )

                Spacer()

                Circle()
                    .fill(console.isAwake ? Color.green : Color.white.opacity(0.3))
                    .frame(width: 9, height: 9)
                    .shadow(color: console.isAwake ? Color.green.opacity(0.75) : .clear, radius: 5)
            }

            Spacer()

            VStack(alignment: .leading, spacing: 3) {
                Text(console.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(console.displayModel)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(20)
        .frame(width: 280, height: 168)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(isFocused ? 0.12 : 0.0))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isFocused ? Color.white.opacity(isConnecting && pulseGlow ? 0.55 : 0.92) : Color.clear,
                    lineWidth: 2.5
                )
        )
        .scaleEffect(isFocused ? 1.05 : 1.0)
        .shadow(
            color: isFocused ? .white.opacity(isConnecting && pulseGlow ? 0.34 : 0.22) : .black.opacity(0.3),
            radius: isFocused ? (isConnecting && pulseGlow ? 24 : 18) : 10,
            y: 8
        )
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isFocused)
        .onChange(of: isConnecting) { _, connecting in
            if connecting {
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    pulseGlow = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.25)) {
                    pulseGlow = false
                }
            }
        }
        .onAppear {
            if isConnecting {
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    pulseGlow = true
                }
            }
        }
    }
}

private struct AddConsoleCardView: View {
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(.white.opacity(isFocused ? 0.98 : 0.6))

            Text("Add Console")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(isFocused ? 0.98 : 0.65))
        }
        .frame(width: 280, height: 168)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(isFocused ? 0.45 : 0.25))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(isFocused ? 0.92 : 0.30),
                    style: StrokeStyle(lineWidth: isFocused ? 2.5 : 2, dash: isFocused ? [] : [7, 7])
                )
        )
        .scaleEffect(isFocused ? 1.05 : 1.0)
        .shadow(color: isFocused ? .white.opacity(0.20) : .clear, radius: 16, y: 6)
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isFocused)
    }
}
