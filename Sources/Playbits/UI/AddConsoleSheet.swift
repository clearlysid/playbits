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

    private let availablePlatforms: [ConsolePlatform] = [.xbox, .playstation, .geforceNow]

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
                ForEach(availablePlatforms) { platform in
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
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(24)
        .frame(width: 540, height: 460)
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            if let idx = availablePlatforms.firstIndex(of: selectedPlatform), idx > 0 {
                selectedPlatform = availablePlatforms[idx - 1]
            }
            return .handled
        }
        .onKeyPress(.rightArrow) {
            if let idx = availablePlatforms.firstIndex(of: selectedPlatform), idx + 1 < availablePlatforms.count {
                selectedPlatform = availablePlatforms[idx + 1]
            }
            return .handled
        }
        .onDisappear {
            xboxAuthTask?.cancel()
        }
    }

    private var geforceNowSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stream PC game libraries from one or more NVIDIA GeForce NOW accounts over WebRTC with MetalFX & 2x Frame Generation.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            if !appState.gfnAccounts.isEmpty {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(appState.gfnAccounts) { account in
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(account.displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(1)
                                    if let email = account.email, !email.isEmpty, email != account.displayName {
                                        Text(email)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Button("Games") {
                                    appState.selectedGFNAccountId = account.accountId
                                    dismiss()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        appState.showGFNGamePicker = true
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("Sign Out", role: .destructive) {
                                    Task { await appState.signOutGFN(accountId: account.accountId) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.06)))
                        }
                    }
                }
                .frame(maxHeight: 170)
            }

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    appState.showGFNLoginSheet = true
                }
            } label: {
                HStack {
                    Image(systemName: appState.gfnAccounts.isEmpty ? "bolt.fill" : "person.badge.plus")
                        .foregroundStyle(ConsolePlatform.geforceNow.accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.gfnAccounts.isEmpty ? "Sign in with NVIDIA GeForce NOW" : "Add Another NVIDIA Account")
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
                if !appState.gfnAccounts.isEmpty {
                    Button("Browse Games") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            appState.showGFNGamePicker = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePlatform.geforceNow.accentColor)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var playStationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect PlayStation 5 or PlayStation 4 consoles across one or more PSN accounts.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            if !appState.psnAccounts.isEmpty {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(appState.psnAccounts) { account in
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(account.displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(1)
                                    if account.displayName != account.psnAccountIdBase64 {
                                        Text(account.psnAccountIdBase64)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    Task { await appState.signOutPSN(accountId: account.psnAccountIdBase64) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.06)))
                        }
                    }
                }
                .frame(maxHeight: 150)
            }

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    appState.showPSNLoginSheet = true
                }
            } label: {
                HStack {
                    Image(systemName: appState.psnAccounts.isEmpty ? "globe" : "person.badge.plus")
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.psnAccounts.isEmpty ? "Sign in with PlayStation Network" : "Add Another PSN Account")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Auto-discovers PS5/PS4 consoles and connects over the Internet (RUDP)")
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
                if !appState.psnAccounts.isEmpty {
                    Button("Refresh Consoles") {
                        Task {
                            await appState.refreshConsoles()
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePlatform.playstation.accentColor)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var xboxSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let prompt = xboxPrompt {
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
            } else if !appState.xboxAccounts.isEmpty {
                Text("Signed-in Xbox Live accounts sync their consoles automatically.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(appState.xboxAccounts) { account in
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(account.displayName)
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(1)
                                    if let xuid = account.xuid, !xuid.isEmpty, account.displayName != xuid {
                                        Text("XUID: \(xuid)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Button("Sign Out", role: .destructive) {
                                    Task { await appState.signOutXbox(accountId: account.accountId) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.06)))
                        }
                    }
                }
                .frame(maxHeight: 190)

                if let xboxError {
                    Text(xboxError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Spacer(minLength: 0)

                HStack {
                    Button {
                        startXboxSignIn()
                    } label: {
                        Label("Add Another Account", systemImage: "person.badge.plus")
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
            } else {
                Text("Sign in with one or more Microsoft / Xbox accounts directly — no local server needed.")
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

}
