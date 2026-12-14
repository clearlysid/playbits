import Foundation

public struct XboxAuthTokens: Codable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date

    public var isExpired: Bool {
        Date().addingTimeInterval(120) >= expiresAt
    }
}

public struct XboxDeviceCodePrompt: Sendable {
    public let userCode: String
    public let deviceCode: String
    public let verificationURI: String
    public let message: String
    public let expiresIn: Int
    public let interval: Int
}

public struct XboxStreamingSessionAuth: Sendable {
    public let baseURI: String
    public let gsToken: String
    public let expiresAt: Date

    public var isExpired: Bool {
        Date().addingTimeInterval(180) >= expiresAt
    }
}

enum XboxAuthError: LocalizedError {
    case notSignedIn
    case httpError(Int, String)
    case decodingError(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Not signed in to Xbox."
        case .httpError(let code, let body): return "Xbox Auth HTTP \(code): \(body)"
        case .decodingError(let msg): return "Xbox Auth decode error: \(msg)"
        case .timeout: return "Xbox sign-in timed out."
        }
    }
}

/// Standalone native Swift Xbox MSAL + XSTS + xHome streaming authentication manager.
/// Persists refresh tokens in ~/Library/Application Support/Playbits/xbox_auth.json.
final class XboxAuthManager: @unchecked Sendable {
    static let clientId = "1f907974-e22b-4810-a9de-d9647380c97e"
    static let scope = "xboxlive.signin openid profile offline_access"

    private let fileURL: URL
    private let session: URLSession
    private var cachedStreamingAuth: XboxStreamingSessionAuth?

    init() {
        self.fileURL = PlaybitsStorage.fileURL("xbox_auth.json")

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)

        migrateLegacyNodeTokensIfNeeded()
    }

    var isSignedIn: Bool {
        loadTokens() != nil
    }

    func loadTokens() -> XboxAuthTokens? {
        guard let data = try? Data(contentsOf: fileURL),
              let tokens = try? JSONDecoder().decode(XboxAuthTokens.self, from: data)
        else { return nil }
        return tokens
    }

    func saveTokens(_ tokens: XboxAuthTokens) {
        if let data = try? PlaybitsStorage.prettyEncoder.encode(tokens) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func signOut() {
        cachedStreamingAuth = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    func invalidateStreamingCache() {
        cachedStreamingAuth = nil
    }

    /// One-time migration from the old Node `.xbox.tokens.json` if Playbits has no saved Xbox auth yet.
    private func migrateLegacyNodeTokensIfNeeded() {
        guard !FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let candidatePaths = [
            FileManager.default.currentDirectoryPath + "/.xbox.tokens.json",
            FileManager.default.currentDirectoryPath + "/../.xbox.tokens.json",
            NSHomeDirectory() + "/code/gtax/.xbox.tokens.json",
        ]
        for path in candidatePaths {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let userToken = json["userToken"] as? [String: Any]
            else { continue }

            let container = (userToken["data"] as? [String: Any]) ?? userToken
            guard let access = container["access_token"] as? String,
                  let refresh = container["refresh_token"] as? String
            else { continue }

            // Mark as expired so we immediately refresh cleanly via Microsoft's token endpoint
            let migrated = XboxAuthTokens(
                accessToken: access,
                refreshToken: refresh,
                expiresAt: Date.distantPast
            )
            saveTokens(migrated)
            return
        }
    }

    // MARK: - Device Code Flow

    func startDeviceCodeAuth() async throws -> XboxDeviceCodePrompt {
        let body = formEncode([
            "client_id": Self.clientId,
            "scope": Self.scope,
        ])
        let data = try await postForm(
            url: "https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode",
            body: body
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let userCode = json["user_code"] as? String,
              let deviceCode = json["device_code"] as? String,
              let verificationURI = json["verification_uri"] as? String
        else {
            throw XboxAuthError.decodingError("Invalid device code response")
        }
        let message = (json["message"] as? String) ?? "Open \(verificationURI) and enter code \(userCode)"
        let expiresIn = (json["expires_in"] as? Int) ?? 900
        let interval = (json["interval"] as? Int) ?? 5
        return XboxDeviceCodePrompt(
            userCode: userCode,
            deviceCode: deviceCode,
            verificationURI: verificationURI,
            message: message,
            expiresIn: expiresIn,
            interval: interval
        )
    }

    func pollDeviceCodeAuth(_ prompt: XboxDeviceCodePrompt) async throws -> XboxAuthTokens {
        let deadline = Date().addingTimeInterval(TimeInterval(prompt.expiresIn))
        let pollDelayNs = UInt64(max(2, prompt.interval)) * 1_000_000_000

        while Date() < deadline {
            try Task.checkCancellation()
            let body = formEncode([
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                "client_id": Self.clientId,
                "device_code": prompt.deviceCode,
            ])

            let (data, status) = try await rawPostForm(
                url: "https://login.microsoftonline.com/consumers/oauth2/v2.0/token",
                body: body
            )

            if (200...299).contains(status) {
                let tokens = try parseMSALTokenResponse(data)
                saveTokens(tokens)
                cachedStreamingAuth = nil
                return tokens
            }

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = json["error"] as? String,
               err != "authorization_pending" && err != "slow_down" {
                let desc = (json["error_description"] as? String) ?? err
                throw XboxAuthError.httpError(status, desc)
            }

            try await Task.sleep(nanoseconds: pollDelayNs)
        }
        throw XboxAuthError.timeout
    }

    // MARK: - Streaming & Transfer Tokens

    func getValidUserTokens() async throws -> XboxAuthTokens {
        guard let current = loadTokens() else {
            throw XboxAuthError.notSignedIn
        }
        if !current.isExpired {
            return current
        }

        let body = formEncode([
            "client_id": Self.clientId,
            "grant_type": "refresh_token",
            "refresh_token": current.refreshToken,
            "scope": Self.scope,
        ])
        let data = try await postForm(
            url: "https://login.microsoftonline.com/consumers/oauth2/v2.0/token",
            body: body
        )
        let refreshed = try parseMSALTokenResponse(data, fallbackRefreshToken: current.refreshToken)
        saveTokens(refreshed)
        return refreshed
    }

    func getXHomeStreamingAuth() async throws -> XboxStreamingSessionAuth {
        if let cached = cachedStreamingAuth, !cached.isExpired {
            return cached
        }

        let userTokens = try await getValidUserTokens()

        // 1. Xbox Live User Auth -> XBL User Token
        let xblUserToken = try await authenticateXboxLive(msalAccessToken: userTokens.accessToken)

        // 2. XSTS Authorize for GSSV relying party
        let gssvToken = try await authorizeXSTS(xblUserToken: xblUserToken, relyingParty: "http://gssv.xboxlive.com/")

        // 3. Exchange GSSV token for xHome streaming token + default region baseUri
        let streamAuth = try await loginXHome(gssvToken: gssvToken)
        cachedStreamingAuth = streamAuth
        return streamAuth
    }

    /// Fetches the short-lived MSAL console transfer token (`lpt`) required by `/connect` when waking a console.
    func getConsoleTransferToken() async throws -> String {
        let userTokens = try await getValidUserTokens()
        let body = formEncode([
            "client_id": Self.clientId,
            "scope": "service::http://Passport.NET/purpose::PURPOSE_XBOX_CLOUD_CONSOLE_TRANSFER_TOKEN",
            "grant_type": "refresh_token",
            "refresh_token": userTokens.refreshToken,
        ])
        let data = try await postForm(
            url: "https://login.live.com/oauth20_token.srf",
            body: body
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let lpt = json["access_token"] as? String,
              !lpt.isEmpty
        else {
            throw XboxAuthError.decodingError("Missing access_token in Live transfer token response")
        }
        return lpt
    }

    // MARK: - Private HTTP Helpers

    private func authenticateXboxLive(msalAccessToken: String) async throws -> String {
        let payload: [String: Any] = [
            "Properties": [
                "AuthMethod": "RPS",
                "RpsTicket": "d=\(msalAccessToken)",
                "SiteName": "user.auth.xboxlive.com",
            ],
            "RelyingParty": "http://auth.xboxlive.com",
            "TokenType": "JWT",
        ]
        let data = try await postJSON(
            url: "https://user.auth.xboxlive.com/user/authenticate",
            payload: payload,
            headers: [
                "x-xbl-contract-version": "1",
                "Cache-Control": "no-cache",
                "Origin": "https://www.xbox.com",
                "Referer": "https://www.xbox.com/",
            ]
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["Token"] as? String
        else {
            throw XboxAuthError.decodingError("Missing Token from user.auth.xboxlive.com")
        }
        return token
    }

    private func authorizeXSTS(xblUserToken: String, relyingParty: String) async throws -> String {
        let payload: [String: Any] = [
            "Properties": [
                "SandboxId": "RETAIL",
                "UserTokens": [xblUserToken],
            ],
            "RelyingParty": relyingParty,
            "TokenType": "JWT",
        ]
        let data = try await postJSON(
            url: "https://xsts.auth.xboxlive.com/xsts/authorize",
            payload: payload,
            headers: [
                "x-xbl-contract-version": "1",
                "Cache-Control": "no-cache",
                "Origin": "https://www.xbox.com",
                "Referer": "https://www.xbox.com/",
                "ms-cv": "0",
            ]
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["Token"] as? String
        else {
            throw XboxAuthError.decodingError("Missing Token from xsts.auth.xboxlive.com")
        }
        return token
    }

    private func loginXHome(gssvToken: String) async throws -> XboxStreamingSessionAuth {
        let payload: [String: Any] = [
            "token": gssvToken,
            "offeringId": "xhome",
        ]
        let data = try await postJSON(
            url: "https://xhome.gssv-play-prod.xboxlive.com/v2/login/user",
            payload: payload,
            headers: [
                "Cache-Control": "no-store, must-revalidate, no-cache",
                "x-gssv-client": "XboxComBrowser",
            ]
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let gsToken = json["gsToken"] as? String,
              let offering = json["offeringSettings"] as? [String: Any],
              let regions = offering["regions"] as? [[String: Any]]
        else {
            throw XboxAuthError.decodingError("Invalid xHome login response")
        }

        let defaultRegion = regions.first(where: { ($0["isDefault"] as? Bool) == true }) ?? regions.first
        guard let baseURI = defaultRegion?["baseUri"] as? String else {
            throw XboxAuthError.decodingError("No xHome region baseUri returned")
        }
        let duration = (json["durationInSeconds"] as? Int) ?? 14400
        return XboxStreamingSessionAuth(
            baseURI: baseURI,
            gsToken: gsToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(duration))
        )
    }

    private func parseMSALTokenResponse(_ data: Data, fallbackRefreshToken: String? = nil) throws -> XboxAuthTokens {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String
        else {
            throw XboxAuthError.decodingError("Missing access_token in MSAL response")
        }
        let refresh = (json["refresh_token"] as? String) ?? fallbackRefreshToken ?? ""
        let expiresIn = (json["expires_in"] as? Int) ?? 3600
        return XboxAuthTokens(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn))
        )
    }

    private func rawPostForm(url: String, body: String) async throws -> (Data, Int) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("no-store, must-revalidate, no-cache", forHTTPHeaderField: "Cache-Control")
        req.httpBody = Data(body.utf8)
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, code)
    }

    private func postForm(url: String, body: String) async throws -> Data {
        let (data, code) = try await rawPostForm(url: url, body: body)
        guard (200...299).contains(code) else {
            throw XboxAuthError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private func postJSON(url: String, payload: [String: Any], headers: [String: String]) async throws -> Data {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw XboxAuthError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    private func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }
}
