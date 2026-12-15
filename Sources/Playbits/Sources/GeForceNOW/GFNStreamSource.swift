import Foundation

/// StreamSource for NVIDIA GeForce NOW cloud streaming.
/// Surfaces a "GeForce NOW" card on the home screen when signed in; selecting it opens the
/// GFN game library picker, and picking a game creates a `GFNWebRTCSession`.
final class GFNStreamSource: StreamSource {
    let platform: ConsolePlatform = .geforceNow
    let auth = GFNAuthManager.shared

    static let hubConsoleId = "gfn-hub"

    var isAvailable: Bool {
        auth.isSignedIn
    }

    var statusText: String {
        if let user = auth.currentUserName {
            return "Signed in as \(user)"
        }
        return auth.isSignedIn ? "Signed in" : "Not signed in"
    }

    func fetchConsoles() async throws -> [StreamConsole] {
        guard auth.isSignedIn else { return [] }
        let userLabel = auth.currentUserName ?? "NVIDIA Cloud"
        return [
            StreamConsole(
                id: Self.hubConsoleId,
                name: auth.cardDisplayName,
                model: "Cloud Gaming",
                platform: .geforceNow,
                powerState: "Ready",
                subtitle: userLabel
            )
        ]
    }

    func createSession(for console: StreamConsole) -> StreamSession {
        fatalError("Use createSession(forGame:) to launch a GeForce NOW title.")
    }

    func createSession(forGame game: GFNGame) -> StreamSession {
        let console = StreamConsole(
            id: "gfn-\(game.id)",
            name: game.title,
            model: "GeForce NOW · \(game.storeLabel)",
            platform: .geforceNow,
            powerState: "Ready",
            subtitle: game.storeLabel
        )
        return GFNWebRTCSession(console: console, game: game)
    }
}
