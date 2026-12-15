import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    @Published var consoles: [StreamConsole] = []
    @Published var selectedIndex: Int = 0
    @Published var isLoadingConsoles = false
    @Published var errorMessage: String? = nil

    @Published var activeConsole: StreamConsole? = nil
    @Published var connectionState: StreamConnectionState = .idle
    @Published var hasEnteredStream = false
    @Published var bootupSteps: [String] = []
    @Published var streamStats = StreamStats()
    @Published var filterSettings = MetalFilterSettings()
    @Published var showStreamHUD = false
    @Published var showDebugOverlay = true
    @Published var showAddConsoleSheet = false
    @Published var showPairPlayStationSheet = false
    @Published var showPSNLoginSheet = false
    @Published var showGFNLoginSheet = false
    @Published var showGFNGamePicker = false
    @Published var isPSNSignedIn = false
    @Published var isXboxSignedIn = false
    @Published var isGFNSignedIn = false

    let controllerManager = ControllerManager()
    let keyboardMouseManager = KeyboardMouseInputManager()

    // Extensible registry of console streaming backends (100% standalone, no local server)
    private let xboxSource = XboxStreamSource()
    private let playStationSource = PlayStationStreamSource()
    private let gfnSource = GFNStreamSource()
    private var sources: [StreamSource] { [xboxSource, playStationSource, gfnSource] }
    private var activeSession: StreamSession?
    private weak var activeRenderer: MetalVideoRenderer?
    private var backgroundRefreshTask: Task<Void, Never>?

    init() {
        isPSNSignedIn = playStationSource.psnAuth.isSignedIn
        isXboxSignedIn = xboxSource.auth.isSignedIn
        isGFNSignedIn = gfnSource.auth.isSignedIn
        controllerManager.keyboardMouse = keyboardMouseManager
        keyboardMouseManager.onEscapePressed = { [weak self] in
            Task { @MainActor in
                guard let self, self.activeConsole != nil else { return }
                if self.hasEnteredStream {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        self.showStreamHUD.toggle()
                    }
                } else {
                    withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                        self.disconnect()
                    }
                }
            }
        }
        controllerManager.onNavAction = { [weak self] action in
            self?.handleNavAction(action)
        }
        controllerManager.onCancelHoldCompleted = { [weak self] in
            guard let self, self.activeConsole != nil, !self.hasEnteredStream else { return }
            withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                self.disconnect()
            }
        }
        controllerManager.onGamepadState = { [weak self] state in
            self?.activeSession?.updateGamepadState(state)
        }
        startBackgroundRefresh()
    }

    private func startBackgroundRefresh() {
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                if self.activeConsole == nil {
                    await self.refreshConsoles(silent: true)
                }
            }
        }
    }

    func refreshConsoles(silent: Bool = false) async {
        if !silent {
            isLoadingConsoles = true
        }
        errorMessage = nil
        var discovered: [StreamConsole] = []
        var firstError: String?

        for source in sources where source.isAvailable {
            do {
                let items = try await source.fetchConsoles()
                discovered.append(contentsOf: items)
            } catch {
                if firstError == nil {
                    firstError = "\(source.platform.displayName): \(error.localizedDescription)"
                }
            }
        }

        if !discovered.isEmpty || !silent {
            consoles = discovered
        }
        let totalCards = consoles.count + 1 // +1 for the "Add Console" card
        if selectedIndex >= totalCards {
            selectedIndex = max(0, totalCards - 1)
        }
        if discovered.isEmpty, let firstError {
            errorMessage = firstError
        }
        isLoadingConsoles = false
    }

    func connect(to console: StreamConsole) {
        if console.platform == .geforceNow {
            showGFNGamePicker = true
            return
        }

        guard let source = sources.first(where: { $0.platform == console.platform }) else {
            errorMessage = "No backend registered for \(console.platform.displayName)"
            return
        }

        let session = source.createSession(for: console)
        startSession(session, for: console)
    }

    func launchGFNGame(_ game: GFNGame) {
        let session = gfnSource.createSession(forGame: game)
        startSession(session, for: session.console)
    }

    private func startSession(_ session: StreamSession, for console: StreamConsole) {
        disconnect()
        let initialStep = "Starting \(console.name)…"
        withAnimation(.spring(response: 0.52, dampingFraction: 0.86)) {
            activeConsole = console
            hasEnteredStream = false
            connectionState = .connecting(initialStep)
            bootupSteps = [initialStep]
        }
        streamStats = StreamStats()
        showStreamHUD = false
        session.onStateChange = { [weak self] state in
            Task { @MainActor in
                guard let self, self.activeSession === session else { return }
                self.connectionState = state
                switch state {
                case .connecting(let step):
                    if self.bootupSteps.last != step {
                        withAnimation(.easeOut(duration: 0.28)) {
                            self.bootupSteps.append(step)
                        }
                    }
                case .needsLoginPIN:
                    self.controllerManager.isStreaming = false
                    self.controllerManager.isConnecting = !self.hasEnteredStream
                case .connected:
                    self.controllerManager.isConnecting = false
                    self.controllerManager.isStreaming = true
                    withAnimation(.easeInOut(duration: 0.45)) {
                        self.hasEnteredStream = true
                    }
                case .failed:
                    self.controllerManager.isStreaming = false
                    self.controllerManager.isConnecting = !self.hasEnteredStream
                case .idle:
                    if self.activeConsole != nil {
                        withAnimation(.spring(response: 0.48, dampingFraction: 0.86)) {
                            self.disconnect()
                        }
                    } else {
                        self.controllerManager.isStreaming = false
                        self.controllerManager.isConnecting = false
                    }
                }
            }
        }
        session.onStatsUpdate = { [weak self] stats in
            Task { @MainActor in
                self?.streamStats = stats
            }
        }
        session.onVideoFrame = { [weak self] pixelBuffer in
            self?.activeRenderer?.enqueue(pixelBuffer: pixelBuffer)
        }
        session.onRumble = { [weak self] rumble in
            self?.controllerManager.playRumble(rumble)
        }

        activeSession = session
        controllerManager.isStreaming = false
        controllerManager.isConnecting = true
        session.start()
    }

    func attachRenderer(_ renderer: MetalVideoRenderer) {
        activeRenderer = renderer
        renderer.settings = filterSettings
    }

    func startXboxDeviceCodeAuth() async throws -> XboxDeviceCodePrompt {
        try await xboxSource.auth.startDeviceCodeAuth()
    }

    func pollXboxDeviceCodeAuth(_ prompt: XboxDeviceCodePrompt) async throws {
        _ = try await xboxSource.auth.pollDeviceCodeAuth(prompt)
        isXboxSignedIn = true
        await refreshConsoles()
    }

    func signOutXbox() async {
        xboxSource.auth.signOut()
        isXboxSignedIn = false
        await refreshConsoles()
    }

    func startGFNDeviceAuth() async throws -> GFNDeviceLoginChallenge {
        try await gfnSource.auth.requestDeviceAuthorization()
    }

    func pollGFNDeviceAuth(_ challenge: GFNDeviceLoginChallenge) async throws {
        _ = try await gfnSource.auth.pollForDeviceToken(challenge: challenge)
        isGFNSignedIn = true
        await refreshConsoles()
    }

    func signOutGFN() async {
        gfnSource.auth.signOut()
        isGFNSignedIn = false
        await refreshConsoles()
    }

    func generatePSNClientDuid() -> String {
        playStationSource.psnAuth.generateClientDuid()
    }

    func makePSNAuthorizeURL(clientDuid: String) -> URL {
        playStationSource.psnAuth.makeAuthorizeURL(clientDuid: clientDuid)
    }

    func completePSNLogin(redirectURL: String, clientDuid: String) async throws {
        _ = try await playStationSource.psnAuth.exchangeRedirectURL(redirectURL, clientDuid: clientDuid)
        isPSNSignedIn = true
        await refreshConsoles()
    }

    func signOutPSN() async {
        playStationSource.psnAuth.signOut()
        isPSNSignedIn = false
        await refreshConsoles()
    }

    func pairPlayStation(name: String, host: String, isPS5: Bool, psnAccountIdBase64: String, pin: String) async throws {
        _ = try await playStationSource.pairConsole(
            name: name,
            host: host,
            isPS5: isPS5,
            psnAccountIdBase64: psnAccountIdBase64,
            pinString: pin
        )
        await refreshConsoles()
    }

    func saveManualPlayStation(_ console: RegisteredPlayStationConsole) async {
        playStationSource.saveManualConsole(console)
        await refreshConsoles()
    }

    func submitLoginPIN(_ pin: String) {
        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeSession?.submitLoginPIN(trimmed)
    }

    func disconnect() {
        keyboardMouseManager.releaseMouseCapture()
        activeSession?.stop()
        activeSession = nil
        activeConsole = nil
        hasEnteredStream = false
        bootupSteps = []
        connectionState = .idle
        controllerManager.isStreaming = false
        controllerManager.isConnecting = false
        showStreamHUD = false
    }

    func handleNavAction(_ action: ControllerNavAction) {
        let totalCards = consoles.count + 1 // Last card is "Add Console"
        switch action {
        case .left:
            guard activeConsole == nil else { return }
            selectedIndex = (selectedIndex - 1 + totalCards) % totalCards
        case .right:
            guard activeConsole == nil else { return }
            selectedIndex = (selectedIndex + 1) % totalCards
        case .confirm:
            guard activeConsole == nil else { return }
            if consoles.indices.contains(selectedIndex) {
                connect(to: consoles[selectedIndex])
            } else if selectedIndex == consoles.count {
                showAddConsoleSheet = true
            }
        case .back:
            if showStreamHUD {
                showStreamHUD = false
            } else if showAddConsoleSheet {
                showAddConsoleSheet = false
            }
        case .refresh:
            if activeConsole == nil {
                Task { await refreshConsoles() }
            }
        case .prevTab, .nextTab:
            break
        case .toggleHUD:
            if activeConsole != nil {
                showStreamHUD.toggle()
            }
        }
    }
}
