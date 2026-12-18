import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    @Published var consoles: [StreamConsole] = [] {
        didSet { syncConfirmHoldRequirement() }
    }
    @Published var selectedIndex: Int = 0 {
        didSet { syncConfirmHoldRequirement() }
    }

    var selectedConsoleIsInGame: Bool {
        guard selectedIndex >= 0, selectedIndex < consoles.count else { return false }
        return consoles[selectedIndex].isInGame
    }

    private func syncConfirmHoldRequirement() {
        controllerManager.requiresHoldToConfirm = selectedConsoleIsInGame
    }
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
    @Published var showSettingsSheet = false
    @Published var isPSNSignedIn = false
    @Published var isXboxSignedIn = false
    @Published var isGFNSignedIn = false
    @Published var psnAccounts: [PSNAccount] = []
    @Published var xboxAccounts: [XboxAccount] = []
    @Published var gfnAccounts: [GFNAccount] = []
    @Published var selectedGFNAccountId: String? = nil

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
    private let consolesCacheURL = PlaybitsStorage.fileURL("consoles_cache.json")

    init() {
        syncAccountState()
        loadCachedConsoles()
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

    private func loadCachedConsoles() {
        guard let data = try? Data(contentsOf: consolesCacheURL),
              let cached = try? JSONDecoder().decode([StreamConsole].self, from: data),
              !cached.isEmpty else { return }
        // Clear liveStatus on cold boot so cards never show stale presence before live refresh
        consoles = cached.map {
            StreamConsole(
                id: $0.id,
                name: $0.name,
                model: $0.model,
                platform: $0.platform,
                powerState: $0.powerState,
                subtitle: $0.subtitle,
                accountId: $0.accountId,
                liveStatus: nil
            )
        }
    }

    private func saveCachedConsoles(_ items: [StreamConsole]) {
        if let data = try? PlaybitsStorage.prettyEncoder.encode(items) {
            try? data.write(to: consolesCacheURL, options: .atomic)
        }
    }

    func refreshConsoles(silent: Bool = false) async {
        if !silent && consoles.isEmpty {
            isLoadingConsoles = true
        }
        errorMessage = nil

        let activeSources = sources.enumerated().filter { $0.element.isAvailable }
        var resultsByOrder: [Int: [StreamConsole]] = [:]
        var firstError: String?

        await withTaskGroup(of: (Int, String, Result<[StreamConsole], Error>).self) { group in
            for (order, source) in activeSources {
                let platformName = source.platform.displayName
                group.addTask {
                    do {
                        let items = try await source.fetchConsoles()
                        return (order, platformName, .success(items))
                    } catch {
                        return (order, platformName, .failure(error))
                    }
                }
            }

            for await (order, platformName, result) in group {
                switch result {
                case .success(let items):
                    resultsByOrder[order] = items
                case .failure(let error):
                    if firstError == nil {
                        firstError = "\(platformName): \(error.localizedDescription)"
                    }
                }
            }
        }

        let discovered = resultsByOrder.keys.sorted().flatMap { resultsByOrder[$0] ?? [] }

        if !discovered.isEmpty || (!silent && firstError == nil) {
            if consoles != discovered {
                consoles = discovered
            }
            saveCachedConsoles(discovered)
        }
        let totalCards = consoles.count + 1 // +1 for the "Add Console" card
        if selectedIndex >= totalCards {
            selectedIndex = max(0, totalCards - 1)
        }
        if discovered.isEmpty, let firstError {
            errorMessage = firstError
        }
        syncAccountState()
        isLoadingConsoles = false
    }

    private func syncAccountState() {
        psnAccounts = playStationSource.psnAuth.accounts
        xboxAccounts = xboxSource.auth.accounts
        gfnAccounts = gfnSource.auth.accounts
        isPSNSignedIn = !psnAccounts.isEmpty
        isXboxSignedIn = !xboxAccounts.isEmpty
        isGFNSignedIn = !gfnAccounts.isEmpty
        if let selected = selectedGFNAccountId, !gfnAccounts.contains(where: { $0.accountId == selected }) {
            selectedGFNAccountId = gfnAccounts.first?.accountId
        } else if selectedGFNAccountId == nil {
            selectedGFNAccountId = gfnAccounts.first?.accountId
        }
    }

    func connect(to console: StreamConsole) {
        if console.platform == .geforceNow {
            selectedGFNAccountId = console.accountId ?? gfnAccounts.first?.accountId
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

    func launchGFNGame(_ game: GFNGame, accountId: String? = nil) {
        let resolvedAccountId = accountId ?? selectedGFNAccountId ?? gfnAccounts.first?.accountId ?? ""
        let session = gfnSource.createSession(forGame: game, accountId: resolvedAccountId)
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
        session.onTriggerEffects = { [weak self] command in
            self?.controllerManager.applyTriggerEffects(command)
        }
        session.onLEDColor = { [weak self] color in
            self?.controllerManager.setLEDColor(color)
        }
        session.onHapticAudio = { [weak self] frame in
            self?.controllerManager.playHapticAudio(frame)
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
        syncAccountState()
        await refreshConsoles()
    }

    func signOutXbox(accountId: String) async {
        xboxSource.auth.removeAccount(accountId: accountId)
        syncAccountState()
        await refreshConsoles()
    }

    func signOutAllXbox() async {
        xboxSource.auth.signOutAll()
        syncAccountState()
        await refreshConsoles()
    }

    func startGFNDeviceAuth() async throws -> GFNDeviceLoginChallenge {
        try await gfnSource.auth.requestDeviceAuthorization()
    }

    func pollGFNDeviceAuth(_ challenge: GFNDeviceLoginChallenge) async throws {
        let account = try await gfnSource.auth.pollForDeviceToken(challenge: challenge)
        selectedGFNAccountId = account.accountId
        syncAccountState()
        await refreshConsoles()
    }

    func signOutGFN(accountId: String) async {
        gfnSource.auth.removeAccount(accountId: accountId)
        syncAccountState()
        await refreshConsoles()
    }

    func signOutAllGFN() async {
        gfnSource.auth.signOutAll()
        syncAccountState()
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
        syncAccountState()
        await refreshConsoles()
    }

    func signOutPSN(accountId: String) async {
        playStationSource.psnAuth.removeAccount(accountId: accountId)
        syncAccountState()
        await refreshConsoles()
    }

    func signOutAllPSN() async {
        playStationSource.psnAuth.signOutAll()
        syncAccountState()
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

    func reconnectActiveSession() {
        if let session = activeSession, session.supportsInPlaceReconnect {
            connectionState = .connecting("Reconnecting…")
            session.reconnect()
        } else if let console = activeConsole {
            connect(to: console)
        }
    }

    func disconnect() {
        keyboardMouseManager.releaseMouseCapture()
        controllerManager.resetDualSenseEffects()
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
