import CryptoKit
import Foundation

struct GFNAuthTokens: Codable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var idToken: String?
    var clientToken: String?
    var expiresAt: TimeInterval
    var authClientId: String
    var userId: String?
    var displayName: String?
    var email: String?
    var customName: String?

    var isExpired: Bool {
        Date().timeIntervalSince1970 >= (expiresAt - 600)
    }
}

struct GFNDeviceLoginChallenge: Sendable {
    let deviceCode: String
    let userCode: String
    let verificationUri: String
    let verificationUriComplete: String
    let expiresAt: TimeInterval
    let intervalSeconds: Int
}

enum GFNAuthError: LocalizedError {
    case notSignedIn
    case deviceAuthFailed(String)
    case tokenExchangeFailed(String)
    case authorizationExpired
    case accessDenied

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Not signed in to NVIDIA GeForce NOW."
        case .deviceAuthFailed(let msg): return "NVIDIA login init failed: \(msg)"
        case .tokenExchangeFailed(let msg): return "NVIDIA token exchange failed: \(msg)"
        case .authorizationExpired: return "Login code expired. Please try again."
        case .accessDenied: return "NVIDIA login was denied."
        }
    }
}

/// Handles NVIDIA GeForce NOW OAuth device-code login, token refresh, and persistence (`gfn_auth.json`).
final class GFNAuthManager {
    static let shared = GFNAuthManager()

    static let tokenEndpoint = URL(string: "https://login.nvidia.com/token")!
    static let deviceAuthorizeEndpoint = URL(string: "https://login.nvidia.com/device/authorize")!
    static let userInfoEndpoint = URL(string: "https://login.nvidia.com/userinfo")!

    static let steamDeckClientId = "q61ddeJrVt7O90Nl-P-N7I36yctih4Ml6FyXLrb6j-U"
    static let defaultIdpId = "PDiAhv2kJTFeQ7WOPqiQ2tRZ7lGhR2X11dXvM4TZSxg"
    static let scopes = "openid consent email tk_client age"
    static let steamDeckUserAgent =
        "Mozilla/5.0 (X11; Linux x86_64; Steam Deck) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"
    static let playOrigin = "https://play.geforcenow.com"
    static let playReferer = "https://play.geforcenow.com/"

    private let lock = NSLock()
    private var cachedTokens: GFNAuthTokens?

    var storageURL: URL {
        PlaybitsStorage.fileURL("gfn_auth.json")
    }

    var isSignedIn: Bool {
        loadTokens() != nil
    }

    var currentUserName: String? {
        loadTokens()?.displayName ?? loadTokens()?.email
    }

    var cardDisplayName: String {
        if let custom = loadTokens()?.customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let user = loadTokens()?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
            let first = user.split(separator: " ").first.map(String.init) ?? user
            return "\(first)'s GeForce NOW"
        }
        return "GeForce NOW"
    }

    func setCustomName(_ name: String) {
        guard var tokens = loadTokens() else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        tokens.customName = trimmed.isEmpty ? nil : trimmed
        saveTokens(tokens)
    }

    static var stableDeviceId: String {
        let seed = "\(ProcessInfo.processInfo.hostName):playbits-gfn-device"
        let digest = SHA256.hash(data: Data(seed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func loadTokens() -> GFNAuthTokens? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedTokens { return cachedTokens }
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode(GFNAuthTokens.self, from: data) else {
            return nil
        }
        cachedTokens = decoded
        return decoded
    }

    func saveTokens(_ tokens: GFNAuthTokens) {
        lock.lock()
        cachedTokens = tokens
        lock.unlock()
        if let data = try? PlaybitsStorage.prettyEncoder.encode(tokens) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    func signOut() {
        lock.lock()
        cachedTokens = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: storageURL)
    }

    /// Starts the NVIDIA device-code OAuth flow (works identically on macOS and iPadOS).
    func requestDeviceAuthorization() async throws -> GFNDeviceLoginChallenge {
        let deviceId = Self.stableDeviceId
        var req = URLRequest(url: Self.deviceAuthorizeEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue(Self.playOrigin, forHTTPHeaderField: "Origin")
        req.setValue(Self.playReferer, forHTTPHeaderField: "Referer")
        req.setValue(Self.steamDeckUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(deviceId, forHTTPHeaderField: "x-device-id")
        req.setValue(Self.steamDeckClientId, forHTTPHeaderField: "nv-client-id")
        req.setValue("WEBRTC", forHTTPHeaderField: "nv-client-streamer")
        req.setValue("BROWSER", forHTTPHeaderField: "nv-client-type")
        req.setValue("browser", forHTTPHeaderField: "nv-client-platform-name")
        req.setValue("CHROME", forHTTPHeaderField: "nv-browser-type")
        req.setValue("STEAMOS", forHTTPHeaderField: "nv-device-os")
        req.setValue("CONSOLE", forHTTPHeaderField: "nv-device-type")
        req.setValue("STEAMDECK", forHTTPHeaderField: "nv-device-model")
        req.setValue("VALVE", forHTTPHeaderField: "nv-device-make")

        req.httpBody = formEncode([
            ("client_id", Self.steamDeckClientId),
            ("scope", Self.scopes),
            ("device_id", deviceId),
            ("display_name", "Playbits"),
            ("idp_id", Self.defaultIdpId),
        ])

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw GFNAuthError.deviceAuthFailed(String(text.prefix(240)))
        }

        struct DeviceAuthResp: Decodable {
            let device_code: String?
            let user_code: String?
            let verification_uri: String?
            let verification_uri_complete: String?
            let expires_in: Double?
            let interval: Int?
        }

        let payload = try JSONDecoder().decode(DeviceAuthResp.self, from: data)
        guard let deviceCode = payload.device_code,
              let userCode = payload.user_code,
              let uri = payload.verification_uri,
              let uriComplete = payload.verification_uri_complete else {
            throw GFNAuthError.deviceAuthFailed("Missing device authorization fields")
        }

        return GFNDeviceLoginChallenge(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationUri: uri,
            verificationUriComplete: uriComplete,
            expiresAt: Date().timeIntervalSince1970 + (payload.expires_in ?? 600),
            intervalSeconds: max(2, payload.interval ?? 5)
        )
    }

    /// Polls NVIDIA's `/token` endpoint until the user completes authorization in their browser.
    func pollForDeviceToken(challenge: GFNDeviceLoginChallenge) async throws -> GFNAuthTokens {
        var interval = UInt64(challenge.intervalSeconds) * 1_000_000_000

        while Date().timeIntervalSince1970 < challenge.expiresAt {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: interval)
            try Task.checkCancellation()

            var req = URLRequest(url: Self.tokenEndpoint)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            req.setValue(Self.playOrigin, forHTTPHeaderField: "Origin")
            req.setValue(Self.playReferer, forHTTPHeaderField: "Referer")
            req.setValue(Self.steamDeckUserAgent, forHTTPHeaderField: "User-Agent")
            req.httpBody = formEncode([
                ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                ("device_code", challenge.deviceCode),
                ("client_id", Self.steamDeckClientId),
            ])

            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            struct TokenResp: Decodable {
                let access_token: String?
                let refresh_token: String?
                let id_token: String?
                let client_token: String?
                let expires_in: Double?
                let error: String?
                let error_description: String?
            }

            let payload = (try? JSONDecoder().decode(TokenResp.self, from: data))
            if (200...299).contains(status), let accessToken = payload?.access_token {
                var tokens = GFNAuthTokens(
                    accessToken: accessToken,
                    refreshToken: payload?.refresh_token,
                    idToken: payload?.id_token,
                    clientToken: payload?.client_token,
                    expiresAt: Date().timeIntervalSince1970 + (payload?.expires_in ?? 86400),
                    authClientId: Self.steamDeckClientId
                )
                if let info = try? await fetchUserInfo(accessToken: accessToken) {
                    tokens.userId = info.sub
                    tokens.displayName = info.preferred_username ?? info.name ?? info.email
                    tokens.email = info.email
                }
                saveTokens(tokens)
                return tokens
            }

            let err = payload?.error ?? ""
            if err == "authorization_pending" {
                continue
            } else if err == "slow_down" {
                interval += 2_000_000_000
                continue
            } else if err == "expired_token" {
                throw GFNAuthError.authorizationExpired
            } else if err == "access_denied" {
                throw GFNAuthError.accessDenied
            } else if status >= 400 && !err.isEmpty {
                throw GFNAuthError.tokenExchangeFailed(payload?.error_description ?? err)
            }
        }

        throw GFNAuthError.authorizationExpired
    }

    /// Returns a valid JWT (`idToken` preferred for GFNJWT, falling back to `accessToken`), refreshing if needed.
    func validGfnJwt() async throws -> String {
        guard var tokens = loadTokens() else {
            throw GFNAuthError.notSignedIn
        }

        if tokens.isExpired {
            tokens = try await refreshTokens(tokens)
            saveTokens(tokens)
        }

        return tokens.idToken ?? tokens.accessToken
    }

    private func refreshTokens(_ current: GFNAuthTokens) async throws -> GFNAuthTokens {
        var req = URLRequest(url: Self.tokenEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue(Self.playOrigin, forHTTPHeaderField: "Origin")
        req.setValue(Self.playReferer, forHTTPHeaderField: "Referer")
        req.setValue(Self.steamDeckUserAgent, forHTTPHeaderField: "User-Agent")

        if let refreshToken = current.refreshToken, !refreshToken.isEmpty {
            req.httpBody = formEncode([
                ("grant_type", "refresh_token"),
                ("refresh_token", refreshToken),
                ("client_id", current.authClientId),
            ])
        } else if let clientToken = current.clientToken, let userId = current.userId {
            req.httpBody = formEncode([
                ("grant_type", "urn:ietf:params:oauth:grant-type:client_token"),
                ("client_token", clientToken),
                ("client_id", current.authClientId),
                ("sub", userId),
            ])
        } else {
            throw GFNAuthError.notSignedIn
        }

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw GFNAuthError.tokenExchangeFailed("Refresh failed: \(String(text.prefix(200)))")
        }

        struct RefreshResp: Decodable {
            let access_token: String
            let refresh_token: String?
            let id_token: String?
            let client_token: String?
            let expires_in: Double?
        }

        let refreshed = try JSONDecoder().decode(RefreshResp.self, from: data)
        return GFNAuthTokens(
            accessToken: refreshed.access_token,
            refreshToken: refreshed.refresh_token ?? current.refreshToken,
            idToken: refreshed.id_token ?? current.idToken,
            clientToken: refreshed.client_token ?? current.clientToken,
            expiresAt: Date().timeIntervalSince1970 + (refreshed.expires_in ?? 86400),
            authClientId: current.authClientId,
            userId: current.userId,
            displayName: current.displayName,
            email: current.email,
            customName: current.customName
        )
    }

    private struct UserInfoResp: Decodable {
        let sub: String?
        let name: String?
        let preferred_username: String?
        let email: String?
    }

    private func fetchUserInfo(accessToken: String) async throws -> UserInfoResp {
        var req = URLRequest(url: Self.userInfoEndpoint)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(Self.steamDeckUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(UserInfoResp.self, from: data)
    }

    private func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        let encoded = pairs.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}
