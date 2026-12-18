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
    @FocusState private var isPickerFocused: Bool

    // Choreographed splash -> home reveal states
    @State private var splashLogoVisible = false
    @State private var splashShimmer = false
    @State private var splashDismissed = false
    @State private var homeHeaderVisible = false
    @State private var cardsRevealed = false

    // Hold-to-connect state for consoles that are already in-game
    @State private var holdConsoleId: String? = nil
    @State private var holdProgress: Double = 0.0
    @State private var holdTimer: Timer? = nil
    @State private var holdHintConsoleId: String? = nil
    private let holdDuration: TimeInterval = 0.85

    private var isConnecting: Bool {
        appState.activeConsole != nil
    }

    private var hasController: Bool {
        controllerManager.connectedControllerName != nil
    }

    private var activeLayout: ControllerLayout {
        controllerManager.activeControllerLayout
    }

    private var isAnySheetPresented: Bool {
        appState.showAddConsoleSheet ||
        appState.showPairPlayStationSheet ||
        appState.showPSNLoginSheet ||
        appState.showGFNLoginSheet ||
        appState.showGFNGamePicker ||
        appState.showSettingsSheet
    }

    var body: some View {
        ZStack {
            // Full-bleed backdrop with subtle cinematic Ken Burns settle from splash
            GeometryReader { geo in
                Image("backdrop")
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(splashDismissed ? 1.0 : 1.08)
                    .blur(radius: splashDismissed ? 0 : 10)
                    .brightness(splashDismissed ? 0 : -0.18)
                    .clipped()
                    .animation(.easeOut(duration: 0.95), value: splashDismissed)
            }
            .ignoresSafeArea()

            // Subtle top & strong bottom gradient so artwork shines up top and cards pop at the bottom
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(splashDismissed ? 0.35 : 0.72), location: 0.0),
                    .init(color: .black.opacity(splashDismissed ? 0.05 : 0.58), location: 0.30),
                    .init(color: .black.opacity(splashDismissed ? 0.45 : 0.78), location: 0.62),
                    .init(color: .black.opacity(splashDismissed ? 0.88 : 0.95), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .animation(.easeOut(duration: 0.85), value: splashDismissed)
            .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 44)
                    #if os(macOS)
                    .padding(.top, 16)
                    #else
                    .padding(.top, 30)
                    #endif
                    .opacity((homeHeaderVisible && !isConnecting) ? 1 : 0)
                    .offset(y: isConnecting ? -18 : (homeHeaderVisible ? 0 : -14))
                    .allowsHitTesting(homeHeaderVisible && !isConnecting)
                    .animation(.spring(response: 0.58, dampingFraction: 0.86), value: homeHeaderVisible)
                    .animation(.easeInOut(duration: 0.34), value: isConnecting)

                Spacer(minLength: 0)

                contentArea
                    .padding(.bottom, 8)

                bottomBar
                    .padding(.horizontal, 44)
                    .padding(.bottom, 22)
                    .opacity(homeHeaderVisible ? 1 : 0)
                    .animation(.easeOut(duration: 0.45), value: homeHeaderVisible)
            }

            if !splashDismissed {
                splashOverlay
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .focusable(true)
        .focusEffectDisabled(true)
        .focused($isPickerFocused)
        .animation(.spring(response: 0.52, dampingFraction: 0.86), value: isConnecting)
        .onAppear {
            Task { await appState.refreshConsoles() }
            runIntroSequence()
            isPickerFocused = true
        }
        .onChange(of: isAnySheetPresented) { _, presented in
            if !presented {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    isPickerFocused = true
                }
            }
        }
        .onChange(of: isConnecting) { _, connecting in
            if !connecting {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    isPickerFocused = true
                }
            }
        }
        .onChange(of: appState.connectionState) { _, state in
            if case .needsLoginPIN = state {
                isPINFieldFocused = true
            }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if appState.activeConsole == nil {
                Task { await appState.refreshConsoles(silent: true) }
            }
            if !isAnySheetPresented && !isPINFieldFocused {
                isPickerFocused = true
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
            guard splashDismissed, !isConnecting, !isAnySheetPresented else { return .ignored }
            cancelHoldToConnect(showHintIfAborted: false)
            appState.handleNavAction(.left)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard splashDismissed, !isConnecting, !isAnySheetPresented else { return .ignored }
            cancelHoldToConnect(showHintIfAborted: false)
            appState.handleNavAction(.right)
            return .handled
        }
        .onKeyPress(.return, phases: [.down, .up]) { press in
            guard splashDismissed, !isAnySheetPresented else { return .ignored }
            if isConnecting {
                if press.phase == .down, case .failed = appState.connectionState, let console = appState.activeConsole {
                    appState.connect(to: console)
                    return .handled
                }
                return .ignored
            }
            return handleConfirmKeyPress(phase: press.phase)
        }
        .onKeyPress(.space, phases: [.down, .up]) { press in
            guard splashDismissed, !isConnecting, !isAnySheetPresented else { return .ignored }
            return handleConfirmKeyPress(phase: press.phase)
        }
        .onKeyPress(.escape) {
            guard isConnecting, !isAnySheetPresented else { return .ignored }
            withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                appState.disconnect()
            }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "rR")) { _ in
            guard splashDismissed, !isConnecting, !isAnySheetPresented else { return .ignored }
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
        .sheet(isPresented: $appState.showGFNLoginSheet) {
            GFNLoginSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showGFNGamePicker) {
            GFNGamePickerSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showSettingsSheet) {
            SettingsSheet(appState: appState)
        }
    }

    private func handleConfirmKeyPress(phase: KeyPress.Phases) -> KeyPress.Result {
        let idx = appState.selectedIndex
        if idx >= 0, idx < appState.consoles.count, appState.consoles[idx].isInGame {
            let console = appState.consoles[idx]
            if phase == .down {
                startHoldToConnect(for: console, index: idx)
            } else if phase == .up {
                cancelHoldToConnect(showHintIfAborted: true)
            }
            return .handled
        }
        if phase == .down {
            appState.handleNavAction(.confirm)
        }
        return .handled
    }

    private func startHoldToConnect(for console: StreamConsole, index: Int) {
        guard !isConnecting else { return }
        if holdConsoleId == console.id, holdTimer != nil { return }
        cancelHoldToConnect(showHintIfAborted: false)
        appState.selectedIndex = index
        holdConsoleId = console.id
        holdHintConsoleId = nil
        holdProgress = 0.0
        let startedAt = CACurrentMediaTime()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in
            Task { @MainActor in
                guard holdConsoleId == console.id, !isConnecting else {
                    cancelHoldToConnect(showHintIfAborted: false)
                    return
                }
                let elapsed = CACurrentMediaTime() - startedAt
                let progress = min(1.0, max(0.0, elapsed / holdDuration))
                holdProgress = progress
                if progress >= 1.0 {
                    holdTimer?.invalidate()
                    holdTimer = nil
                    holdConsoleId = nil
                    holdProgress = 0.0
                    appState.connect(to: console)
                }
            }
        }
    }

    private func cancelHoldToConnect(showHintIfAborted: Bool) {
        let abortedId = (holdProgress > 0.0 && holdProgress < 1.0) ? holdConsoleId : nil
        holdTimer?.invalidate()
        holdTimer = nil
        holdConsoleId = nil
        withAnimation(.easeOut(duration: 0.16)) {
            holdProgress = 0.0
        }
        if showHintIfAborted, let abortedId {
            withAnimation(.easeOut(duration: 0.2)) {
                holdHintConsoleId = abortedId
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                if holdHintConsoleId == abortedId {
                    withAnimation(.easeOut(duration: 0.3)) {
                        holdHintConsoleId = nil
                    }
                }
            }
        }
    }

    private func runIntroSequence() {
        guard !splashDismissed else { return }

        // 1. Fade & scale in the splash logo + ambient glow
        withAnimation(.spring(response: 0.65, dampingFraction: 0.82)) {
            splashLogoVisible = true
        }
        // 2. Sweep a subtle specular sheen across the logo
        withAnimation(.easeInOut(duration: 0.72).delay(0.18)) {
            splashShimmer = true
        }
        // 3. Dissolve splash into the crisp backdrop and reveal header
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.92) {
            withAnimation(.easeInOut(duration: 0.55)) {
                splashDismissed = true
            }
            withAnimation(.spring(response: 0.58, dampingFraction: 0.86).delay(0.10)) {
                homeHeaderVisible = true
            }
            // 4. Trigger staggered card slide-in from the bottom
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                cardsRevealed = true
                isPickerFocused = true
            }
        }
    }

    private var splashOverlay: some View {
        ZStack {
            // Soft ambient radial glow behind logo
            RadialGradient(
                colors: [
                    Color.white.opacity(splashLogoVisible ? 0.14 : 0.0),
                    Color.blue.opacity(splashLogoVisible ? 0.06 : 0.0),
                    Color.clear,
                ],
                center: .center,
                startRadius: 10,
                endRadius: 260
            )
            .scaleEffect(splashLogoVisible ? 1.15 : 0.75)
            .animation(.easeOut(duration: 0.9), value: splashLogoVisible)

            VStack(spacing: 16) {
                Image("playbit_logo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 76)
                    .overlay(
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.45), .clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(width: 110)
                        .offset(x: splashShimmer ? 220 : -220)
                        .blendMode(.plusLighter)
                        .mask(
                            Image("playbit_logo")
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(height: 76)
                        )
                    )
                    .shadow(color: .white.opacity(splashLogoVisible ? 0.20 : 0.0), radius: 24, y: 0)
                    .scaleEffect(splashLogoVisible ? 1.0 : 0.84)
                    .opacity(splashLogoVisible ? 1.0 : 0.0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 18) {
                Image("playbit_logo")
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 48)
                    .shadow(color: .black.opacity(0.22), radius: 4, y: 1)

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
        ScrollViewReader { scrollProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .center, spacing: 22) {
                    ForEach(Array(consoles.enumerated()), id: \.element.id) { index, console in
                        let isSelectedActive = appState.activeConsole?.id == console.id
                        let isFocusedCard = isConnecting ? isSelectedActive : (index == appState.selectedIndex)
                        let cardHoldProgress: Double = {
                            guard !isConnecting else { return 0 }
                            let local = (holdConsoleId == console.id) ? holdProgress : 0
                            let ctrl = (isFocusedCard && console.isInGame) ? controllerManager.confirmHoldProgress : 0
                            return max(local, ctrl)
                        }()
                        if !isConnecting || isSelectedActive {
                            StaggeredCardReveal(index: index, isEnabled: cardsRevealed) {
                                ConsoleCardView(
                                    console: console,
                                    isFocused: isFocusedCard,
                                    isConnecting: isSelectedActive,
                                    holdProgress: cardHoldProgress,
                                    showHoldHint: !isConnecting && (holdHintConsoleId == console.id || cardHoldProgress > 0)
                                )
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .id(index)
                            .transition(
                                .asymmetric(
                                    insertion: .opacity.combined(with: .offset(y: 44)),
                                    removal: .opacity.combined(with: .offset(y: -36))
                                )
                            )
                            .onTapGesture {
                                guard !isConnecting else { return }
                                appState.selectedIndex = index
                                if console.isInGame {
                                    // Show "Hold to connect" hint when an in-game card is clicked briefly
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        holdHintConsoleId = console.id
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                        if holdHintConsoleId == console.id {
                                            withAnimation(.easeOut(duration: 0.3)) {
                                                holdHintConsoleId = nil
                                            }
                                        }
                                    }
                                } else {
                                    appState.connect(to: console)
                                }
                            }
                            .onLongPressGesture(
                                minimumDuration: holdDuration,
                                maximumDistance: 20,
                                pressing: { pressing in
                                    guard !isConnecting, console.isInGame else { return }
                                    if pressing {
                                        startHoldToConnect(for: console, index: index)
                                    } else {
                                        cancelHoldToConnect(showHintIfAborted: true)
                                    }
                                },
                                perform: {}
                            )
                        }
                    }

                    if !isConnecting && (!appState.isLoadingConsoles || !consoles.isEmpty) {
                        StaggeredCardReveal(index: consoles.count, isEnabled: cardsRevealed) {
                            AddConsoleCardView(isFocused: appState.selectedIndex == consoles.count)
                        }
                        .id(consoles.count)
                        .transition(
                            .asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 44)),
                                removal: .opacity.combined(with: .offset(y: -36))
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
                .frame(minHeight: 224)
            }
            .scrollDisabled(isConnecting)
            .scrollClipDisabled()
            .onChange(of: appState.selectedIndex) { _, newIndex in
                guard !isConnecting else { return }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    scrollProxy.scrollTo(newIndex, anchor: .center)
                }
            }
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
                let visibleSteps = Array(appState.bootupSteps.suffix(5))
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(visibleSteps.enumerated()), id: \.offset) { idx, step in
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

    @ViewBuilder
    private var bottomBar: some View {
        HStack(spacing: 22) {
            if hasController {
                if isConnecting {
                    holdToCancelLegendItem
                        .transition(.opacity)
                } else {
                    if appState.selectedConsoleIsInGame {
                        holdToConnectLegendItem
                            .transition(.opacity)
                    } else {
                        legendItem(glyph: .confirm, label: "Select")
                            .transition(.opacity)
                    }
                    legendItem(glyph: .dpadHorizontal, label: "Navigate")
                        .transition(.opacity)
                }
            } else if isConnecting {
                Button {
                    withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                        appState.disconnect()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Text("Esc")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(.white.opacity(0.14))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                                    )
                            )
                        Text("Cancel")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
            Spacer()

            if !isConnecting {
                Button {
                    appState.showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 34, height: 34)
                        .background(
                            Circle()
                                .fill(.ultraThinMaterial)
                                .environment(\.colorScheme, .dark)
                                .overlay(
                                    Circle()
                                        .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                                )
                        )
                }
                .buttonStyle(.plain)
                .help("Settings")
                .transition(.opacity)
            }
        }
        .frame(minHeight: 26)
        .animation(.easeInOut(duration: 0.25), value: isConnecting)
        .animation(.easeInOut(duration: 0.25), value: hasController)
    }

    private var holdToConnectLegendItem: some View {
        let progress = controllerManager.confirmHoldProgress
        return HStack(spacing: 9) {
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

                ControllerButtonBadge(glyph: .confirm, layout: activeLayout, size: 18)
            }

            Text("Hold to connect")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
        }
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

                    ControllerButtonBadge(glyph: .cancel, layout: activeLayout, size: 18)
                }

                Text("Hold to cancel")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func legendItem(glyph: ControllerLayout.ButtonGlyph, label: String) -> some View {
        HStack(spacing: 7) {
            ControllerButtonBadge(glyph: glyph, layout: activeLayout, size: 20)
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
        }
    }
}

private struct StaggeredCardReveal<Content: View>: View {
    let index: Int
    let isEnabled: Bool
    @ViewBuilder let content: () -> Content
    @State private var shown = false

    var body: some View {
        content()
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 64)
            .scaleEffect(shown ? 1 : 0.94)
            .onAppear {
                if isEnabled {
                    triggerReveal()
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if enabled {
                    triggerReveal()
                }
            }
    }

    private func triggerReveal() {
        guard !shown else { return }
        let delay = min(Double(index), 8.0) * 0.065
        withAnimation(.spring(response: 0.56, dampingFraction: 0.82).delay(delay)) {
            shown = true
        }
    }
}

private struct ConsoleCardView: View {
    let console: StreamConsole
    let isFocused: Bool
    var isConnecting: Bool = false
    var holdProgress: Double = 0.0
    var showHoldHint: Bool = false
    @State private var pulseGlow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(console.platform.accentColor.gradient)

                    Image(systemName: console.platform.symbolName)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 46, height: 46)

                Spacer(minLength: 4)

                if let status = console.liveStatus, !status.isEmpty {
                    statusBadge(status)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.35), value: console.liveStatus)

            Spacer()

            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(console.name)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text(console.displayModel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                }

                Spacer(minLength: 0)

                if showHoldHint {
                    Text("Hold to connect")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(holdProgress > 0 ? 0.92 : 0.72))
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: showHoldHint)
        }
        .padding(20)
        .frame(width: 280, height: 168)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(isFocused ? 0.06 : 0.0))
                )
        )
        .overlay(alignment: .bottomLeading) {
            if holdProgress > 0 {
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color.white.opacity(0.85))
                        .frame(width: geo.size.width * holdProgress, height: 3.5)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .allowsHitTesting(false)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isFocused
                        ? Color.white.opacity(isConnecting && pulseGlow ? 0.22 : 0.38)
                        : Color.white.opacity(0.08),
                    lineWidth: isFocused ? 1.5 : 1.0
                )
        )
        .scaleEffect(isFocused ? 1.04 : 1.0)
        .shadow(
            color: isFocused
                ? .black.opacity(0.45)
                : .black.opacity(0.28),
            radius: isFocused ? (isConnecting && pulseGlow ? 22 : 16) : 10,
            y: 8
        )
        .shadow(
            color: isFocused ? .white.opacity(isConnecting && pulseGlow ? 0.14 : 0.08) : .clear,
            radius: 14,
            y: 0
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

    @ViewBuilder
    private func statusBadge(_ status: String) -> some View {
        let isPlaying = status.hasPrefix("Playing ")
        let isOnline = status == "Online"
        HStack(spacing: 5) {
            if isPlaying {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(status)
                .font(.system(size: 11.5, weight: isPlaying ? .semibold : .medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(
            isPlaying
                ? .white.opacity(0.95)
                : (isOnline ? .white.opacity(0.80) : .white.opacity(0.45))
        )
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(
                    isPlaying
                        ? Color.white.opacity(0.16)
                        : (isOnline ? Color.white.opacity(0.10) : Color.white.opacity(0.05))
                )
        )
        .frame(maxWidth: 176, alignment: .trailing)
    }
}

private struct AddConsoleCardView: View {
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(.white.opacity(isFocused ? 0.95 : 0.6))

            Text("Add Console")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(isFocused ? 0.95 : 0.65))
        }
        .frame(width: 280, height: 168)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(isFocused ? 0.42 : 0.25))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(isFocused ? 0.42 : 0.20),
                    style: StrokeStyle(lineWidth: 1.5, dash: isFocused ? [] : [7, 7])
                )
        )
        .scaleEffect(isFocused ? 1.04 : 1.0)
        .shadow(color: isFocused ? .black.opacity(0.4) : .clear, radius: 14, y: 6)
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isFocused)
    }
}
