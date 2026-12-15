import SwiftUI

struct GFNGamePickerSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var games: [GFNGame] = []
    @State private var searchText = ""
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var searchTask: Task<Void, Never>?

    private let columns = [
        GridItem(.adaptive(minimum: 180, maximum: 220), spacing: 14)
    ]

    private var activeAccountId: String? {
        appState.selectedGFNAccountId ?? appState.gfnAccounts.first?.accountId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(ConsolePlatform.geforceNow.accentColor)
                Text("GeForce NOW")
                    .font(.system(size: 20, weight: .bold))

                if appState.gfnAccounts.count > 1 {
                    Picker("Account", selection: Binding(
                        get: { activeAccountId ?? "" },
                        set: { newId in
                            appState.selectedGFNAccountId = newId
                            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                loadLibrary()
                            } else {
                                performSearch(searchText)
                            }
                        }
                    )) {
                        ForEach(appState.gfnAccounts) { account in
                            Text(account.displayName).tag(account.accountId)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                } else if let account = appState.gfnAccounts.first {
                    Text("· \(account.displayName)")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()
                Button("Accounts") {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        appState.showGFNLoginSheet = true
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search GeForce NOW games…", text: $searchText)
                    .textFieldStyle(.plain)
                    .onSubmit {
                        performSearch(searchText)
                    }
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        loadLibrary()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.08)))
            .onChange(of: searchText) { _, newValue in
                searchTask?.cancel()
                searchTask = Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled else { return }
                    if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        loadLibrary()
                    } else {
                        performSearch(newValue)
                    }
                }
            }

            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(searchText.isEmpty ? "Loading your GeForce NOW library…" : "Searching GeForce NOW…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        loadLibrary()
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if games.isEmpty {
                VStack(spacing: 8) {
                    Text("No games found")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Try searching for a title in the GeForce NOW catalog.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(games) { game in
                            gameCard(game)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(22)
        .frame(minWidth: 640, minHeight: 480)
        .task {
            loadLibrary()
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    private func gameCard(_ game: GFNGame) -> some View {
        Button {
            let accountId = activeAccountId
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                appState.launchGFNGame(game, accountId: accountId)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(0.08))
                    if let imageURL = game.imageURL {
                        AsyncImage(url: imageURL) { phase in
                            switch phase {
                            case .success(let image):
                                image
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            default:
                                Image(systemName: "gamecontroller.fill")
                                    .font(.system(size: 24))
                                    .foregroundStyle(.white.opacity(0.3))
                            }
                        }
                    } else {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
                .frame(height: 106)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(game.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(game.storeLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(0.1), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func loadLibrary() {
        guard let accountId = activeAccountId else {
            isLoading = false
            errorMessage = GFNAuthError.notSignedIn.localizedDescription
            return
        }
        isLoading = true
        errorMessage = nil
        Task {
            do {
                let jwt = try await GFNAuthManager.shared.validGfnJwt(forAccountId: accountId)
                let list = try await GFNClient.shared.fetchLibraryGames(token: jwt)
                await MainActor.run {
                    self.games = list
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }

    private func performSearch(_ query: String) {
        guard let accountId = activeAccountId else {
            isLoading = false
            errorMessage = GFNAuthError.notSignedIn.localizedDescription
            return
        }
        isLoading = true
        errorMessage = nil
        Task {
            do {
                let jwt = try await GFNAuthManager.shared.validGfnJwt(forAccountId: accountId)
                let list = try await GFNClient.shared.searchGames(query: query, token: jwt)
                await MainActor.run {
                    self.games = list
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }
}
