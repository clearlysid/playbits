#if os(iOS)
import AVFoundation
#endif
import CoreVideo
import Foundation
import QuartzCore
import WebRTC

/// Native WebRTC streaming session for NVIDIA GeForce NOW (CloudMatch + NVST WebSocket signaling).
/// Delivers zero-copy VideoToolbox CVPixelBuffers straight into Playbits' Metal/MetalFX renderer.
final class GFNWebRTCSession: NSObject, StreamSession {
    let console: StreamConsole
    let game: GFNGame

    var onVideoFrame: ((CVPixelBuffer) -> Void)?
    var onStateChange: ((StreamConnectionState) -> Void)?
    var onStatsUpdate: ((StreamStats) -> Void)?
    var onRumble: ((RumbleEvent) -> Void)?
    var onTriggerEffects: ((TriggerEffectCommand) -> Void)?
    var onLEDColor: ((ControllerLEDColor) -> Void)?
    var onHapticAudio: ((HapticAudioFrame) -> Void)?

    private let workQueue = DispatchQueue(label: "com.playbits.gfn.session", qos: .userInteractive)
    private let inputEncoder = GFNInputEncoder()

    private static let factory: RTCPeerConnectionFactory = {
        #if os(iOS)
        let audioConfig = RTCAudioSessionConfiguration.webRTC()
        audioConfig.category = AVAudioSession.Category.playback.rawValue
        audioConfig.categoryOptions = [.mixWithOthers]
        audioConfig.mode = AVAudioSession.Mode.default.rawValue
        RTCAudioSessionConfiguration.setWebRTC(audioConfig)
        #endif
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
    }()

    private var connectTask: Task<Void, Never>?
    private var cloudMatchSession: GFNCloudMatchSession?
    private var gfnJwt: String?

    // NVST WebSocket signaling
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var wsHeartbeatTimer: DispatchSourceTimer?
    private var peerName = "peer-\(UInt32.random(in: 100_000...999_999_999))"
    private var localPeerId = 0
    private var remotePeerId = 1
    private var ackCounter = 0

    // WebRTC
    private var peerConnection: RTCPeerConnection?
    private var reliableInputChannel: RTCDataChannel?
    private var partiallyReliableInputChannel: RTCDataChannel?
    private var remoteVideoTrack: RTCVideoTrack?
    private var queuedRemoteCandidates: [RTCIceCandidate] = []
    private var queuedLocalCandidates: [RTCIceCandidate] = []
    private var remoteDescriptionSet = false
    private var answerSent = false
    private var inputReady = false

    // Timers & stats
    private var inputHeartbeatTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var isStopped = false
    private var lastFpsSample: CFTimeInterval = CACurrentMediaTime()
    private var frameCounter = 0
    private var measuredFps: Double = 0
    private var lastWidth = 0
    private var lastHeight = 0
    private var loggedFirstFrame = false

    private let streamWidth = 1920
    private let streamHeight = 1080
    private let streamFps = 60
    private let maxBitrateKbps = 50_000

    private let accountId: String

    init(console: StreamConsole, game: GFNGame, accountId: String) {
        self.console = console
        self.game = game
        self.accountId = accountId
        super.init()
    }

    func start() {
        isStopped = false
        guard !accountId.isEmpty, GFNAuthManager.shared.account(forAccountId: accountId) != nil else {
            emitState(.failed("Sign in to the GeForce NOW account to launch \(game.title)"))
            return
        }
        emitState(.connecting("Authenticating with NVIDIA…"))

        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let jwt = try await GFNAuthManager.shared.validGfnJwt(forAccountId: self.accountId)
                guard !Task.isCancelled, !self.isStopped else { return }
                self.gfnJwt = jwt

                guard let appId = self.game.launchAppId else {
                    throw GFNClientError.invalidAppId
                }

                let session = try await GFNClient.shared.createAndWaitForSession(
                    appId: appId,
                    title: self.game.title,
                    token: jwt,
                    width: self.streamWidth,
                    height: self.streamHeight,
                    fps: self.streamFps,
                    onStatus: { [weak self] step in
                        self?.emitState(.connecting(step))
                    }
                )
                guard !Task.isCancelled, !self.isStopped else {
                    await GFNClient.shared.stopSession(session, token: jwt)
                    return
                }
                self.cloudMatchSession = session
                let rigLabel = session.gpuType.map { " (\($0))" } ?? ""
                self.emitState(.connecting("Connecting to GeForce NOW rig\(rigLabel)…"))

                self.workQueue.async {
                    self.connectSignalingWebSocket(session: session)
                }
            } catch is CancellationError {
                return
            } catch {
                if !self.isStopped {
                    self.emitState(.failed(error.localizedDescription))
                }
            }
        }
    }

    func stop() {
        isStopped = true
        connectTask?.cancel()
        connectTask = nil

        let sessionToStop = cloudMatchSession
        let jwt = gfnJwt
        cloudMatchSession = nil

        workQueue.async { [weak self] in
            guard let self else { return }
            self.wsHeartbeatTimer?.cancel()
            self.wsHeartbeatTimer = nil
            self.inputHeartbeatTimer?.cancel()
            self.inputHeartbeatTimer = nil
            self.statsTimer?.cancel()
            self.statsTimer = nil

            self.wsTask?.cancel(with: .normalClosure, reason: nil)
            self.wsTask = nil
            self.wsSession?.invalidateAndCancel()
            self.wsSession = nil

            self.remoteVideoTrack?.remove(self)
            self.remoteVideoTrack = nil
            self.reliableInputChannel?.close()
            self.reliableInputChannel = nil
            self.partiallyReliableInputChannel?.close()
            self.partiallyReliableInputChannel = nil
            self.peerConnection?.close()
            self.peerConnection = nil
            self.inputReady = false
        }

        if let sessionToStop, let jwt {
            Task.detached {
                await GFNClient.shared.stopSession(sessionToStop, token: jwt)
            }
        }
    }

    func updateGamepadState(_ state: GamepadState) {
        workQueue.async { [weak self] in
            guard let self, !self.isStopped, self.inputReady else { return }
            let usePR = self.partiallyReliableInputChannel?.readyState == .open
            let packet = self.inputEncoder.encodeGamepadState(state, controllerId: 0, usePartiallyReliable: usePR)
            let buffer = RTCDataBuffer(data: packet, isBinary: true)
            if usePR, let pr = self.partiallyReliableInputChannel {
                pr.sendData(buffer)
            } else if let rel = self.reliableInputChannel, rel.readyState == .open {
                rel.sendData(buffer)
            }
        }
    }

    // MARK: - NVST WebSocket Signaling

    private func connectSignalingWebSocket(session: GFNCloudMatchSession) {
        let baseStr = session.signalingUrl.hasSuffix("/") ? session.signalingUrl : "\(session.signalingUrl)/"
        guard var comps = URLComponents(string: "\(baseStr)sign_in") else {
            emitState(.failed("Invalid GeForce NOW signaling URL"))
            return
        }
        comps.scheme = "wss"
        comps.queryItems = [
            URLQueryItem(name: "peer_id", value: peerName),
            URLQueryItem(name: "version", value: "2"),
            URLQueryItem(name: "peer_role", value: "1"),
            URLQueryItem(name: "pairing_id", value: session.sessionId),
        ]
        guard let wsURL = comps.url else {
            emitState(.failed("Invalid GeForce NOW signaling URL"))
            return
        }

        let config = URLSessionConfiguration.default
        let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.wsSession = urlSession

        var req = URLRequest(url: wsURL)
        req.setValue("x-nv-sessionid.\(session.sessionId)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        req.setValue(GFNAuthManager.playOrigin, forHTTPHeaderField: "Origin")
        req.setValue(GFNClient.userAgent, forHTTPHeaderField: "User-Agent")

        GFNClient.shared.logGFN("WS connecting: \(wsURL.absoluteString)")
        let task = urlSession.webSocketTask(with: req)
        self.wsTask = task
        task.resume()
        receiveNextWebSocketMessage()
    }

    private func sendWebSocketJSON(_ obj: [String: Any]) {
        guard let wsTask,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        if obj["hb"] == nil {
            GFNClient.shared.logGFN("WS send: \(text.prefix(240))")
        }
        wsTask.send(.string(text)) { error in
            if let error {
                GFNClient.shared.logGFN("WS send error: \(error.localizedDescription)")
            }
        }
    }

    private func nextAckId() -> Int {
        ackCounter += 1
        return ackCounter
    }

    private func sendPeerInfo() {
        sendWebSocketJSON([
            "ackid": nextAckId(),
            "peer_info": [
                "browser": "Chrome",
                "browserVersion": "131",
                "connected": true,
                "id": localPeerId,
                "name": peerName,
                "peerRole": 0,
                "resolution": "\(streamWidth)x\(streamHeight)",
                "version": 2,
            ] as [String: Any],
        ])
    }

    private func startWebSocketHeartbeat() {
        wsHeartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5.0)
        timer.setEventHandler { [weak self] in
            self?.sendWebSocketJSON(["hb": 1])
        }
        timer.resume()
        wsHeartbeatTimer = timer
    }

    private func receiveNextWebSocketMessage() {
        wsTask?.receive { [weak self] result in
            guard let self, !self.isStopped else { return }
            switch result {
            case .success(let message):
                let text: String?
                switch message {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8)
                @unknown default: text = nil
                }
                if let text {
                    self.workQueue.async {
                        self.handleSignalingText(text)
                    }
                }
                self.receiveNextWebSocketMessage()
            case .failure(let error):
                GFNClient.shared.logGFN("WS receive error: \(error.localizedDescription)")
                if !self.isStopped {
                    self.emitState(.failed("Signaling disconnected: \(error.localizedDescription)"))
                }
            }
        }
    }

    private func handleSignalingText(_ text: String) {
        if !text.contains("\"hb\"") && !text.contains("\"ack\"") {
            GFNClient.shared.logGFN("WS recv: \(text.prefix(320))")
        }
        guard let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        if let peerInfo = parsed["peer_info"] as? [String: Any],
           let id = peerInfo["id"] as? Int,
           (peerInfo["name"] as? String) == peerName {
            localPeerId = id
        }

        if let ackid = parsed["ackid"] as? Int {
            let peerInfoId = (parsed["peer_info"] as? [String: Any])?["id"] as? Int
            if peerInfoId != localPeerId {
                sendWebSocketJSON(["ack": ackid])
            }
        }

        if parsed["hb"] != nil {
            sendWebSocketJSON(["hb": 1])
            return
        }

        if (parsed["error"] as? String) == "peerRemoved" {
            if !isStopped {
                emitState(.failed("GeForce NOW session ended by server."))
            }
            return
        }

        guard let peerMsg = parsed["peer_msg"] as? [String: Any],
              let msgStr = peerMsg["msg"] as? String else {
            return
        }

        if let fromId = peerMsg["from"] as? Int {
            remotePeerId = fromId
        }

        let trimmed = msgStr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "BYE" {
            if !isStopped {
                emitState(.failed("GeForce NOW session ended."))
            }
            return
        }

        guard let msgData = trimmed.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: msgData) as? [String: Any] else {
            return
        }

        if (payload["type"] as? String) == "offer", let offerSdp = payload["sdp"] as? String {
            GFNClient.shared.logGFN("WS received OFFER (\(offerSdp.count) chars)")
            handleRemoteOffer(sdp: offerSdp)
        } else if let candidateStr = payload["candidate"] as? String {
            let sdpMid = payload["sdpMid"] as? String
            let mLineIndex = Int32((payload["sdpMLineIndex"] as? Int) ?? 0)
            let rewritten = rewriteCandidateEndpoint(candidateStr, endpoint: cloudMatchSession?.mediaEndpoint)
            let ice = RTCIceCandidate(sdp: rewritten, sdpMLineIndex: mLineIndex, sdpMid: sdpMid)
            if remoteDescriptionSet, let pc = peerConnection {
                pc.add(ice) { _ in }
            } else {
                queuedRemoteCandidates.append(ice)
            }
        }
    }

    // MARK: - WebRTC PeerConnection & SDP Negotiation

    private func handleRemoteOffer(sdp rawOffer: String) {
        guard let session = cloudMatchSession else { return }
        emitState(.connecting("Negotiating WebRTC stream…"))

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually
        config.iceServers = session.iceServers.map { server in
            if let u = server.username, let c = server.credential {
                return RTCIceServer(urlStrings: server.urls, username: u, credential: c)
            }
            return RTCIceServer(urlStrings: server.urls)
        }

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            emitState(.failed("Failed to initialize WebRTC peer connection."))
            return
        }
        self.peerConnection = pc

        // Create GFN input data channels before answering
        let relCfg = RTCDataChannelConfiguration()
        relCfg.isOrdered = true
        if let rel = pc.dataChannel(forLabel: "input_channel_v1", configuration: relCfg) {
            rel.delegate = self
            self.reliableInputChannel = rel
        }

        let prCfg = RTCDataChannelConfiguration()
        prCfg.isOrdered = false
        prCfg.maxPacketLifeTime = 100
        if let pr = pc.dataChannel(forLabel: "input_channel_partially_reliable", configuration: prCfg) {
            pr.delegate = self
            self.partiallyReliableInputChannel = pr
        }

        var processedOffer = fixZeroIpCandidates(in: rawOffer, serverIp: session.serverIp)
        processedOffer = rewriteSdpCandidateEndpoints(in: processedOffer, endpoint: session.mediaEndpoint)
        processedOffer = preferHardwareVideoCodec(in: processedOffer)

        let remoteDesc = RTCSessionDescription(type: .offer, sdp: processedOffer)
        pc.setRemoteDescription(remoteDesc) { [weak self] error in
            guard let self else { return }
            self.workQueue.async {
                if let error {
                    self.emitState(.failed("Failed to set remote SDP: \(error.localizedDescription)"))
                    return
                }
                self.remoteDescriptionSet = true
                for cand in self.queuedRemoteCandidates {
                    pc.add(cand) { _ in }
                }
                self.queuedRemoteCandidates.removeAll()

                let ansConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
                pc.answer(for: ansConstraints) { [weak self] answer, error in
                    guard let self else { return }
                    self.workQueue.async {
                        if let error {
                            self.emitState(.failed("Failed to create SDP answer: \(error.localizedDescription)"))
                            return
                        }
                        guard let answer else { return }
                        let mungedSdp = self.mungeAnswerSdp(answer.sdp, maxBitrateKbps: self.maxBitrateKbps)
                        let localDesc = RTCSessionDescription(type: .answer, sdp: mungedSdp)
                        pc.setLocalDescription(localDesc) { [weak self] err in
                            guard let self else { return }
                            self.workQueue.async {
                                if let err {
                                    self.emitState(.failed("Failed to set local SDP: \(err.localizedDescription)"))
                                    return
                                }
                                let finalSdp = pc.localDescription?.sdp ?? mungedSdp
                                let creds = self.extractIceCredentials(from: finalSdp)
                                let nvstSdp = self.buildNvstSdp(credentials: creds)
                                GFNClient.shared.logGFN("WS sending ANSWER (\(finalSdp.count) chars) + nvstSdp (\(nvstSdp.count) chars)")
                                self.sendAnswer(sdp: finalSdp, nvstSdp: nvstSdp)
                                self.answerSent = true
                                for localCand in self.queuedLocalCandidates {
                                    self.sendLocalIceCandidate(localCand)
                                }
                                self.queuedLocalCandidates.removeAll()
                            }
                        }
                    }
                }
            }
        }
    }

    private func sendAnswer(sdp: String, nvstSdp: String) {
        let answerObj: [String: Any] = [
            "type": "answer",
            "sdp": sdp,
            "nvstSdp": nvstSdp,
        ]
        guard let msgData = try? JSONSerialization.data(withJSONObject: answerObj),
              let msgStr = String(data: msgData, encoding: .utf8) else { return }
        sendWebSocketJSON([
            "ackid": nextAckId(),
            "peer_msg": [
                "from": localPeerId,
                "to": remotePeerId,
                "msg": msgStr,
            ] as [String: Any],
        ])
    }

    private func sendLocalIceCandidate(_ candidate: RTCIceCandidate) {
        let parts = candidate.sdp.split(separator: " ")
        if parts.count > 2, parts[2].lowercased() == "tcp" {
            return
        }
        var payload: [String: Any] = [
            "candidate": candidate.sdp,
            "sdpMLineIndex": Int(candidate.sdpMLineIndex),
        ]
        if let mid = candidate.sdpMid {
            payload["sdpMid"] = mid
        }
        guard let msgData = try? JSONSerialization.data(withJSONObject: payload),
              let msgStr = String(data: msgData, encoding: .utf8) else { return }
        sendWebSocketJSON([
            "ackid": nextAckId(),
            "peer_msg": [
                "from": localPeerId,
                "to": remotePeerId,
                "msg": msgStr,
            ] as [String: Any],
        ])
    }

    // MARK: - Input Handshake & Heartbeat

    private func handleInputChannelMessage(_ data: Data) {
        guard data.count >= 2 else { return }
        if inputReady { return }

        let firstWord = UInt16(data[0]) | (UInt16(data[1]) << 8)
        let version: Int
        if firstWord == 526 {
            version = data.count >= 4 ? Int(UInt16(data[2]) | (UInt16(data[3]) << 8)) : 2
        } else if data[0] == 0x0e {
            version = Int(firstWord)
        } else {
            return
        }

        inputEncoder.protocolVersion = version
        inputEncoder.startSessionClock()
        inputReady = true
        startInputHeartbeat()
    }

    private func startInputHeartbeat() {
        inputHeartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.inputReady,
                  let ch = self.reliableInputChannel, ch.readyState == .open else { return }
            ch.sendData(RTCDataBuffer(data: self.inputEncoder.encodeHeartbeat(), isBinary: true))
        }
        timer.resume()
        inputHeartbeatTimer = timer
    }

    private func startStatsPolling() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, let pc = self.peerConnection else { return }
            pc.statistics { report in
                var rttMs: Double = 0
                var remoteIp = self.cloudMatchSession?.serverIp ?? "-"
                for (_, stat) in report.statistics {
                    if stat.type == "candidate-pair",
                       let state = stat.values["state"] as? String, state == "succeeded",
                       let rttSec = stat.values["currentRoundTripTime"] as? Double {
                        rttMs = rttSec * 1000.0
                    }
                    if stat.type == "remote-candidate",
                       let ip = stat.values["address"] as? String ?? stat.values["ip"] as? String {
                        remoteIp = ip
                    }
                }
                var stats = StreamStats()
                stats.width = self.lastWidth
                stats.height = self.lastHeight
                stats.fps = self.measuredFps
                stats.rttMs = rttMs
                stats.codec = "WebRTC"
                stats.remoteAddress = remoteIp
                DispatchQueue.main.async {
                    self.onStatsUpdate?(stats)
                }
            }
        }
        timer.resume()
        statsTimer = timer
    }

    // MARK: - SDP Helpers

    private func extractPublicIp(from hostOrIp: String) -> String? {
        let trimmed = hostOrIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let dotParts = trimmed.split(separator: ".")
        if dotParts.count == 4, dotParts.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            return trimmed
        }
        if let firstLabel = dotParts.first {
            let dashParts = firstLabel.split(separator: "-")
            if dashParts.count == 4, dashParts.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                return dashParts.joined(separator: ".")
            }
        }
        return nil
    }

    private func fixZeroIpCandidates(in sdp: String, serverIp: String) -> String {
        guard let ip = extractPublicIp(from: serverIp) else { return sdp }
        return sdp.replacingOccurrences(of: " 0.0.0.0 ", with: " \(ip) ")
    }

    private func rewriteCandidateEndpoint(_ line: String, endpoint: GFNMediaEndpoint?) -> String {
        guard let endpoint, (endpoint.usage == 2 || endpoint.usage == 17) else { return line }
        var parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 6 else { return line }
        parts[4] = endpoint.ip
        parts[5] = String(endpoint.port)
        return parts.joined(separator: " ")
    }

    private func rewriteSdpCandidateEndpoints(in sdp: String, endpoint: GFNMediaEndpoint?) -> String {
        guard let endpoint, (endpoint.usage == 2 || endpoint.usage == 17) else { return sdp }
        let sep = sdp.contains("\r\n") ? "\r\n" : "\n"
        return sdp.components(separatedBy: CharacterSet.newlines)
            .filter { !$0.isEmpty }
            .map { line in
                line.hasPrefix("a=candidate:") ? rewriteCandidateEndpoint(line, endpoint: endpoint) : line
            }
            .joined(separator: sep) + sep
    }

    /// Reorders `m=video` payload types to prioritize hardware-decoded VideoToolbox codecs
    /// (H265 / H264 -> zero-copy RTCCVPixelBuffer) over software-decoded AV1/VP9/VP8.
    private func preferHardwareVideoCodec(in sdp: String) -> String {
        let sep = sdp.contains("\r\n") ? "\r\n" : "\n"
        var lines = sdp.components(separatedBy: CharacterSet.newlines).filter { !$0.isEmpty }

        var h265Pts: [String] = []
        var h264Pts: [String] = []
        var auxPts: [String] = []
        var rtxApt: [String: String] = [:]

        for line in lines {
            if line.hasPrefix("a=rtpmap:") {
                let rest = String(line.dropFirst("a=rtpmap:".count))
                let parts = rest.split(separator: " ", maxSplits: 1)
                if parts.count == 2 {
                    let pt = String(parts[0])
                    let codec = parts[1].uppercased()
                    if codec.hasPrefix("H265/") || codec.hasPrefix("HEVC/") {
                        h265Pts.append(pt)
                    } else if codec.hasPrefix("H264/") {
                        h264Pts.append(pt)
                    } else if codec.hasPrefix("RED/") || codec.hasPrefix("ULPFEC/") || codec.hasPrefix("FLEXFEC") {
                        auxPts.append(pt)
                    }
                }
            } else if line.hasPrefix("a=fmtp:") && line.contains("apt=") {
                let rest = String(line.dropFirst("a=fmtp:".count))
                let parts = rest.split(separator: " ", maxSplits: 1)
                if parts.count == 2 {
                    let rtxPt = String(parts[0])
                    if let aptRange = parts[1].range(of: "apt=") {
                        let after = parts[1][aptRange.upperBound...]
                        let apt = String(after.prefix(while: { $0.isNumber }))
                        if !apt.isEmpty { rtxApt[rtxPt] = apt }
                    }
                }
            }
        }

        let preferredPrimary = h265Pts + h264Pts
        guard !preferredPrimary.isEmpty else { return sdp }

        var ordered: [String] = []
        for pt in preferredPrimary {
            ordered.append(pt)
            for (rtx, apt) in rtxApt where apt == pt {
                ordered.append(rtx)
            }
        }
        ordered.append(contentsOf: auxPts)

        for i in lines.indices {
            if lines[i].hasPrefix("m=video ") {
                let tokens = lines[i].split(separator: " ").map(String.init)
                guard tokens.count > 3 else { break }
                let header = tokens[0..<3]
                let existing = Array(tokens[3...])
                let kept = ordered.filter { existing.contains($0) }
                let remaining = existing.filter { !kept.contains($0) }
                if !kept.isEmpty {
                    lines[i] = (Array(header) + kept + remaining).joined(separator: " ")
                    GFNClient.shared.logGFN("SDP preferred video codecs: \(kept.joined(separator: ",")) (H265=\(h265Pts) H264=\(h264Pts))")
                }
                break
            }
        }
        return lines.joined(separator: sep) + sep
    }

    private func mungeAnswerSdp(_ sdp: String, maxBitrateKbps: Int) -> String {
        let sep = sdp.contains("\r\n") ? "\r\n" : "\n"
        let lines = sdp.components(separatedBy: CharacterSet.newlines).filter { !$0.isEmpty }
        var out: [String] = []
        var inVideo = false

        for line in lines {
            if line.hasPrefix("m=") {
                inVideo = line.hasPrefix("m=video")
            }
            if line.hasPrefix("a=fmtp:") && line.contains("minptime=") && !line.contains("stereo=1") {
                out.append("\(line);stereo=1;sprop-stereo=1")
                continue
            }
            out.append(line)
            if inVideo && line.hasPrefix("c=IN ") {
                out.append("b=AS:\(maxBitrateKbps)")
            }
        }
        return out.joined(separator: sep) + sep
    }

    private func extractIceCredentials(from sdp: String) -> (ufrag: String, pwd: String, fingerprint: String) {
        var ufrag = ""
        var pwd = ""
        var fingerprint = ""
        for raw in sdp.components(separatedBy: CharacterSet.newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if ufrag.isEmpty, line.hasPrefix("a=ice-ufrag:") {
                ufrag = String(line.dropFirst("a=ice-ufrag:".count))
            } else if pwd.isEmpty, line.hasPrefix("a=ice-pwd:") {
                pwd = String(line.dropFirst("a=ice-pwd:".count))
            } else if fingerprint.isEmpty, line.hasPrefix("a=fingerprint:") {
                fingerprint = String(line.dropFirst("a=fingerprint:".count))
            }
        }
        return (ufrag, pwd, fingerprint)
    }

    private func buildNvstSdp(credentials: (ufrag: String, pwd: String, fingerprint: String)) -> String {
        let maxBitrate = max(4000, maxBitrateKbps)
        let startupBitrate = max(4000, maxBitrate / 4)
        let minTargetFrameTimeUs = max(1000, (1_000_000 * 95) / (max(1, streamFps) * 100))

        let lines: [String] = [
            "v=0",
            "o=SdpTest test_id_13 14 IN IPv4 127.0.0.1",
            "s=-",
            "t=0 0",
            "a=general.icePassword:\(credentials.pwd)",
            "a=general.iceUserNameFragment:\(credentials.ufrag)",
            "a=general.dtlsFingerprint:\(credentials.fingerprint)",
            "m=video 0 RTP/AVP",
            "a=msid:fbc-video-0",
            "a=vqos.fec.rateDropWindow:10",
            "a=vqos.fec.minRequiredFecPackets:2",
            "a=vqos.drc.minRequiredBitrateCheckEnabled:1",
            "a=vqos.fec.repairMinPercent:5",
            "a=vqos.fec.repairPercent:5",
            "a=vqos.fec.repairMaxPercent:35",
            "a=vqos.dynamicStreamingMode:0",
            "a=vqos.drc.enable:0",
            "a=vqos.calculateAvgVideoStreamingBitrate:1",
            "a=vqos.dfc.enable:0",
            "a=vqos.dfc.adjustResAndFps:0",
            "a=video.dx9EnableNv12:1",
            "a=video.dx9EnableHdr:0",
            "a=vqos.qpg.enable:1",
            "a=vqos.resControl.qp.qpg.featureSetting:7",
            "a=video.framePacing.mode:2",
            "a=video.framePacing.pid.minTargetFrameTimeUs:\(minTargetFrameTimeUs)",
            "a=bwe.useOwdCongestionControl:1",
            "a=video.enableRtpNack:1",
            "a=video.packetSize:1140",
            "a=packetPacing.version:3",
            "a=packetPacing.mode:1",
            "a=packetPacing.minNumPacketsPerGroup:15",
            "a=packetPacing.enableAccurateSleep:1",
            "a=packetPacing.enableSmoothTransition:1",
            "a=packetPacing.numGroups:5",
            "a=packetPacing.maxDelayUs:1000",
            "a=packetPacing.minNumPacketsFrame:10",
            "a=video.rtpNackQueueLength:1024",
            "a=video.rtpNackQueueMaxPackets:512",
            "a=video.rtpNackMaxPacketCount:25",
            "a=vqos.resControl.cpmRtc.featureMask:0",
            "a=vqos.resControl.cpmRtc.enable:0",
            "a=vqos.resControl.cpmRtc.minResolutionPercent:100",
            "a=vqos.resControl.cpmRtc.resolutionChangeHoldonMs:999999",
            "a=video.clientViewportWd:\(streamWidth)",
            "a=video.clientViewportHt:\(streamHeight)",
            "a=video.maxFPS:\(streamFps)",
            "a=video.initialBitrateKbps:\(startupBitrate)",
            "a=video.initialPeakBitrateKbps:\(startupBitrate)",
            "a=vqos.bw.maximumBitrateKbps:\(maxBitrate)",
            "a=vqos.bw.minimumBitrateKbps:4000",
            "a=vqos.bw.peakBitrateKbps:\(maxBitrate)",
            "a=vqos.bw.serverPeakBitrateKbps:\(maxBitrate)",
            "a=vqos.bw.enableBandwidthEstimation:1",
            "a=vqos.bw.disableBitrateLimit:0",
            "a=vqos.grc.maximumBitrateKbps:\(maxBitrate)",
            "a=vqos.grc.enable:0",
            "a=video.maxNumReferenceFrames:4",
            "a=video.mapRtpTimestampsToFrames:1",
            "a=video.encoderCscMode:3",
            "a=video.dynamicRangeMode:0",
            "a=video.bitDepth:8",
            "a=video.scalingFeature1:0",
            "a=video.prefilterParams.prefilterModel:0",
            "m=audio 0 RTP/AVP",
            "a=msid:audio",
            "a=aqos.enableRedundancy:1",
            "a=aqos.redundancyLevel:2",
            "a=audio.enableDynamicAudioConfig:1",
            "a=audio.enableTimestampAudioBuffer:1",
            "m=mic 0 RTP/AVP",
            "a=msid:mic",
            "a=rtpmap:0 PCMU/8000",
            "m=application 0 RTP/AVP",
            "a=msid:input_1",
            "a=ri.partialReliableThresholdMs:100",
            "a=ri.hidDeviceMask:4294967295",
            "a=ri.enablePartiallyReliableTransferGamepad:15",
            "a=ri.enablePartiallyReliableTransferHid:4294967295",
            "a=ri.timestampsEnabled:1",
            "a=ri.useMultipleGamepads:1",
            "",
        ]
        return lines.joined(separator: "\n")
    }

    private func emitState(_ state: StreamConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }
}

// MARK: - URLSessionDelegate (accept GFN streaming blade direct-IP TLS certs)

extension GFNWebRTCSession: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        GFNClient.shared.logGFN("WS opened (protocol=\(`protocol` ?? "nil"))")
        workQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.sendPeerInfo()
            self.startWebSocketHeartbeat()
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        GFNClient.shared.logGFN("WS closed code=\(closeCode.rawValue) reason=\(reasonStr)")
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

// MARK: - RTCPeerConnectionDelegate

extension GFNWebRTCSession: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        GFNClient.shared.logGFN("WebRTC ICE state -> \(newState.rawValue)")
        if newState == .connected || newState == .completed {
            emitState(.connected)
            workQueue.async { [weak self] in
                self?.startStatsPolling()
            }
        } else if newState == .failed {
            if !isStopped {
                emitState(.failed("WebRTC ICE connection failed."))
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        workQueue.async { [weak self] in
            guard let self else { return }
            if self.answerSent {
                self.sendLocalIceCandidate(candidate)
            } else {
                self.queuedLocalCandidates.append(candidate)
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        workQueue.async { [weak self] in
            guard let self else { return }
            dataChannel.delegate = self
            if dataChannel.label == "input_channel_v1" {
                self.reliableInputChannel = dataChannel
            } else if dataChannel.label == "input_channel_partially_reliable" {
                self.partiallyReliableInputChannel = dataChannel
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        GFNClient.shared.logGFN("WebRTC didAdd track: kind=\(rtpReceiver.track?.kind ?? "nil")")
        if let videoTrack = rtpReceiver.track as? RTCVideoTrack {
            workQueue.async { [weak self] in
                guard let self else { return }
                self.remoteVideoTrack?.remove(self)
                self.remoteVideoTrack = videoTrack
                videoTrack.add(self)
            }
        }
    }
}

// MARK: - RTCDataChannelDelegate

extension GFNWebRTCSession: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if dataChannel.label == "input_channel_v1" {
            workQueue.async { [weak self] in
                self?.handleInputChannelMessage(buffer.data)
            }
        }
    }
}

// MARK: - RTCVideoRenderer (Zero-Copy VideoToolbox CVPixelBuffer -> Metal)

extension GFNWebRTCSession: RTCVideoRenderer {
    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }

        frameCounter += 1
        let now = CACurrentMediaTime()
        if now - lastFpsSample >= 1.0 {
            measuredFps = Double(frameCounter) / (now - lastFpsSample)
            frameCounter = 0
            lastFpsSample = now
        }

        if !loggedFirstFrame {
            loggedFirstFrame = true
            GFNClient.shared.logGFN("First video frame: \(frame.width)x\(frame.height) buffer=\(type(of: frame.buffer))")
        }

        if let cvBuffer = frame.buffer as? RTCCVPixelBuffer {
            let pb = cvBuffer.pixelBuffer
            lastWidth = CVPixelBufferGetWidth(pb)
            lastHeight = CVPixelBufferGetHeight(pb)
            onVideoFrame?(pb)
        }
    }
}
