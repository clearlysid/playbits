import Foundation

public struct XboxAuthTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date

    public var isExpired: Bool {
        Date().addingTimeInterval(120) >= expiresAt
    }
}

public struct XboxAccount: Identifiable, Codable, Equatable, Sendable {
    public var id: String { accountId }
    public var accountId: String
    public var xuid: String?
    public var gamertag: String?
    public var tokens: XboxAuthTokens

    public init(
        accountId: String,
        xuid: String? = nil,
        gamertag: String? = nil,
        tokens: XboxAuthTokens
    ) {
        self.accountId = accountId
        self.xuid = xuid
        self.gamertag = gamertag
        self.tokens = tokens
    }

    public var displayName: String {
        if let gtg = gamertag?.trimmingCharacters(in: .whitespacesAndNewlines), !gtg.isEmpty {
            return gtg
        }
        if let xuid = xuid?.trimmingCharacters(in: .whitespacesAndNewlines), !xuid.isEmpty {
            return xuid
        }
        return "Xbox Account"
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
    case accountNotSignedIn(String)
    case httpError(Int, String)
    case decodingError(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Not signed in to Xbox."
        case .accountNotSignedIn: return "The Xbox account that owns this console is not signed in."
        case .httpError(let code, let body): return "Xbox Auth HTTP \(code): \(body)"
        case .decodingError(let msg): return "Xbox Auth decode error: \(msg)"
        case .timeout: return "Xbox sign-in timed out."
        }
    }
}

/// Standalone native Swift multi-account Xbox MSAL + XSTS + xHome streaming authentication manager.
/// Persists accounts in ~/Library/Application Support/Playbits/xbox_accounts.json with automatic migration from xbox_auth.json.
final class XboxAuthManager: @unchecked Sendable {
    static let clientId = "1f907974-e22b-4810-a9de-d9647380c97e"
    static let scope = "xboxlive.signin openid profile offline_access"
    static let legacyAccountId = "legacy"

    private let accountsFileURL: URL
    private let legacyFileURL: URL
    private let lock = NSLock()
    private let session: URLSession
    private var cachedStreamingAuth: [String: XboxStreamingSessionAuth] = [:]
    private var cachedXBLPresenceAuth: [String: (header: String, expiresAt: Date)] = [:]

    init(
        accountsFileURL: URL = PlaybitsStorage.fileURL("xbox_accounts.json"),
        legacyFileURL: URL = PlaybitsStorage.fileURL("xbox_auth.json")
    ) {
        self.accountsFileURL = accountsFileURL
        self.legacyFileURL = legacyFileURL

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)

        lock.lock()
        migrateLegacyFileIfNeededLocked()
        lock.unlock()
    }

    var accounts: [XboxAccount] {
        lock.lock()
        defer { lock.unlock() }
        return loadAccountsMapLocked().values.sorted { lhs, rhs in
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.accountId < rhs.accountId
        }
    }

    var isSignedIn: Bool {
        !accounts.isEmpty
    }

    func account(forAccountId accountId: String) -> XboxAccount? {
        guard !accountId.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadAccountsMapLocked()[accountId]
    }

    func addOrUpdateAccount(_ account: XboxAccount) {
        lock.lock()
        defer { lock.unlock() }
        var map = loadAccountsMapLocked()
        var merged = account
        if let existing = map[account.accountId] {
            if merged.xuid == nil || merged.xuid?.isEmpty == true {
                merged.xuid = existing.xuid
            }
            if merged.gamertag == nil || merged.gamertag?.isEmpty == true {
                merged.gamertag = existing.gamertag
            }
        }
        map[merged.accountId] = merged
        saveAccountsMapLocked(map)
    }

    func removeAccount(accountId: String) {
        lock.lock()
        defer { lock.unlock() }
        cachedStreamingAuth.removeValue(forKey: accountId)
        cachedXBLPresenceAuth.removeValue(forKey: accountId)
        var map = loadAccountsMapLocked()
        map.removeValue(forKey: accountId)
        saveAccountsMapLocked(map)
    }

    func signOutAll() {
        lock.lock()
        defer { lock.unlock() }
        cachedStreamingAuth.removeAll()
        cachedXBLPresenceAuth.removeAll()
        saveAccountsMapLocked([:])
    }

    func invalidateStreamingCache(forAccountId accountId: String) {
        lock.lock()
        cachedStreamingAuth.removeValue(forKey: accountId)
        cachedXBLPresenceAuth.removeValue(forKey: accountId)
        lock.unlock()
    }

    private func migrateLegacyFileIfNeededLocked() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: accountsFileURL.path),
              fm.fileExists(atPath: legacyFileURL.path),
              let data = try? Data(contentsOf: legacyFileURL),
              let legacyTokens = try? JSONDecoder().decode(XboxAuthTokens.self, from: data)
        else { return }

        let migrated = XboxAccount(
            accountId: Self.legacyAccountId,
            xuid: nil,
            gamertag: nil,
            tokens: legacyTokens
        )
        saveAccountsMapLocked([migrated.accountId: migrated])
    }

    private func loadAccountsMapLocked() -> [String: XboxAccount] {
        migrateLegacyFileIfNeededLocked()
        guard let data = try? Data(contentsOf: accountsFileURL) else {
            return [:]
        }
        if let dict = try? JSONDecoder().decode([String: XboxAccount].self, from: data) {
            return dict
        }
        if let array = try? JSONDecoder().decode([XboxAccount].self, from: data) {
            return Dictionary(uniqueKeysWithValues: array.map { ($0.accountId, $0) })
        }
        return [:]
    }

    private func saveAccountsMapLocked(_ map: [String: XboxAccount]) {
        if let data = try? PlaybitsStorage.prettyEncoder.encode(map) {
            try? data.write(to: accountsFileURL, options: .atomic)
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

    func pollDeviceCodeAuth(_ prompt: XboxDeviceCodePrompt) async throws -> XboxAccount {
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
                let identity = try? await resolveXboxIdentity(msalAccessToken: tokens.accessToken)
                let stableId = identity?.xuid
                    ?? identity?.gamertag
                    ?? identity?.userHash
                    ?? UUID().uuidString

                let account = XboxAccount(
                    accountId: stableId,
                    xuid: identity?.xuid,
                    gamertag: identity?.gamertag,
                    tokens: tokens
                )
                addOrUpdateAccount(account)
                invalidateStreamingCache(forAccountId: stableId)
                return account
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

    /// For accounts migrated from legacy `xbox_auth.json` (which lack XUID/gamertag),
    /// resolves the account's Xbox identity via XSTS and re-keys it under its stable XUID.
    func resolveIdentityIfNeeded(forAccountId accountId: String) async -> String {
        guard let existing = account(forAccountId: accountId) else {
            return accountId
        }
        let needsProfile = (existing.gamertag?.isEmpty ?? true) || (existing.xuid?.isEmpty ?? true) || accountId == Self.legacyAccountId
        guard needsProfile else {
            return accountId
        }
        guard let userTokens = try? await getValidUserTokens(forAccountId: accountId),
              let identity = try? await resolveXboxIdentity(msalAccessToken: userTokens.accessToken)
        else {
            return accountId
        }

        let resolvedId: String
        if accountId == Self.legacyAccountId,
           let stable = identity.xuid ?? identity.gamertag ?? identity.userHash,
           !stable.isEmpty {
            resolvedId = stable
        } else {
            resolvedId = accountId
        }

        lock.withLock {
            var map = loadAccountsMapLocked()
            let latestTokens = map[accountId]?.tokens ?? userTokens
            if resolvedId != accountId {
                map.removeValue(forKey: accountId)
                if let cached = cachedStreamingAuth.removeValue(forKey: accountId) {
                    cachedStreamingAuth[resolvedId] = cached
                }
            }
            map[resolvedId] = XboxAccount(
                accountId: resolvedId,
                xuid: identity.xuid ?? existing.xuid,
                gamertag: identity.gamertag ?? existing.gamertag,
                tokens: latestTokens
            )
            saveAccountsMapLocked(map)
        }
        return resolvedId
    }

    func getValidUserTokens(forAccountId accountId: String) async throws -> XboxAuthTokens {
        guard let currentAccount = account(forAccountId: accountId) else {
            throw XboxAuthError.accountNotSignedIn(accountId)
        }
        let current = currentAccount.tokens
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
        var updatedAccount = currentAccount
        updatedAccount.tokens = refreshed
        addOrUpdateAccount(updatedAccount)
        return refreshed
    }

    func getXHomeStreamingAuth(forAccountId accountId: String) async throws -> XboxStreamingSessionAuth {
        let cached = lock.withLock { cachedStreamingAuth[accountId] }
        if let cached, !cached.isExpired {
            return cached
        }

        let userTokens = try await getValidUserTokens(forAccountId: accountId)

        // 1. Xbox Live User Auth -> XBL User Token
        let xblResult = try await authenticateXboxLive(msalAccessToken: userTokens.accessToken)

        // 2. XSTS Authorize for GSSV relying party
        let gssvResult = try await authorizeXSTS(xblUserToken: xblResult.token, relyingParty: "http://gssv.xboxlive.com/")

        // 3. Exchange GSSV token for xHome streaming token + default region baseUri
        let streamAuth = try await loginXHome(gssvToken: gssvResult.token)
        lock.withLock {
            cachedStreamingAuth[accountId] = streamAuth
        }
        return streamAuth
    }

    /// Returns a cached `XBL3.0 x=<uhs>;<token>` Authorization header for Xbox Live presence APIs (`http://xboxlive.com`).
    func getXboxLiveAuthHeader(forAccountId accountId: String) async throws -> String {
        if let cached = lock.withLock({ cachedXBLPresenceAuth[accountId] }),
           cached.expiresAt > Date().addingTimeInterval(60) {
            return cached.header
        }

        let userTokens = try await getValidUserTokens(forAccountId: accountId)
        let xblResult = try await authenticateXboxLive(msalAccessToken: userTokens.accessToken)
        let xsts = try await authorizeXSTS(xblUserToken: xblResult.token, relyingParty: "http://xboxlive.com")
        guard let uhs = xsts.userHash ?? xblResult.userHash, !uhs.isEmpty else {
            throw XboxAuthError.decodingError("Missing Xbox Live user hash for presence")
        }
        let header = "XBL3.0 x=\(uhs);\(xsts.token)"
        lock.withLock {
            cachedXBLPresenceAuth[accountId] = (header: header, expiresAt: Date().addingTimeInterval(6 * 3600))
        }
        return header
    }

    /// Fetches the short-lived MSAL console transfer token (`lpt`) required by `/connect` when waking a console.
    func getConsoleTransferToken(forAccountId accountId: String) async throws -> String {
        let userTokens = try await getValidUserTokens(forAccountId: accountId)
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

    private struct XBLAuthResult {
        let token: String
        let userHash: String?
    }

    private struct XSTSAuthResult {
        let token: String
        let xuid: String?
        let gamertag: String?
        let userHash: String?
    }

    private struct XboxIdentity {
        let xuid: String?
        let gamertag: String?
        let userHash: String?
    }

    private func resolveXboxIdentity(msalAccessToken: String) async throws -> XboxIdentity {
        let xbl = try await authenticateXboxLive(msalAccessToken: msalAccessToken)
        if let xsts = try? await authorizeXSTS(xblUserToken: xbl.token, relyingParty: "http://xboxlive.com") {
            return XboxIdentity(
                xuid: xsts.xuid,
                gamertag: xsts.gamertag,
                userHash: xsts.userHash ?? xbl.userHash
            )
        }
        if let gssv = try? await authorizeXSTS(xblUserToken: xbl.token, relyingParty: "http://gssv.xboxlive.com/") {
            return XboxIdentity(
                xuid: gssv.xuid,
                gamertag: gssv.gamertag,
                userHash: gssv.userHash ?? xbl.userHash
            )
        }
        return XboxIdentity(xuid: nil, gamertag: nil, userHash: xbl.userHash)
    }

    private func authenticateXboxLive(msalAccessToken: String) async throws -> XBLAuthResult {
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
        let xui = ((json["DisplayClaims"] as? [String: Any])?["xui"] as? [[String: Any]])?.first
        let uhs = xui?["uhs"] as? String
        return XBLAuthResult(token: token, userHash: uhs)
    }

    private func authorizeXSTS(xblUserToken: String, relyingParty: String) async throws -> XSTSAuthResult {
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
        let xui = ((json["DisplayClaims"] as? [String: Any])?["xui"] as? [[String: Any]])?.first
        let xuid = (xui?["xid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let gamertag = (xui?["gtg"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let uhs = (xui?["uhs"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return XSTSAuthResult(
            token: token,
            xuid: (xuid?.isEmpty == false) ? xuid : nil,
            gamertag: (gamertag?.isEmpty == false) ? gamertag : nil,
            userHash: (uhs?.isEmpty == false) ? uhs : nil
        )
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
