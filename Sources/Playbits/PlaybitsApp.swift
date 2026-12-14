#if os(macOS)
import AppKit
#elseif os(iOS)
import AVFoundation
import UIKit
#endif
import SwiftUI

@main
struct PlaybitsApp: App {
    @StateObject private var appState = AppState()

    init() {
        #if os(macOS)
        NSApplication.shared.setActivationPolicy(.regular)
        if let iconURL = PlaybitsResources.bundle.url(forResource: "AppIcon", withExtension: "png"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = iconImage
        }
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
            rootContent
                .frame(minWidth: 960, minHeight: 600)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appSettings) {
                Button("Open Credentials & Data Folder…") {
                    PlaybitsStorage.openDataFolderInFinder()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
        #else
        WindowGroup("Playbits") {
            rootContent
                .preferredColorScheme(.dark)
                .statusBarHidden(appState.activeConsole != nil)
                .persistentSystemOverlays(appState.activeConsole != nil ? .hidden : .automatic)
        }
        #endif
    }

    @ViewBuilder
    private var rootContent: some View {
        if appState.activeConsole != nil {
            ActiveStreamView(appState: appState)
        } else {
            ConsolePickerView(
                appState: appState,
                controllerManager: appState.controllerManager
            )
        }
    }
}
