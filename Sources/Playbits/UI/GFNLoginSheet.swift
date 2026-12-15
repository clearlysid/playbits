#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import SwiftUI

struct GFNLoginSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var challenge: GFNDeviceLoginChallenge?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var authTask: Task<Void, Never>?
    @State private var cardNames: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "bolt.fill")
                    .foregroundStyle(ConsolePlatform.geforceNow.accentColor)
                Text("Sign in to GeForce NOW")
                    .font(.system(size: 19, weight: .bold))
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

            if let challenge {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Open NVIDIA's sign-in page in your browser and confirm this code:")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)

                    HStack {
                        Text(challenge.userCode)
                            .font(.system(size: 28, weight: .bold, design: .monospaced))
                            .tracking(4)
                        Spacer()
                        Button("Copy Code") {
                            copyToClipboard(challenge.userCode)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.08)))

                    HStack(spacing: 10) {
                        Button("Open NVIDIA Login") {
                            if let url = URL(string: challenge.verificationUriComplete) ?? URL(string: challenge.verificationUri) {
                                openURL(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ConsolePlatform.geforceNow.accentColor)

                        ProgressView()
                            .controlSize(.small)
                        Text("Waiting for sign-in…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)

                        Spacer()

                        Button("Cancel") {
                            authTask?.cancel()
                            self.challenge = nil
                            isLoading = false
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else if !appState.gfnAccounts.isEmpty {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(appState.gfnAccounts) { account in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 10) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(account.displayName)
                                            .font(.system(size: 14, weight: .semibold))
                                            .lineLimit(1)
                                        if let email = account.email, !email.isEmpty, email != account.displayName {
                                            Text(email)
                                                .font(.system(size: 12))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Button("Sign Out", role: .destructive) {
                                        Task {
                                            await appState.signOutGFN(accountId: account.accountId)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                HStack(spacing: 8) {
                                    TextField(
                                        "Card name (e.g. \(account.cardDisplayName))",
                                        text: Binding(
                                            get: { cardNames[account.accountId] ?? account.cardDisplayName },
                                            set: { cardNames[account.accountId] = $0 }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    Button("Save") {
                                        let value = cardNames[account.accountId] ?? account.cardDisplayName
                                        GFNAuthManager.shared.setCustomName(value, forAccountId: account.accountId)
                                        Task { await appState.refreshConsoles() }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.07)))
                        }
                    }
                }
                .frame(maxHeight: 160)

                HStack {
                    Button {
                        startDeviceLogin()
                    } label: {
                        HStack(spacing: 6) {
                            if isLoading {
                                ProgressView().controlSize(.small)
                            }
                            Label(isLoading ? "Starting Login…" : "Add Another Account", systemImage: "person.badge.plus")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isLoading)

                    Spacer()

                    Button("Browse Games") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            appState.showGFNGamePicker = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePlatform.geforceNow.accentColor)
                }
            } else {
                Text("Sign in with your NVIDIA account to stream your GeForce NOW library natively with MetalFX and 2x Frame Generation.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)

                Button {
                    startDeviceLogin()
                } label: {
                    HStack {
                        if isLoading {
                            ProgressView().controlSize(.small)
                        }
                        Text(isLoading ? "Starting NVIDIA Login…" : "Sign in with NVIDIA")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePlatform.geforceNow.accentColor)
                .disabled(isLoading)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(width: 480, height: 340)
        .onDisappear {
            authTask?.cancel()
        }
    }

    private func startDeviceLogin() {
        authTask?.cancel()
        errorMessage = nil
        isLoading = true
        authTask = Task {
            do {
                let ch = try await appState.startGFNDeviceAuth()
                await MainActor.run {
                    self.challenge = ch
                    self.isLoading = false
                    if let url = URL(string: ch.verificationUriComplete) ?? URL(string: ch.verificationUri) {
                        openURL(url)
                    }
                }
                try await appState.pollGFNDeviceAuth(ch)
                await MainActor.run {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        appState.showGFNGamePicker = true
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    self.isLoading = false
                    self.challenge = nil
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }
}
