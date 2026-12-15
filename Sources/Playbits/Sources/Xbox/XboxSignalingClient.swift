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
    case httpError(Int, String)
    case decodingError(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid Xbox signaling URL"
        case .httpError(let code, let body): return "Xbox API HTTP \(code): \(body)"
        case .decodingError(let msg): return "Xbox API decode error: \(msg)"
        case .timeout(let step): return "Timed out waiting for \(step)"
        }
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
