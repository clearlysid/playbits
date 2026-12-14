import Foundation

/// Standalone Xbox Remote Play (xHome) source talking directly to Xbox Live APIs.
final class XboxStreamSource: StreamSource {
    let platform: ConsolePlatform = .xbox
    let auth = XboxAuthManager()
    let signaling: XboxSignalingClient

    var isAvailable: Bool { true }
    var statusText: String {
        auth.isSignedIn ? "Xbox Signed In (Direct)" : "Xbox Remote Play"
    }

    init() {
        self.signaling = XboxSignalingClient(auth: auth)
    }

    func fetchConsoles() async throws -> [StreamConsole] {
        guard auth.isSignedIn else { return [] }
        return try await signaling.fetchConsoles()
    }

    func createSession(for console: StreamConsole) -> StreamSession {
        XboxWebRTCSession(console: console, signaling: signaling)
    }
}
