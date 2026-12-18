import Foundation

struct XboxConsoleDTO: Decodable {
    let deviceName: String
    let serverId: String
    let powerState: String
    let consoleType: String
}

struct XboxConsolesResponseDTO: Decodable {
    let results: [XboxConsoleDTO]
}

struct XboxStartSessionResponseDTO: Decodable {
    let sessionId: String
    let sessionPath: String
    let state: String?
}

struct XboxErrorDetailsDTO: Decodable {
    let code: String?
    let message: String?
}

struct XboxAPIErrorResponseDTO: Decodable {
    let code: String?
    let statusCode: Int?
    let message: String?
}

struct XboxStateResponseDTO: Decodable {
    let state: String
    let errorDetails: XboxErrorDetailsDTO?
}

struct XboxExchangeResponseDTO: Decodable {
    let exchangeResponse: String
}

struct XboxRemoteSDP: Decodable {
    let sdp: String
}

struct XboxRemoteICECandidate: Decodable {
    let candidate: String
    let sdpMid: String?
    let sdpMLineIndex: Int32?
}

enum XboxSignalingError: LocalizedError {
    case invalidURL
    case apiError(status: Int, code: String?, message: String?, endpoint: String)
    case httpError(Int, String)
    case provisioningFailed(code: String?, message: String?)
    case decodingError(String)
    case timeout(String)

    var errorCode: String? {
        switch self {
        case .apiError(_, let code, _, _): return code
        case .provisioningFailed(let code, _): return code
        default: return nil
        }
    }

    var isSessionInUnexpectedState: Bool {
        errorCode?.caseInsensitiveCompare("SessionInUnexpectedState") == .orderedSame
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Xbox signaling URL."
        case .apiError(let status, let code, let message, _):
            return Self.friendlyMessage(status: status, code: code, message: message)
        case .provisioningFailed(let code, let message):
            return Self.friendlyMessage(status: nil, code: code, message: message)
        case .httpError(let code, _):
            return Self.friendlyMessage(status: code, code: nil, message: nil)
        case .decodingError(let msg):
            return "Unexpected response from Xbox (\(msg))."
        case .timeout(let step):
            return "Timed out waiting for \(step)."
        }
    }

    static func friendlyMessage(status: Int?, code: String?, message: String?) -> String {
        let normalizedCode = (code ?? "").lowercased()
        switch normalizedCode {
        case "sessioninunexpectedstate":
            return "The console couldn't start Remote Play right now — it may be busy with an active session or still closing a previous one. Try again in a moment."
        case "consoleinuse", "consolebusy", "activesessionexists", "alreadyconnected":
            return "This Xbox is currently busy with an active session. End the other session or try again in a moment."
        case "consoleoffline", "consolenotfound", "consoleunreachable", "servernotfound", "devicenotfound":
            return "Your Xbox appears to be offline or unreachable. Make sure it's awake or in Sleep mode with Remote Play enabled."
        case "streamingnotenabled", "remoteplaydisabled", "consolestreamingdisabled":
            return "Remote Play isn't enabled on this Xbox. Enable it in Settings → Devices & connections → Remote features."
        case "usernotsignedin", "notsignedin", "unauthorized", "forbidden", "tokenexpired":
            return "Xbox authentication failed or expired. Try signing in again."
        case "sessionnotfound", "sessionexpired", "sessionterminated":
            return "The Remote Play session ended on the console. Try connecting again."
        case "waitingforresources", "serviceunavailable", "toomanyrequests":
            return "Xbox Remote Play is temporarily busy. Try again in a moment."
        default:
            break
        }

        if let status {
            switch status {
            case 401, 403:
                return "Xbox authentication failed or expired. Try signing in again."
            case 404:
                return "The Remote Play session is no longer active on the console. Try connecting again."
            case 503, 504:
                return "Xbox Remote Play services are temporarily unavailable. Try again in a moment."
            default:
                break
            }
        }

        if let message = message?.trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty,
           !message.hasPrefix("{") {
            return message
        }

        if let code, !code.isEmpty {
            return "Xbox Remote Play failed (\(code)). Try again in a moment."
        }
        if let status {
            return "Xbox connection error (HTTP \(status))."
        }
        return "Unable to connect to Xbox Remote Play."
    }
}

/// Direct native REST client for Xbox Live xHome streaming (no local Node proxy required).
/// Bound to a specific Xbox account ID for multi-account support.
final class XboxSignalingClient: @unchecked Sendable {
    let auth: XboxAuthManager
    let accountId: String
    private let session: URLSession

    private static let deviceInfoHeader: String = {
        let info: [String: Any] = [
            "appInfo": [
                "env": [
                    "clientAppId": "www.xbox.com",
                    "clientAppType": "browser",
                    "clientAppVersion": "21.1.98",
                    "clientSdkVersion": "8.5.3",
                    "httpEnvironment": "prod",
                    "sdkInstallId": "",
                ],
            ],
            "dev": [
                "hw": [
                    "make": "Microsoft",
                    "model": "unknown",
                    "sdktype": "web",
                ],
                "os": [
                    "name": "windows",
                    "ver": "22631.2715",
                    "platform": "desktop",
                ],
                "displayInfo": [
                    "dimensions": [
                        "widthInPixels": 1920,
                        "heightInPixels": 1080,
                    ],
                    "pixelDensity": [
                        "dpiX": 2,
                        "dpiY": 2,
                    ],
                ],
                "browser": [
                    "browserName": "chrome",
                    "browserVersion": "119.0",
                ],
            ],
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }()

    init(auth: XboxAuthManager, accountId: String) {
        self.auth = auth
        self.accountId = accountId
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)
    }

    func fetchConsoles() async throws -> [StreamConsole] {
        let data = try await request(method: "GET", path: "/v6/servers/home")
        let response = try JSONDecoder().decode(XboxConsolesResponseDTO.self, from: data)
        return response.results.map { dto in
            StreamConsole(
                id: dto.serverId,
                name: dto.deviceName,
                model: dto.consoleType,
                platform: .xbox,
                powerState: dto.powerState,
                subtitle: dto.serverId,
                accountId: accountId
            )
        }
    }

    func startHomeSession(serverId: String) async throws -> XboxStartSessionResponseDTO {
        let payload: [String: Any] = [
            "clientSessionId": "",
            "titleId": "",
            "systemUpdateGroup": "",
            "settings": [
                "nanoVersion": "V3;WebrtcTransport.dll",
                "enableOptionalDataCollection": false,
                "enableTextToSpeech": false,
                "highContrast": 0,
                "locale": "en-US",
                "useIceConnection": false,
                "timezoneOffsetMinutes": TimeZone.current.secondsFromGMT() / 60,
                "sdkType": "web",
                "osName": "windows",
            ],
            "serverId": serverId,
            "fallbackRegionNames": [],
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await request(method: "POST", path: "/v5/sessions/home/play", body: body)
        return try JSONDecoder().decode(XboxStartSessionResponseDTO.self, from: data)
    }

    func fetchSessionState(sessionPath: String) async throws -> XboxStateResponseDTO {
        let path = normalizedPath(sessionPath) + "/state"
        let data = try await request(method: "GET", path: path)
        return try JSONDecoder().decode(XboxStateResponseDTO.self, from: data)
    }

    func fetchMSALToken() async throws -> String {
        try await auth.getConsoleTransferToken(forAccountId: accountId)
    }

    func sendMSALConnect(sessionPath: String, userToken: String) async throws {
        let path = normalizedPath(sessionPath) + "/connect"
        let body = try JSONSerialization.data(withJSONObject: ["userToken": userToken])
        _ = try await request(method: "POST", path: path, body: body)
    }

    func exchangeSDP(sessionPath: String, sdp: String) async throws -> String {
        let path = normalizedPath(sessionPath) + "/sdp"
        let payload: [String: Any] = [
            "messageType": "offer",
            "sdp": sdp,
            "requestId": "1",
            "configuration": [
                "chatConfiguration": [
                    "bytesPerSample": 2,
                    "expectedClipDurationMs": 20,
                    "format": ["codec": "opus", "container": "webm"],
                    "numChannels": 1,
                    "sampleFrequencyHz": 24000,
                ],
                "chat": ["minVersion": 1, "maxVersion": 1],
                "control": ["minVersion": 1, "maxVersion": 3],
                "input": ["minVersion": 1, "maxVersion": 9],
                "message": ["minVersion": 1, "maxVersion": 1],
                "reliableinput": ["minVersion": 9, "maxVersion": 9],
                "unreliableinput": ["minVersion": 9, "maxVersion": 9],
            ],
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await request(method: "POST", path: path, body: body)

        for _ in 0..<40 {
            try await Task.sleep(nanoseconds: 350_000_000)
            let (data, status) = try await rawRequest(method: "GET", path: path)
            if status != 204, !data.isEmpty {
                let exchange = try JSONDecoder().decode(XboxExchangeResponseDTO.self, from: data)
                let remoteSdp = try JSONDecoder().decode(XboxRemoteSDP.self, from: Data(exchange.exchangeResponse.utf8))
                return remoteSdp.sdp
            }
        }
        throw XboxSignalingError.timeout("SDP answer")
    }

    func exchangeICE(sessionPath: String, candidates: [String]) async throws -> [XboxRemoteICECandidate] {
        let path = normalizedPath(sessionPath) + "/ice"
        let body = try JSONSerialization.data(withJSONObject: ["candidates": candidates])
        _ = try await request(method: "POST", path: path, body: body)

        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 500_000_000)
            let (data, status) = try await rawRequest(method: "GET", path: path)
            if status != 204, !data.isEmpty {
                let exchange = try JSONDecoder().decode(XboxExchangeResponseDTO.self, from: data)
                return try JSONDecoder().decode([XboxRemoteICECandidate].self, from: Data(exchange.exchangeResponse.utf8))
            }
        }
        throw XboxSignalingError.timeout("ICE candidates")
    }

    func sendKeepalive(sessionPath: String) async throws {
        let path = normalizedPath(sessionPath) + "/keepalive"
        _ = try await request(method: "POST", path: path, body: Data())
    }

    func deleteSession(sessionPath: String) async {
        let path = normalizedPath(sessionPath)
        _ = try? await rawRequest(method: "DELETE", path: path)
    }

    private func normalizedPath(_ path: String) -> String {
        path.hasPrefix("/") ? path : "/" + path
    }

    private func request(method: String, path: String, body: Data? = nil, allowRetry: Bool = true) async throws -> Data {
        let (data, status) = try await rawRequest(method: method, path: path, body: body)
        if status == 401 && allowRetry {
            auth.invalidateStreamingCache(forAccountId: accountId)
            return try await request(method: method, path: path, body: body, allowRetry: false)
        }
        guard (200...299).contains(status) else {
            if let apiErr = try? JSONDecoder().decode(XboxAPIErrorResponseDTO.self, from: data),
               apiErr.code != nil || apiErr.message != nil {
                throw XboxSignalingError.apiError(
                    status: apiErr.statusCode ?? status,
                    code: apiErr.code,
                    message: apiErr.message,
                    endpoint: "\(method) \(path)"
                )
            }
            let text = String(data: data, encoding: .utf8) ?? ""
            throw XboxSignalingError.httpError(status, "[\(method) \(path)] \(text)")
        }
        return data
    }

    private func rawRequest(method: String, path: String, body: Data? = nil) async throws -> (Data, Int) {
        let streamAuth = try await auth.getXHomeStreamingAuth(forAccountId: accountId)
        guard let url = URL(string: streamAuth.baseURI + path) else {
            throw XboxSignalingError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("XboxComBrowser", forHTTPHeaderField: "X-Gssv-Client")
        req.setValue(Self.deviceInfoHeader, forHTTPHeaderField: "X-MS-Device-Info")
        req.setValue("Bearer \(streamAuth.gsToken)", forHTTPHeaderField: "Authorization")
        req.httpBody = body
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, code)
    }
}
