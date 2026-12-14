import Foundation
import SwiftUI

enum PlatformFilter: Hashable, CaseIterable, Identifiable {
    case all
    case platform(ConsolePlatform)

    static var allCases: [PlatformFilter] {
        [.all] + ConsolePlatform.allCases.map { .platform($0) }
    }

    var id: String {
        switch self {
        case .all: return "all"
        case .platform(let p): return p.rawValue
        }
    }

    var title: String {
        switch self {
        case .all: return "All"
        case .platform(let p): return p.displayName
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var consoles: [StreamConsole] = []
    @Published var selectedFilter: PlatformFilter = .all
    @Published var selectedIndex: Int = 0
    @Published var isLoadingConsoles = false
    @Published var errorMessage: String? = nil

    @Published var activeConsole: StreamConsole? = nil
    @Published var connectionState: StreamConnectionState = .idle
    @Published var streamStats = StreamStats()
    @Published var filterSettings = MetalFilterSettings()
    @Published var showStreamHUD = false
    @Published var showAddConsoleSheet = false
    @Published var showPairPlayStationSheet = false
    @Published var showPSNLoginSheet = false
    @Published var isPSNSignedIn = false
    @Published var isXboxSignedIn = false

    let controllerManager = ControllerManager()

    // Extensible registry of console streaming backends (100% standalone, no local server)
    private let xboxSource = XboxStreamSource()
    private let playStationSource = PlayStationStreamSource()
    private var sources: [StreamSource] { [xboxSource, playStationSource] }
    private var activeSession: StreamSession?
    private weak var activeRenderer: MetalVideoRenderer?
    private var backgroundRefreshTask: Task<Void, Never>?

    init() {
        isPSNSignedIn = playStationSource.psnAuth.isSignedIn
        isXboxSignedIn = xboxSource.auth.isSignedIn
        controllerManager.onNavAction = { [weak self] action in
            self?.handleNavAction(action)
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

    var filteredConsoles: [StreamConsole] {
        switch selectedFilter {
        case .all:
            return consoles
        case .platform(let p):
            return consoles.filter { $0.platform == p }
        }
    }

    private static let demoConsoles: [StreamConsole] = []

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

        for demo in Self.demoConsoles where !discovered.contains(where: { $0.id == demo.id }) {
            discovered.append(demo)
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
        if console.id.hasPrefix("demo-") {
            errorMessage = "\(console.name) is a demo console."
            return
        }
        guard let source = sources.first(where: { $0.platform == console.platform }) else {
            errorMessage = "No backend registered for \(console.platform.displayName)"
            return
        }

        disconnect()
        activeConsole = console
        connectionState = .connecting("Starting \(console.name)…")
        streamStats = StreamStats()
        showStreamHUD = false

        let session = source.createSession(for: console)
        session.onStateChange = { [weak self] state in
            Task { @MainActor in
                self?.connectionState = state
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
        controllerManager.isStreaming = true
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

    func disconnect() {
        activeSession?.stop()
        activeSession = nil
        activeConsole = nil
        connectionState = .idle
        controllerManager.isStreaming = false
        showStreamHUD = false
    }

    func handleNavAction(_ action: ControllerNavAction) {
        let totalCards = consoles.count + 1 // Last card is "Add Console"
        switch action {
        case .left:
            selectedIndex = (selectedIndex - 1 + totalCards) % totalCards
        case .right:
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
