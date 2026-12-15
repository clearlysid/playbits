#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import SwiftUI

struct AddConsoleSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var selectedPlatform: ConsolePlatform = .xbox
    @State private var xboxPrompt: XboxDeviceCodePrompt?
    @State private var xboxError: String?
    @State private var isPollingXbox = false
    @State private var xboxAuthTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Add Console")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                ForEach(ConsolePlatform.allCases) { platform in
                    let isSelected = selectedPlatform == platform
                    Button {
                        selectedPlatform = platform
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: platform.symbolName)
                            Text(platform.displayName)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? platform.accentColor : Color.white.opacity(0.07))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            Group {
                switch selectedPlatform {
                case .playstation:
                    playStationSection
                case .xbox:
                    xboxSection
                case .geforceNow:
                    geforceNowSection
                case .pc:
                    pcSection
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(24)
        .frame(width: 540, height: 410)
        .onDisappear {
            xboxAuthTask?.cancel()
        }
    }

    private var geforceNowSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stream your PC game library from NVIDIA GeForce NOW over WebRTC with MetalFX & 2x Frame Generation.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if appState.isGFNSignedIn {
                        appState.showGFNGamePicker = true
                    } else {
                        appState.showGFNLoginSheet = true
                    }
                }
            } label: {
                HStack {
                    Image(systemName: "bolt.fill")
                        .foregroundStyle(ConsolePlatform.geforceNow.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.isGFNSignedIn ? "GeForce NOW Connected — Browse Games" : "Sign in with NVIDIA GeForce NOW")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Device-code OAuth sign-in, library browse, and WebRTC streaming")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.07)))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            HStack {
                if appState.isGFNSignedIn {
                    Button("Manage Account") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            appState.showGFNLoginSheet = true
                        }
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var playStationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect a PlayStation 5 or PlayStation 4 using libchiaki.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    appState.showPSNLoginSheet = true
                }
            } label: {
                HStack {
                    Image(systemName: "globe")
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.isPSNSignedIn ? "PSN Connected — Manage Account" : "Sign in with PlayStation Network")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Auto-discovers your PS5/PS4 and connects over the Internet (RUDP)")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.07)))
            }
            .buttonStyle(.plain)

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    appState.showPairPlayStationSheet = true
                }
            } label: {
                HStack {
                    Image(systemName: "wifi")
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pair by IP & 8-Digit PIN (or Manual Keys)")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Direct LAN or port-forwarded connection")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.07)))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var xboxSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if appState.isXboxSignedIn && xboxPrompt == nil {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Signed in to Xbox Live")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.06)))

                Text("Your Xbox consoles are synced automatically in the background.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                if let xboxError {
                    Text(xboxError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Spacer(minLength: 0)

                HStack {
                    Button("Sign Out", role: .destructive) {
                        Task { await appState.signOutXbox() }
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("Refresh Consoles") {
                        Task {
                            await appState.refreshConsoles()
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePlatform.xbox.accentColor)
                }
            } else if let prompt = xboxPrompt {
                Text("Enter this code on Microsoft's sign-in page:")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                HStack {
                    Text(prompt.userCode)
                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy & Open Link") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt.userCode, forType: .string)
                        #elseif os(iOS)
                        UIPasteboard.general.string = prompt.userCode
                        #endif
                        if let url = URL(string: prompt.verificationURI) {
                            openURL(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePlatform.xbox.accentColor)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.07)))

                if isPollingXbox {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for Microsoft sign-in…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }

                if let xboxError {
                    Text(xboxError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Spacer(minLength: 0)

                HStack {
                    Spacer()
                    Button("Cancel") {
                        xboxAuthTask?.cancel()
                        xboxPrompt = nil
                        isPollingXbox = false
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Text("Sign in with your Microsoft / Xbox account directly — no local server needed.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                if let xboxError {
                    Text(xboxError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Spacer(minLength: 0)

                HStack {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.bordered)

                    Spacer()

                    Button {
                        startXboxSignIn()
                    } label: {
                        Label("Sign in with Xbox", systemImage: "xbox.logo")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePlatform.xbox.accentColor)
                }
            }
        }
    }

    private func startXboxSignIn() {
        xboxError = nil
        xboxAuthTask?.cancel()
        xboxAuthTask = Task {
            do {
                let prompt = try await appState.startXboxDeviceCodeAuth()
                await MainActor.run {
                    self.xboxPrompt = prompt
                    self.isPollingXbox = true
                }
                try await appState.pollXboxDeviceCodeAuth(prompt)
                await MainActor.run {
                    self.isPollingXbox = false
                    self.xboxPrompt = nil
                    dismiss()
                }
            } catch is CancellationError {
                // Dismissed
            } catch {
                await MainActor.run {
                    self.isPollingXbox = false
                    self.xboxError = error.localizedDescription
                }
            }
        }
    }

    private var pcSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PC / Moonlight (Sunshine / Apollo) backend is planned next and will plug directly into Playbits' MetalFX renderer.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
    }
}
