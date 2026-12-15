import CChiaki
import Foundation

public struct PSNAuthTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var psnAccountIdBase64: String
    public var clientDuid: String

    public var isExpired: Bool {
        Date().addingTimeInterval(120) >= expiresAt
    }
}

public struct PSNAccount: Identifiable, Codable, Equatable, Sendable {
    public var id: String { psnAccountIdBase64 }
    public var psnAccountIdBase64: String
    public var onlineId: String?
    public var label: String?
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var clientDuid: String

    public init(
        psnAccountIdBase64: String,
        onlineId: String? = nil,
        label: String? = nil,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date,
        clientDuid: String
    ) {
        self.psnAccountIdBase64 = psnAccountIdBase64
        self.onlineId = onlineId
        self.label = label
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.clientDuid = clientDuid
    }

    public var displayName: String {
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        if let onlineId = onlineId?.trimmingCharacters(in: .whitespacesAndNewlines), !onlineId.isEmpty {
            return onlineId
        }
        return psnAccountIdBase64
    }

    public var isExpired: Bool {
        Date().addingTimeInterval(120) >= expiresAt
    }

    public var tokens: PSNAuthTokens {
        PSNAuthTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            psnAccountIdBase64: psnAccountIdBase64,
            clientDuid: clientDuid
        )
    }
}

enum PSNAuthError: LocalizedError {
    case invalidRedirectURL
    case missingCode
    case httpError(Int, String)
    case decodingError(String)
    case notSignedIn
    case accountNotSignedIn(String)

    var errorDescription: String? {
        switch self {
        case .invalidRedirectURL: return "Invalid Sony redirect URL."
        case .missingCode: return "Could not find authorization code in redirect URL."
        case .httpError(let code, let body): return "PSN OAuth HTTP \(code): \(body)"
        case .decodingError(let msg): return "PSN OAuth decode error: \(msg)"
        case .notSignedIn: return "Not signed in to PlayStation Network."
        case .accountNotSignedIn: return "The PSN account that owns this console is not signed in."
        }
    }
}

/// Handles multi-account Sony PSN OAuth2 login, per-account token refresh, and 8-byte base64 Account ID resolution.
/// Persists accounts in `psn_accounts.json` keyed by `psnAccountIdBase64` with automatic migration from `psn_auth.json`.
final class PSNAuthManager: @unchecked Sendable {
    static let clientId = "ba495a24-818c-472b-b12d-ff231c1b5745"
    static let clientSecret = "mvaiZkRsAsI1IBkY"
    static let redirectURI = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    static let scopes = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"
    static let tokenURL = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token"

    private let accountsFileURL: URL
    private let legacyFileURL: URL
    private let lock = NSLock()
    private let session = URLSession.shared

    init(
        accountsFileURL: URL = PlaybitsStorage.fileURL("psn_accounts.json"),
        legacyFileURL: URL = PlaybitsStorage.fileURL("psn_auth.json")
    ) {
        self.accountsFileURL = accountsFileURL
        self.legacyFileURL = legacyFileURL
        lock.lock()
        migrateLegacyFileIfNeededLocked()
        lock.unlock()
    }

    var accounts: [PSNAccount] {
        lock.lock()
        defer { lock.unlock() }
        let map = loadAccountsMapLocked()
        return map.values.sorted { lhs, rhs in
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.psnAccountIdBase64 < rhs.psnAccountIdBase64
        }
    }

    var isSignedIn: Bool {
        !accounts.isEmpty
    }

    func account(forAccountId accountId: String) -> PSNAccount? {
        guard !accountId.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return loadAccountsMapLocked()[accountId]
    }

    func addOrUpdateAccount(_ account: PSNAccount) {
        lock.lock()
        defer { lock.unlock() }
        var map = loadAccountsMapLocked()
        var merged = account
        if let existing = map[account.psnAccountIdBase64] {
            if merged.onlineId == nil || merged.onlineId?.isEmpty == true {
                merged.onlineId = existing.onlineId
            }
            if merged.label == nil || merged.label?.isEmpty == true {
                merged.label = existing.label
            }
        }
        map[merged.psnAccountIdBase64] = merged
        saveAccountsMapLocked(map)
    }

    func removeAccount(accountId: String) {
        lock.lock()
        defer { lock.unlock() }
        var map = loadAccountsMapLocked()
        map.removeValue(forKey: accountId)
        saveAccountsMapLocked(map)
    }

    func signOutAll() {
        lock.lock()
        defer { lock.unlock() }
        saveAccountsMapLocked([:])
    }

    private func migrateLegacyFileIfNeededLocked() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: accountsFileURL.path),
              fm.fileExists(atPath: legacyFileURL.path),
              let data = try? Data(contentsOf: legacyFileURL),
              let legacy = try? JSONDecoder().decode(PSNAuthTokens.self, from: data),
              !legacy.psnAccountIdBase64.isEmpty
        else { return }

        let migrated = PSNAccount(
            psnAccountIdBase64: legacy.psnAccountIdBase64,
            onlineId: nil,
            label: nil,
            accessToken: legacy.accessToken,
            refreshToken: legacy.refreshToken,
            expiresAt: legacy.expiresAt,
            clientDuid: legacy.clientDuid
        )
        saveAccountsMapLocked([migrated.psnAccountIdBase64: migrated])
    }

    private func loadAccountsMapLocked() -> [String: PSNAccount] {
        migrateLegacyFileIfNeededLocked()
        guard let data = try? Data(contentsOf: accountsFileURL) else {
            return [:]
        }
        if let dict = try? JSONDecoder().decode([String: PSNAccount].self, from: data) {
            return dict
        }
        if let array = try? JSONDecoder().decode([PSNAccount].self, from: data) {
            return Dictionary(uniqueKeysWithValues: array.map { ($0.psnAccountIdBase64, $0) })
        }
        return [:]
    }

    private func saveAccountsMapLocked(_ map: [String: PSNAccount]) {
        if let data = try? PlaybitsStorage.prettyEncoder.encode(map) {
            try? data.write(to: accountsFileURL, options: .atomic)
        }
    }

    func generateClientDuid() -> String {
        playbits_chiaki_init_global()
        var buf = [CChar](repeating: 0, count: Int(CHIAKI_DUID_STR_SIZE) + 1)
        var outSize = buf.count
        let err = chiaki_holepunch_generate_client_device_uid(&buf, &outSize)
        if err == CHIAKI_ERR_SUCCESS {
            return String(cString: buf)
        }
        return "0000000700410080" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func makeAuthorizeURL(clientDuid: String) -> URL {
        var comps = URLComponents(string: "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/authorize")!
        comps.queryItems = [
            URLQueryItem(name: "service_entity", value: "urn:service-entity:psn"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: Self.clientId),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "duid", value: clientDuid),
            URLQueryItem(name: "request_locale", value: "en_US"),
            URLQueryItem(name: "ui", value: "pr"),
            URLQueryItem(name: "service_logo", value: "ps"),
            URLQueryItem(name: "layout_type", value: "popup"),
            URLQueryItem(name: "smcid", value: "remoteplay"),
            URLQueryItem(name: "prompt", value: "always"),
            URLQueryItem(name: "PlatformPrivacyWs1", value: "minimal"),
        ]
        return comps.url!
    }

    func exchangeRedirectURL(_ redirectURLString: String, clientDuid: String) async throws -> PSNAccount {
        guard let url = URL(string: redirectURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let code = comps.queryItems?.first(where: { $0.name == "code" })?.value,
              !code.isEmpty
        else {
            throw PSNAuthError.missingCode
        }

        return try await exchangeAuthorizationCode(code, clientDuid: clientDuid)
    }

    func exchangeAuthorizationCode(_ code: String, clientDuid: String) async throws -> PSNAccount {
        let body = formEncode([
            "grant_type": "authorization_code",
            "code": code,
            "scope": Self.scopes,
            "redirect_uri": Self.redirectURI,
        ])
        let tokenResponse = try await postToken(body: body)
        let info = try await fetchAccountInfo(accessToken: tokenResponse.accessToken)

        let account = PSNAccount(
            psnAccountIdBase64: info.accountIdBase64,
            onlineId: info.onlineId,
            label: nil,
            accessToken: tokenResponse.accessToken,
            refreshToken: tokenResponse.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(tokenResponse.expiresIn)),
            clientDuid: clientDuid
        )
        addOrUpdateAccount(account)
        return account
    }

    func getValidTokens(forAccountId accountId: String) async throws -> PSNAuthTokens {
        guard let current = account(forAccountId: accountId) else {
            throw PSNAuthError.accountNotSignedIn(accountId)
        }
        if !current.isExpired {
            return current.tokens
        }

        let body = formEncode([
            "grant_type": "refresh_token",
            "refresh_token": current.refreshToken,
            "scope": Self.scopes,
            "redirect_uri": Self.redirectURI,
        ])
        let refreshed = try await postToken(body: body)
        var resolvedOnlineId = current.onlineId
        if resolvedOnlineId == nil || resolvedOnlineId?.isEmpty == true {
            if let info = try? await fetchAccountInfo(accessToken: refreshed.accessToken) {
                resolvedOnlineId = info.onlineId
            }
        }
        let updated = PSNAccount(
            psnAccountIdBase64: current.psnAccountIdBase64,
            onlineId: resolvedOnlineId,
            label: current.label,
            accessToken: refreshed.accessToken,
            refreshToken: refreshed.refreshToken.isEmpty ? current.refreshToken : refreshed.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(refreshed.expiresIn)),
            clientDuid: current.clientDuid
        )
        addOrUpdateAccount(updated)
        return updated.tokens
    }

    private struct TokenDTO: Decodable {
        let accessToken: String
        let refreshToken: String
        let expiresIn: Int

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }

    private func basicAuthHeader() -> String {
        let creds = "\(Self.clientId):\(Self.clientSecret)"
        return "Basic " + Data(creds.utf8).base64EncodedString()
    }

    private func postToken(body: String) async throws -> TokenDTO {
        var req = URLRequest(url: URL(string: Self.tokenURL)!)
        req.httpMethod = "POST"
        req.setValue(basicAuthHeader(), forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(body.utf8)

        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw PSNAuthError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(TokenDTO.self, from: data)
    }

    private struct AccountInfo {
        let accountIdBase64: String
        let onlineId: String?
    }

    private func fetchAccountInfo(accessToken: String) async throws -> AccountInfo {
        var req = URLRequest(url: URL(string: "\(Self.tokenURL)/\(accessToken)")!)
        req.httpMethod = "GET"
        req.setValue(basicAuthHeader(), forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw PSNAuthError.httpError(code, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let userIdStr = json["user_id"] as? String,
              let userId = Int64(userIdStr)
        else {
            throw PSNAuthError.decodingError("Missing user_id in PSN token info")
        }

        let onlineId = (json["online_id"] as? String)
            ?? (json["onlineId"] as? String)
            ?? (json["online_id_str"] as? String)

        var le = userId.littleEndian
        let bytes = withUnsafeBytes(of: &le) { Data($0) }
        return AccountInfo(
            accountIdBase64: bytes.base64EncodedString(),
            onlineId: onlineId?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return params.map { key, val in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = val.addingPercentEncoding(withAllowedCharacters: allowed) ?? val
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }
}
