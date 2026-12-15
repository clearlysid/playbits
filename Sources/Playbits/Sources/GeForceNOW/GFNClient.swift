import Foundation

struct GFNGameVariant: Identifiable, Hashable, Sendable {
    let id: String          // Numeric appId passed to CloudMatch
    let appStore: String    // e.g. "STEAM", "EPIC", "XBOX", "UBISOFT"
    let inLibrary: Bool
}

struct GFNGame: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let imageURL: URL?
    let variants: [GFNGameVariant]

    var preferredVariant: GFNGameVariant? {
        variants.first(where: { $0.inLibrary }) ?? variants.first
    }

    var launchAppId: String? {
        preferredVariant?.id
    }

    var storeLabel: String {
        guard let raw = preferredVariant?.appStore else { return "GeForce NOW" }
        switch raw.uppercased() {
        case "STEAM": return "Steam"
        case "EPIC": return "Epic Games"
        case "XBOX": return "Xbox"
        case "UBISOFT", "UPLAY": return "Ubisoft"
        case "EA", "EA_APP", "ORIGIN": return "EA"
        case "GOG": return "GOG"
        case "BATTLE_NET": return "Battle.net"
        default: return raw.capitalized
        }
    }
}

struct GFNIceServer: Sendable {
    let urls: [String]
    let username: String?
    let credential: String?
}

struct GFNMediaEndpoint: Sendable {
    let ip: String
    let port: Int
    let usage: Int
}

struct GFNCloudMatchSession: Sendable {
    let sessionId: String
    let appId: String
    let streamingBaseUrl: String
    let pollBaseUrl: String
    let serverIp: String
    let signalingServer: String
    let signalingUrl: String
    let gpuType: String?
    let iceServers: [GFNIceServer]
    let mediaEndpoint: GFNMediaEndpoint?
    let clientId: String
    let deviceId: String
}

enum GFNClientError: LocalizedError {
    case invalidAppId
    case apiError(String)
    case sessionFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidAppId: return "This game does not have a launchable GeForce NOW variant."
        case .apiError(let msg): return msg
        case .sessionFailed(let msg): return "GeForce NOW session failed: \(msg)"
        }
    }
}

/// GeForce NOW LCARS GraphQL catalog/library client and CloudMatch session broker.
final class GFNClient {
    static let shared = GFNClient()

    static let lcarsGraphQLURL = URL(string: "https://apps.gxn.nvidia.com/graphql")!
    static let defaultCloudMatchBase = "https://prod.cloudmatchbeta.nvidiagrid.net"
    static let clientVersion = "2.0.80.173"
    static let lcarsClientId = "ec7e38d4-03af-4b58-b131-cfb0495903ab"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 GFN-PC/2.0.80.173"

    struct ServerInfo {
        let vpcId: String
        let localRegionBase: String
    }

    // MARK: - Server Info (vpcId + Local Region)

    func fetchServerInfo(token: String) async -> ServerInfo {
        guard let url = URL(string: "\(Self.defaultCloudMatchBase)/v2/serverInfo") else {
            return ServerInfo(vpcId: "GFN-PC", localRegionBase: Self.defaultCloudMatchBase)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyCloudMatchHeaders(&req, token: token, clientId: Self.lcarsClientId, deviceId: GFNAuthManager.stableDeviceId, includeOrigin: false)

        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ServerInfo(vpcId: "GFN-PC", localRegionBase: Self.defaultCloudMatchBase)
        }

        let vpcId = (json["requestStatus"] as? [String: Any])?["serverId"] as? String ?? "GFN-PC"

        var localBase = Self.defaultCloudMatchBase
        if let meta = json["metaData"] as? [[String: Any]] {
            var map: [String: String] = [:]
            for item in meta {
                if let k = item["key"] as? String, let v = item["value"] as? String {
                    map[k] = v
                }
            }
            if let localRegion = map["local-region"],
               let regionUrl = map[localRegion],
               regionUrl.hasPrefix("http") {
                localBase = regionUrl.hasSuffix("/") ? String(regionUrl.dropLast()) : regionUrl
            }
        }

        return ServerInfo(vpcId: vpcId, localRegionBase: localBase)
    }

    // MARK: - LCARS GraphQL Library & Search

    func fetchLibraryGames(token: String) async throws -> [GFNGame] {
        let serverInfo = await fetchServerInfo(token: token)
        let query = """
        query GetLibraryApps(
          $vpcId: String!,
          $locale: String!,
          $sortString: String!,
          $fetchCount: Int!,
          $cursor: String!,
          $filters: AppFilterFields!
        ) {
          apps(
            vpcId: $vpcId,
            language: $locale,
            orderBy: $sortString,
            first: $fetchCount,
            after: $cursor,
            filters: $filters
          ) {
            items {
              id
              title
              images { KEY_ART GAME_BOX_ART TV_BANNER HERO_IMAGE }
              variants {
                id
                appStore
                gfn {
                  library { status selected }
                }
              }
            }
          }
        }
        """

        let variables: [String: Any] = [
            "vpcId": serverInfo.vpcId,
            "locale": "en_US",
            "sortString": "variants.gfn.library.lastPlayedDate:DESC,computedValues.libraryAddedDate:DESC,sortName:ASC",
            "fetchCount": 120,
            "cursor": "",
            "filters": [
                "variants": [
                    "gfn": [
                        "library": [
                            "status": [
                                "notEquals": "NOT_OWNED"
                            ]
                        ]
                    ]
                ]
            ],
        ]

        if let games = try? await executeAppsQuery(query: query, variables: variables, token: token),
           !games.isEmpty {
            return games
        }
        // Fallback: fetch popular catalog games if library query is empty
        return try await searchGames(query: "", token: token, serverInfo: serverInfo)
    }

    func searchGames(query searchText: String, token: String, serverInfo: ServerInfo? = nil) async throws -> [GFNGame] {
        let info: ServerInfo
        if let serverInfo {
            info = serverInfo
        } else {
            info = await fetchServerInfo(token: token)
        }

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let gql: String
        var variables: [String: Any] = [
            "vpcId": info.vpcId,
            "locale": "en_US",
            "fetchCount": 60,
        ]

        if trimmed.isEmpty {
            gql = """
            query BrowseApps($vpcId: String!, $locale: String!, $fetchCount: Int!) {
              apps(vpcId: $vpcId, language: $locale, first: $fetchCount) {
                items {
                  id
                  title
                  images { KEY_ART GAME_BOX_ART TV_BANNER HERO_IMAGE }
                  variants {
                    id
                    appStore
                    gfn { library { status selected } }
                  }
                }
              }
            }
            """
        } else {
            gql = """
            query SearchApps($vpcId: String!, $locale: String!, $fetchCount: Int!, $searchString: String!) {
              apps(vpcId: $vpcId, language: $locale, first: $fetchCount, searchString: $searchString) {
                items {
                  id
                  title
                  images { KEY_ART GAME_BOX_ART TV_BANNER HERO_IMAGE }
                  variants {
                    id
                    appStore
                    gfn { library { status selected } }
                  }
                }
              }
            }
            """
            variables["searchString"] = trimmed
        }

        return try await executeAppsQuery(query: gql, variables: variables, token: token)
    }

    private func executeAppsQuery(query: String, variables: [String: Any], token: String) async throws -> [GFNGame] {
        var req = URLRequest(url: Self.lcarsGraphQLURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue(GFNAuthManager.playOrigin, forHTTPHeaderField: "Origin")
        req.setValue(GFNAuthManager.playReferer, forHTTPHeaderField: "Referer")
        req.setValue("GFNJWT \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(Self.lcarsClientId, forHTTPHeaderField: "nv-client-id")
        req.setValue("NATIVE", forHTTPHeaderField: "nv-client-type")
        req.setValue(Self.clientVersion, forHTTPHeaderField: "nv-client-version")
        req.setValue("NVIDIA-CLASSIC", forHTTPHeaderField: "nv-client-streamer")
        req.setValue("MACOS", forHTTPHeaderField: "nv-device-os")
        req.setValue("DESKTOP", forHTTPHeaderField: "nv-device-type")
        req.setValue("CHROME", forHTTPHeaderField: "nv-browser-type")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        let body: [String: Any] = ["query": query, "variables": variables]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw GFNClientError.apiError("GFN catalog request failed: \(String(text.prefix(200)))")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any],
              let appsObj = dataObj["apps"] as? [String: Any],
              let items = appsObj["items"] as? [[String: Any]] else {
            return []
        }

        var results: [GFNGame] = []
        var seen = Set<String>()
        for item in items {
            guard let id = item["id"] as? String,
                  let title = item["title"] as? String,
                  !seen.contains(id) else { continue }
            seen.insert(id)

            let images = item["images"] as? [String: Any]
            let imageStr = (images?["TV_BANNER"] as? String)
                ?? (images?["HERO_IMAGE"] as? String)
                ?? (images?["KEY_ART"] as? String)
                ?? (images?["GAME_BOX_ART"] as? String)
            let imageURL = imageStr.flatMap { URL(string: $0) }

            var variants: [GFNGameVariant] = []
            if let rawVariants = item["variants"] as? [[String: Any]] {
                for v in rawVariants {
                    guard let vid = v["id"] as? String,
                          vid.allSatisfy(\.isNumber) else { continue }
                    let store = (v["appStore"] as? String) ?? "PC"
                    let gfn = v["gfn"] as? [String: Any]
                    let lib = gfn?["library"] as? [String: Any]
                    let libStatus = (lib?["status"] as? String) ?? ""
                    let inLib = libStatus == "IN_LIBRARY" || libStatus == "MANUAL" || (lib?["selected"] as? Bool == true)
                    variants.append(GFNGameVariant(id: vid, appStore: store, inLibrary: inLib))
                }
            }

            if !variants.isEmpty {
                results.append(GFNGame(id: id, title: title, imageURL: imageURL, variants: variants))
            }
        }
        return results
    }

    // MARK: - CloudMatch Session Lifecycle

    func createAndWaitForSession(
        appId: String,
        title: String,
        token: String,
        width: Int = 1920,
        height: Int = 1080,
        fps: Int = 60,
        onStatus: @escaping (String) -> Void
    ) async throws -> GFNCloudMatchSession {
        guard appId.allSatisfy(\.isNumber), !appId.isEmpty else {
            throw GFNClientError.invalidAppId
        }

        onStatus("Finding nearest GeForce NOW rig…")
        let serverInfo = await fetchServerInfo(token: token)
        let base = serverInfo.localRegionBase
        let clientId = UUID().uuidString.lowercased()
        let deviceId = GFNAuthManager.stableDeviceId
        let subSessionId = UUID().uuidString.lowercased()
        let tzOffsetMs = TimeZone.current.secondsFromGMT() * 1000

        let netTestId = await createNetworkTestSession(
            base: base,
            token: token,
            clientId: clientId,
            deviceId: deviceId,
            width: width,
            height: height,
            fps: fps
        )

        let clientPhysRes = "{\"horizontalPixels\":\(width),\"verticalPixels\":\(height)}"
        let requestBody: [String: Any] = [
            "sessionRequestData": [
                "appId": appId,
                "internalTitle": NSNull(),
                "availableSupportedControllers": [],
                "networkTestSessionId": netTestId ?? NSNull(),
                "parentSessionId": NSNull(),
                "clientIdentification": "GFN-PC",
                "deviceHashId": deviceId,
                "clientVersion": "30.0",
                "sdkVersion": "1.0",
                "streamerVersion": 1,
                "clientPlatformName": "windows",
                "clientRequestMonitorSettings": [
                    [
                        "monitorId": 0,
                        "positionX": 0,
                        "positionY": 0,
                        "widthInPixels": width,
                        "heightInPixels": height,
                        "framesPerSecond": fps,
                        "sdrHdrMode": 0,
                        "displayData": [:] as [String: Any],
                        "hdr10PlusGamingData": NSNull(),
                        "dpi": 0,
                    ]
                ],
                "useOps": true,
                "audioMode": 2,
                "metaData": [
                    ["key": "SubSessionId", "value": subSessionId],
                    ["key": "wssignaling", "value": "1"],
                    ["key": "GSStreamerType", "value": "WebRTC"],
                    ["key": "networkType", "value": "Unknown"],
                    ["key": "ClientImeSupport", "value": "0"],
                    ["key": "clientPhysicalResolution", "value": clientPhysRes],
                    ["key": "surroundAudioInfo", "value": "2"],
                ],
                "sdrHdrMode": 0,
                "clientDisplayHdrCapabilities": NSNull(),
                "surroundAudioInfo": 0,
                "remoteControllersBitmap": 0,
                "clientTimezoneOffset": tzOffsetMs,
                "enhancedStreamMode": 1,
                "appLaunchMode": 1,
                "secureRTSPSupported": false,
                "partnerCustomData": "",
                "accountLinked": true,
                "enablePersistingInGameSettings": false,
                "userAge": 26,
                "requestedStreamingFeatures": [
                    "reflex": false,
                    "bitDepth": 0,
                    "cloudGsync": false,
                    "enabledL4S": false,
                    "supportedHidDevices": 0,
                    "profile": 0,
                    "fallbackToLogicalResolution": false,
                    "chromaFormat": 0,
                    "prefilterMode": 0,
                    "prefilterSharpness": 0,
                    "prefilterNoiseReduction": 0,
                    "hudStreamingMode": 0,
                ],
            ] as [String: Any]
        ]

        onStatus("Requesting cloud rig for \(title)…")
        guard let createURL = URL(string: "\(base)/v2/session?keyboardLayout=en-US&languageCode=en_US") else {
            throw GFNClientError.sessionFailed("Invalid CloudMatch URL")
        }
        var createReq = URLRequest(url: createURL)
        createReq.httpMethod = "POST"
        applyCloudMatchHeaders(&createReq, token: token, clientId: clientId, deviceId: deviceId, includeOrigin: true)
        createReq.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let (createData, createResp) = try await URLSession.shared.data(for: createReq)
        guard let http = createResp as? HTTPURLResponse else {
            throw GFNClientError.sessionFailed("No HTTP response from CloudMatch")
        }
        let rawCreateText = String(data: createData, encoding: .utf8) ?? ""
        logGFN("POST \(createURL.absoluteString) -> HTTP \(http.statusCode)\n\(rawCreateText.prefix(1200))")
        guard let createJson = try? JSONSerialization.jsonObject(with: createData) as? [String: Any] else {
            throw GFNClientError.sessionFailed("HTTP \(http.statusCode): \(String(rawCreateText.prefix(240)))")
        }

        if let reqStatus = createJson["requestStatus"] as? [String: Any],
           let code = reqStatus["statusCode"] as? Int, code != 1 {
            let desc = (reqStatus["statusDescription"] as? String) ?? "Error code \(code)"
            throw GFNClientError.sessionFailed(desc)
        }

        guard let sessionObj = createJson["session"] as? [String: Any],
              let sessionId = sessionObj["sessionId"] as? String else {
            throw GFNClientError.sessionFailed("Missing sessionId in CloudMatch response")
        }

        // Check if already ready, otherwise poll
        if let ready = parseReadySession(
            json: createJson,
            appId: appId,
            streamingBaseUrl: base,
            clientId: clientId,
            deviceId: deviceId
        ) {
            return ready
        }

        var pollBase = base
        if let ctrlIp = (sessionObj["sessionControlInfo"] as? [String: Any])?["ip"] as? String,
           !ctrlIp.isEmpty {
            pollBase = "https://\(ctrlIp)"
        }
        if let ip = extractStreamingServerIp(from: sessionObj),
           base.contains("cloudmatchbeta.nvidiagrid.net"),
           !isZoneHostname(ip) {
            pollBase = "https://\(ip)"
        }
        logGFN("Polling session \(sessionId) at \(pollBase)")

        var lastLoggedStatus = -1
        for attempt in 0..<180 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try Task.checkCancellation()

            guard let pollURL = URL(string: "\(pollBase)/v2/session/\(sessionId)") else { continue }
            var pollReq = URLRequest(url: pollURL)
            pollReq.httpMethod = "GET"
            applyCloudMatchHeaders(&pollReq, token: token, clientId: clientId, deviceId: deviceId, includeOrigin: false)

            guard let (pollData, pollResp) = try? await URLSession.shared.data(for: pollReq),
                  let pollHttp = pollResp as? HTTPURLResponse else {
                continue
            }
            if !(200...299).contains(pollHttp.statusCode) {
                if attempt == 0 {
                    let errTxt = String(data: pollData, encoding: .utf8) ?? ""
                    logGFN("GET \(pollURL.absoluteString) -> HTTP \(pollHttp.statusCode) \(errTxt.prefix(400))")
                }
                continue
            }
            guard let pollJson = try? JSONSerialization.jsonObject(with: pollData) as? [String: Any],
                  let pollSession = pollJson["session"] as? [String: Any] else {
                continue
            }

            let status = (pollSession["status"] as? Int) ?? 0
            if status != lastLoggedStatus {
                lastLoggedStatus = status
                let txt = String(data: pollData, encoding: .utf8) ?? ""
                logGFN("Poll status=\(status) via \(pollBase): \(txt.prefix(800))")
            }

            // If polled via zone LB and ready with a real server IP, re-poll directly on the server IP
            if status == 2 || status == 3,
               let realIp = extractStreamingServerIp(from: pollSession),
               !realIp.isEmpty,
               !isZoneHostname(realIp),
               pollBase != "https://\(realIp)" {
                pollBase = "https://\(realIp)"
                if let directURL = URL(string: "\(pollBase)/v2/session/\(sessionId)") {
                    var directReq = URLRequest(url: directURL)
                    directReq.httpMethod = "GET"
                    applyCloudMatchHeaders(&directReq, token: token, clientId: clientId, deviceId: deviceId, includeOrigin: false)
                    if let (directData, directResp) = try? await URLSession.shared.data(for: directReq),
                       let directHttp = directResp as? HTTPURLResponse,
                       (200...299).contains(directHttp.statusCode),
                       let directJson = try? JSONSerialization.jsonObject(with: directData) as? [String: Any],
                       let ready = parseReadySession(
                           json: directJson,
                           appId: appId,
                           streamingBaseUrl: base,
                           clientId: clientId,
                           deviceId: deviceId
                       ) {
                        logGFN("Direct ready session on \(pollBase): signaling=\(ready.signalingUrl) media=\(String(describing: ready.mediaEndpoint))")
                        return ready
                    }
                }
            }

            if let ready = parseReadySession(
                json: pollJson,
                appId: appId,
                streamingBaseUrl: base,
                clientId: clientId,
                deviceId: deviceId
            ) {
                logGFN("Ready session on \(pollBase): signaling=\(ready.signalingUrl) media=\(String(describing: ready.mediaEndpoint))")
                return ready
            }

            if let seat = pollSession["seatSetupInfo"] as? [String: Any],
               let qPos = seat["queuePosition"] as? Int, qPos > 0 {
                onStatus("In GeForce NOW queue: #\(qPos)…")
            } else if status == 1 {
                onStatus("Allocating GeForce NOW rig…")
            } else if status > 3 && status != 6 {
                let errCode = (pollSession["errorCode"] as? Int) ?? status
                throw GFNClientError.sessionFailed("Rig setup failed (status \(errCode))")
            }
        }

        throw GFNClientError.sessionFailed("Timed out waiting for GeForce NOW rig")
    }

    func stopSession(_ session: GFNCloudMatchSession, token: String) async {
        guard let url = URL(string: "\(session.pollBaseUrl)/v2/session/\(session.sessionId)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        applyCloudMatchHeaders(&req, token: token, clientId: session.clientId, deviceId: session.deviceId, includeOrigin: false)
        _ = try? await URLSession.shared.data(for: req)
    }

    private func createNetworkTestSession(
        base: String,
        token: String,
        clientId: String,
        deviceId: String,
        width: Int,
        height: Int,
        fps: Int
    ) async -> String? {
        guard let url = URL(string: "\(base)/v2/nettestsession") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        applyCloudMatchHeaders(&req, token: token, clientId: clientId, deviceId: deviceId, includeOrigin: true)
        let body: [String: Any] = [
            "netTestRequestData": [
                "clientPlatformName": "windows",
                "netTestProfile": [
                    "widthInPixels": width,
                    "heightInPixels": height,
                    "framesPerSecond": fps,
                ],
            ]
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let netTest = json["netTestSession"] as? [String: Any],
              let sid = netTest["sessionId"] as? String, !sid.isEmpty else {
            return nil
        }
        return sid
    }

    func logGFN(_ line: String) {
        let logURL = PlaybitsStorage.fileURL("gfn.log")
        let entry = "[\(ISO8601DateFormatter().string(from: Date()))] \(line)\n"
        if let data = entry.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logURL.path),
               let fh = try? FileHandle(forWritingTo: logURL) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    // MARK: - Helpers

    private func parseReadySession(
        json: [String: Any],
        appId: String,
        streamingBaseUrl: String,
        clientId: String,
        deviceId: String
    ) -> GFNCloudMatchSession? {
        guard let sessionObj = json["session"] as? [String: Any],
              let sessionId = sessionObj["sessionId"] as? String,
              let status = sessionObj["status"] as? Int,
              status == 2 || status == 3 else {
            return nil
        }

        let serverIp = extractStreamingServerIp(from: sessionObj) ?? ""
        guard !serverIp.isEmpty else { return nil }

        let connections = (sessionObj["connectionInfo"] as? [[String: Any]]) ?? []
        let sigConn = connections.first(where: { ($0["usage"] as? Int) == 14 })
        let resourcePath = (sigConn?["resourcePath"] as? String) ?? ""
        let (signalingUrl, sigHost) = buildSignalingURL(raw: resourcePath, serverIp: serverIp)
        let signalingServer = sigHost ?? serverIp

        let mediaEndpoint = resolveMediaEndpoint(connections: connections, serverIp: serverIp)

        var iceServers: [GFNIceServer] = []
        if let iceConfig = sessionObj["iceServerConfiguration"] as? [String: Any],
           let rawIce = iceConfig["iceServers"] as? [[String: Any]] {
            for entry in rawIce {
                let urls: [String]
                if let arr = entry["urls"] as? [String] {
                    urls = arr
                } else if let single = entry["urls"] as? String {
                    urls = [single]
                } else {
                    continue
                }
                if !urls.isEmpty {
                    iceServers.append(GFNIceServer(
                        urls: urls,
                        username: entry["username"] as? String,
                        credential: entry["credential"] as? String
                    ))
                }
            }
        }
        if iceServers.isEmpty {
            iceServers = [
                GFNIceServer(urls: ["stun:s1.stun.gamestream.nvidia.com:19308"], username: nil, credential: nil),
                GFNIceServer(urls: ["stun:stun.l.google.com:19302"], username: nil, credential: nil),
            ]
        }

        var pollBase = streamingBaseUrl
        if streamingBaseUrl.contains("cloudmatchbeta.nvidiagrid.net"), !isZoneHostname(serverIp) {
            pollBase = "https://\(serverIp)"
        }

        return GFNCloudMatchSession(
            sessionId: sessionId,
            appId: appId,
            streamingBaseUrl: streamingBaseUrl,
            pollBaseUrl: pollBase,
            serverIp: serverIp,
            signalingServer: signalingServer,
            signalingUrl: signalingUrl,
            gpuType: sessionObj["gpuType"] as? String,
            iceServers: iceServers,
            mediaEndpoint: mediaEndpoint,
            clientId: clientId,
            deviceId: deviceId
        )
    }

    private func extractStreamingServerIp(from session: [String: Any]) -> String? {
        let connections = (session["connectionInfo"] as? [[String: Any]]) ?? []
        if let sig = connections.first(where: { ($0["usage"] as? Int) == 14 }) {
            if let ip = sig["ip"] as? String, !ip.isEmpty { return ip }
            if let ips = sig["ip"] as? [String], let first = ips.first, !first.isEmpty { return first }
            if let path = sig["resourcePath"] as? String, let host = extractHost(from: path) { return host }
        }
        if let ctrl = session["sessionControlInfo"] as? [String: Any] {
            if let ip = ctrl["ip"] as? String, !ip.isEmpty { return ip }
            if let ips = ctrl["ip"] as? [String], let first = ips.first, !first.isEmpty { return first }
        }
        return nil
    }

    private func resolveMediaEndpoint(connections: [[String: Any]], serverIp: String) -> GFNMediaEndpoint? {
        func parse(_ conn: [String: Any], fallbackIp: String? = nil) -> GFNMediaEndpoint? {
            let usage = (conn["usage"] as? Int) ?? 0
            let ip: String? = (conn["ip"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (conn["ip"] as? [String])?.first
                ?? (conn["resourcePath"] as? String).flatMap { extractHost(from: $0) }
                ?? fallbackIp
            var port = (conn["port"] as? Int) ?? 0
            if port <= 0, let path = conn["resourcePath"] as? String,
               let url = URL(string: path.replacingOccurrences(of: "rtsps://", with: "https://").replacingOccurrences(of: "rtsp://", with: "http://")),
               let p = url.port {
                port = p
            }
            guard let ip, !ip.isEmpty, port > 0 else { return nil }
            return GFNMediaEndpoint(ip: ip, port: port, usage: usage)
        }

        if let c = connections.first(where: { ($0["usage"] as? Int) == 2 }), let ep = parse(c) { return ep }
        if let c = connections.first(where: { ($0["usage"] as? Int) == 17 }), let ep = parse(c) { return ep }
        let usage14 = connections
            .filter { ($0["usage"] as? Int) == 14 }
            .sorted { (($0["port"] as? Int) ?? 0) > (($1["port"] as? Int) ?? 0) }
        for c in usage14 {
            if let ep = parse(c, fallbackIp: serverIp) { return ep }
        }
        return nil
    }

    private func buildSignalingURL(raw: String, serverIp: String) -> (String, String?) {
        if raw.hasPrefix("rtsps://") || raw.hasPrefix("rtsp://") {
            let stripped = raw.hasPrefix("rtsps://") ? String(raw.dropFirst(8)) : String(raw.dropFirst(7))
            let host = stripped.split(separator: ":").first.map(String.init)?.split(separator: "/").first.map(String.init)
            if let host, !host.isEmpty, !host.hasPrefix(".") {
                return ("wss://\(host)/nvst/", host)
            }
            return ("wss://\(serverIp):443/nvst/", nil)
        }
        if raw.hasPrefix("wss://") {
            let host = String(raw.dropFirst(6)).split(separator: "/").first.map(String.init)
            return (raw, host)
        }
        if raw.hasPrefix("/") {
            return ("wss://\(serverIp):443\(raw)", nil)
        }
        return ("wss://\(serverIp):443/nvst/", nil)
    }

    private func extractHost(from urlString: String) -> String? {
        let normalized = urlString
            .replacingOccurrences(of: "rtsps://", with: "https://")
            .replacingOccurrences(of: "rtsp://", with: "http://")
        return URL(string: normalized)?.host
    }

    private func isZoneHostname(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "cloudmatchbeta.nvidiagrid.net"
            || lower.hasSuffix(".cloudmatchbeta.nvidiagrid.net")
            || lower == "cloudmatch.nvidiagrid.net"
            || lower.hasSuffix(".cloudmatch.nvidiagrid.net")
    }

    private func applyCloudMatchHeaders(
        _ req: inout URLRequest,
        token: String,
        clientId: String,
        deviceId: String,
        includeOrigin: Bool
    ) {
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("GFNJWT \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("CHROME", forHTTPHeaderField: "nv-browser-type")
        req.setValue(clientId, forHTTPHeaderField: "nv-client-id")
        req.setValue("WEBRTC", forHTTPHeaderField: "nv-client-streamer")
        req.setValue("BROWSER", forHTTPHeaderField: "nv-client-type")
        req.setValue(Self.clientVersion, forHTTPHeaderField: "nv-client-version")
        req.setValue("UNKNOWN", forHTTPHeaderField: "nv-device-make")
        req.setValue("UNKNOWN", forHTTPHeaderField: "nv-device-model")
        req.setValue("MACOS", forHTTPHeaderField: "nv-device-os")
        req.setValue("DESKTOP", forHTTPHeaderField: "nv-device-type")
        req.setValue(deviceId, forHTTPHeaderField: "x-device-id")
        if includeOrigin {
            req.setValue(GFNAuthManager.playOrigin, forHTTPHeaderField: "Origin")
            req.setValue(GFNAuthManager.playReferer, forHTTPHeaderField: "Referer")
        }
    }
}
