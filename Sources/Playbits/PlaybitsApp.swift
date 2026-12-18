#if os(macOS)
import AppKit
import Combine
import Sparkle
#elseif os(iOS)
import AVFoundation
import UIKit
#endif
import SwiftUI

#if os(macOS)
private final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }
}

private struct CheckForUpdatesView: View {
    @ObservedObject private var checkForUpdatesViewModel: CheckForUpdatesViewModel
    private let updater: SPUUpdater

    init(updater: SPUUpdater) {
        self.updater = updater
        self.checkForUpdatesViewModel = CheckForUpdatesViewModel(updater: updater)
    }

    var body: some View {
        Button("Check for Updates…", action: updater.checkForUpdates)
            .disabled(!checkForUpdatesViewModel.canCheckForUpdates)
    }
}
#endif

@main
struct PlaybitsApp: App {
    #if os(macOS)
    private let updaterController: SPUStandardUpdaterController
    #endif

    init() {
        #if os(macOS)
        let hasSparkleKey = !(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "").isEmpty
        updaterController = SPUStandardUpdaterController(
            startingUpdater: Bundle.main.bundleURL.pathExtension == "app" && hasSparkleKey,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        #elseif os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? audioSession.setActive(true)
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        WindowGroup("Playbits") {
            PlaybitsWindowView()
                .frame(minWidth: 960, minHeight: 600)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView(updater: updaterController.updater)
            }
            CommandGroup(after: .appSettings) {
                Button("Open Credentials & Data Folder…") {
                    PlaybitsStorage.openDataFolderInFinder()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
        #else
        WindowGroup("Playbits") {
            PlaybitsWindowView()
                .preferredColorScheme(.dark)
        }
        #endif
    }
}

private struct PlaybitsWindowView: View {
    @StateObject private var appState = AppState()
    #if os(macOS)
    @Environment(\.controlActiveState) private var controlActiveState
    #endif

    var body: some View {
        ZStack {
            if appState.activeConsole != nil {
                ActiveStreamView(appState: appState)
            }

            if !appState.hasEnteredStream {
                ConsolePickerView(
                    appState: appState,
                    controllerManager: appState.controllerManager
                )
                .transition(.opacity)
                .zIndex(1)
            }
        }
        .animation(.easeInOut(duration: 0.45), value: appState.hasEnteredStream)
        #if os(macOS)
        .background(WindowTitlebarConfigurator())
        .navigationTitle(appState.activeConsole?.name ?? "Playbits")
        .onAppear {
            appState.controllerManager.isWindowFocused = (controlActiveState == .key)
        }
        .onChange(of: controlActiveState) { _, newState in
            appState.controllerManager.isWindowFocused = (newState == .key)
        }
        .onDisappear {
            appState.disconnect()
        }
        #else
        .statusBarHidden(appState.hasEnteredStream)
        .persistentSystemOverlays(appState.hasEnteredStream ? .hidden : .automatic)
        #endif
    }
}

#if os(macOS)
/// Configures the macOS window with a transparent unified compact toolbar when windowed so
/// traffic lights sit with the standard modern macOS corner inset (matching native apps like Rex),
/// and detaches the toolbar in native fullscreen so no grey toolbar strip appears at the top.
private struct WindowTitlebarConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        TitlebarConfigNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            Self.configure(window)
        }
    }

    private final class TitlebarConfigNSView: NSView {
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clearObservers()
            guard let window else { return }
            WindowTitlebarConfigurator.configure(window)

            let nc = NotificationCenter.default
            observers.append(
                nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak window] _ in
                    window?.toolbar = nil
                }
            )
            observers.append(
                nc.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak window] _ in
                    guard let window else { return }
                    WindowTitlebarConfigurator.attachUnifiedToolbar(to: window)
                }
            )
        }

        private func clearObservers() {
            let nc = NotificationCenter.default
            for observer in observers {
                nc.removeObserver(observer)
            }
            observers.removeAll()
        }

        deinit {
            clearObservers()
        }
    }

    static func configure(_ window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        if window.styleMask.contains(.fullScreen) {
            window.toolbar = nil
        } else {
            attachUnifiedToolbar(to: window)
        }
    }

    static func attachUnifiedToolbar(to window: NSWindow) {
        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: "PlaybitsUnifiedToolbar")
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
        } else {
            window.toolbar?.showsBaselineSeparator = false
        }
        window.toolbarStyle = .unifiedCompact
    }
}
#endif
