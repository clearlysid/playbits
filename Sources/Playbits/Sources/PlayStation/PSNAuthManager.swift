import CChiaki
import Foundation

public struct PSNAuthTokens: Codable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var psnAccountIdBase64: String
    public var clientDuid: String

    public var isExpired: Bool {
        Date().addingTimeInterval(120) >= expiresAt
    }
}

enum PSNAuthError: LocalizedError {
    case invalidRedirectURL
    case missingCode
    case httpError(Int, String)
    case decodingError(String)
    case notSignedIn

    var errorDescription: String? {
        switch self {
        case .invalidRedirectURL: return "Invalid Sony redirect URL."
        case .missingCode: return "Could not find authorization code in redirect URL."
        case .httpError(let code, let body): return "PSN OAuth HTTP \(code): \(body)"
        case .decodingError(let msg): return "PSN OAuth decode error: \(msg)"
        case .notSignedIn: return "Not signed in to PlayStation Network."
        }
    }
}

/// Handles Sony PSN OAuth2 login, token refresh, and 8-byte base64 Account ID resolution.
final class PSNAuthManager: @unchecked Sendable {
    static let clientId = "ba495a24-818c-472b-b12d-ff231c1b5745"
    static let clientSecret = "mvaiZkRsAsI1IBkY"
    static let redirectURI = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
    static let scopes = "psn:clientapp referenceDataService:countryConfig.read pushNotification:webSocket.desktop.connect sessionManager:remotePlaySession.system.update"
    static let tokenURL = "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token"

    private let fileURL: URL
    private let session = URLSession.shared

    init() {
        self.fileURL = PlaybitsStorage.fileURL("psn_auth.json")
    }

    var isSignedIn: Bool {
        loadTokens() != nil
    }

    func loadTokens() -> PSNAuthTokens? {
        guard let data = try? Data(contentsOf: fileURL),
              let tokens = try? JSONDecoder().decode(PSNAuthTokens.self, from: data)
        else { return nil }
        return tokens
    }

    func saveTokens(_ tokens: PSNAuthTokens) {
        if let data = try? PlaybitsStorage.prettyEncoder.encode(tokens) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func signOut() {
        try? FileManager.default.removeItem(at: fileURL)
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

    func exchangeRedirectURL(_ redirectURLString: String, clientDuid: String) async throws -> PSNAuthTokens {
        guard let url = URL(string: redirectURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let code = comps.queryItems?.first(where: { $0.name == "code" })?.value,
              !code.isEmpty
        else {
            throw PSNAuthError.missingCode
        }

        return try await exchangeAuthorizationCode(code, clientDuid: clientDuid)
    }

    func exchangeAuthorizationCode(_ code: String, clientDuid: String) async throws -> PSNAuthTokens {
        let body = formEncode([
            "grant_type": "authorization_code",
            "code": code,
            "scope": Self.scopes,
            "redirect_uri": Self.redirectURI,
        ])
        let tokenResponse = try await postToken(body: body)
        let accountIdBase64 = try await fetchAccountIdBase64(accessToken: tokenResponse.accessToken)

        let tokens = PSNAuthTokens(
            accessToken: tokenResponse.accessToken,
            refreshToken: tokenResponse.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(tokenResponse.expiresIn)),
            psnAccountIdBase64: accountIdBase64,
            clientDuid: clientDuid
        )
        saveTokens(tokens)
        return tokens
    }

    func getValidTokens() async throws -> PSNAuthTokens {
        guard let current = loadTokens() else {
            throw PSNAuthError.notSignedIn
        }
        if !current.isExpired {
            return current
        }

        let body = formEncode([
            "grant_type": "refresh_token",
            "refresh_token": current.refreshToken,
            "scope": Self.scopes,
            "redirect_uri": Self.redirectURI,
        ])
        let refreshed = try await postToken(body: body)
        let updated = PSNAuthTokens(
            accessToken: refreshed.accessToken,
            refreshToken: refreshed.refreshToken.isEmpty ? current.refreshToken : refreshed.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(refreshed.expiresIn)),
            psnAccountIdBase64: current.psnAccountIdBase64,
            clientDuid: current.clientDuid
        )
        saveTokens(updated)
        return updated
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

    private func fetchAccountIdBase64(accessToken: String) async throws -> String {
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

        var le = userId.littleEndian
        let bytes = withUnsafeBytes(of: &le) { Data($0) }
        return bytes.base64EncodedString()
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
