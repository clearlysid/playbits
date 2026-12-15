import Foundation

/// StreamSource for NVIDIA GeForce NOW cloud streaming.
/// Surfaces one "GeForce NOW" card per signed-in NVIDIA account on the home screen;
/// selecting a card opens the GFN game library picker scoped to that account, and picking a game
/// creates a `GFNWebRTCSession` authenticated with that account.
final class GFNStreamSource: StreamSource {
    let platform: ConsolePlatform = .geforceNow
    let auth = GFNAuthManager.shared

    var isAvailable: Bool {
        auth.isSignedIn
    }

    var statusText: String {
        let accounts = auth.accounts
        if accounts.count > 1 {
            return "Signed in (\(accounts.count) accounts)"
        } else if let first = accounts.first {
            return "Signed in as \(first.displayName)"
        }
        return "Not signed in"
    }

    func fetchConsoles() async throws -> [StreamConsole] {
        let accounts = auth.accounts
        guard !accounts.isEmpty else { return [] }
        return accounts.map { account in
            StreamConsole(
                id: "gfn-hub:\(account.accountId)",
                name: account.cardDisplayName,
                model: "Cloud Gaming",
                platform: .geforceNow,
                powerState: "Ready",
                subtitle: account.displayName,
                accountId: account.accountId
            )
        }
    }

    func createSession(for console: StreamConsole) -> StreamSession {
        fatalError("Use createSession(forGame:accountId:) to launch a GeForce NOW title.")
    }

    func createSession(forGame game: GFNGame, accountId: String) -> StreamSession {
        let ownerLabel = auth.account(forAccountId: accountId)?.displayName
        let subtitle = ownerLabel.map { "\(game.storeLabel) · \($0)" } ?? game.storeLabel
        let console = StreamConsole(
            id: "gfn-\(accountId)-\(game.id)",
            name: game.title,
            model: "GeForce NOW · \(game.storeLabel)",
            platform: .geforceNow,
            powerState: "Ready",
            subtitle: subtitle,
            accountId: accountId
        )
        return GFNWebRTCSession(console: console, game: game, accountId: accountId)
    }
}
