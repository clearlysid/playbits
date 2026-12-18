#if os(iOS)
import AVFoundation
#endif
import CoreVideo
import Foundation
import WebRTC

/// Native WebRTC session for Xbox Remote Play (xHome).
/// Uses Apple VideoToolbox hardware decoding (via WebRTC's RTCDefaultVideoDecoderFactory)
/// and delivers zero-copy CVPixelBuffers directly to Playbits' Metal/MetalFX renderer.
final class XboxWebRTCSession: NSObject, StreamSession {
    let console: StreamConsole

    var onVideoFrame: ((CVPixelBuffer) -> Void)?
    var onStateChange: ((StreamConnectionState) -> Void)?
    var onStatsUpdate: ((StreamStats) -> Void)?
    var onRumble: ((RumbleEvent) -> Void)?
    var onTriggerEffects: ((TriggerEffectCommand) -> Void)?
    var onLEDColor: ((ControllerLEDColor) -> Void)?
    var onHapticAudio: ((HapticAudioFrame) -> Void)?

    private let serverId: String
    private let signaling: XboxSignalingClient
    private let workQueue = DispatchQueue(label: "com.playbits.xbox.session", qos: .userInteractive)

    private static let factory: RTCPeerConnectionFactory = {
        #if os(iOS)
        let audioConfig = RTCAudioSessionConfiguration.webRTC()
        audioConfig.category = AVAudioSession.Category.playback.rawValue
        audioConfig.categoryOptions = [.mixWithOthers]
        audioConfig.mode = AVAudioSession.Mode.default.rawValue
        RTCAudioSessionConfiguration.setWebRTC(audioConfig)
        #endif
        RTCInitializeSSL()
        let encoderFactory = RTCDefaultVideoEncoderFactory()
        let decoderFactory = RTCDefaultVideoDecoderFactory()
        return RTCPeerConnectionFactory(encoderFactory: encoderFactory, decoderFactory: decoderFactory)
    }()

    private var peerConnection: RTCPeerConnection?
    private var controlChannel: RTCDataChannel?
    private var inputChannel: RTCDataChannel?
    private var messageChannel: RTCDataChannel?
    private var chatChannel: RTCDataChannel?
    private var remoteVideoTrack: RTCVideoTrack?

    private var localCandidates: [RTCIceCandidate] = []
    private var sessionPath: String?
    private var connectTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var inputTimer: DispatchSourceTimer?

    private var inputSequence: UInt32 = 0
    private var latestGamepadState = GamepadState.neutral
    private var lastSentGamepadState = GamepadState.neutral
    private var hasAuthorized = false
    private var isStopped = false

    private var frameCounter = 0
    private var lastFpsSample = CACurrentMediaTime()
    private var measuredFps: Double = 0

    init(console: StreamConsole, serverId: String? = nil, signaling: XboxSignalingClient) {
        self.console = console
        self.serverId = serverId ?? console.id
        self.signaling = signaling
        super.init()
    }

    func start() {
        isStopped = false
        guard !signaling.accountId.isEmpty, signaling.auth.account(forAccountId: signaling.accountId) != nil else {
            emitState(.failed("Sign in to the Xbox account that owns \(console.name)"))
            return
        }
        emitState(.connecting("Requesting Xbox session…"))

        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let startResponse = try await self.signaling.startHomeSession(serverId: self.serverId)
                self.sessionPath = startResponse.sessionPath
                self.emitState(.connecting("Waking console & provisioning…"))

                var sentMSAL = false
                for _ in 0..<60 {
                    try Task.checkCancellation()
                    let stateDTO = try await self.signaling.fetchSessionState(sessionPath: startResponse.sessionPath)
                    let state = stateDTO.state
                    if state == "ReadyToConnect" && !sentMSAL {
                        sentMSAL = true
                        self.emitState(.connecting("Authenticating with console…"))
                        let msalToken = try await self.signaling.fetchMSALToken()
                        try await self.signaling.sendMSALConnect(sessionPath: startResponse.sessionPath, userToken: msalToken)
                    } else if state == "Provisioned" {
                        break
                    } else if state == "Failed" {
                        let code = stateDTO.errorDetails?.code ?? "Unknown"
                        let msg = stateDTO.errorDetails?.message ?? "Console provisioning failed"
                        throw XboxSignalingError.httpError(500, "Provisioning failed (\(code)): \(msg)")
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }

                self.emitState(.connecting("Negotiating WebRTC…"))
                try await self.setupPeerConnectionAndNegotiate(sessionPath: startResponse.sessionPath)
                self.startKeepaliveLoop(sessionPath: startResponse.sessionPath)
                self.startStatsLoop()
            } catch is CancellationError {
                // Normal cancellation on stop()
            } catch {
                self.emitState(.failed(error.localizedDescription))
            }
        }
    }

    func stop() {
        isStopped = true
        connectTask?.cancel()
        keepaliveTask?.cancel()
        statsTask?.cancel()
        inputTimer?.cancel()
        inputTimer = nil

        workQueue.async { [weak self] in
            guard let self else { return }
            self.remoteVideoTrack?.remove(self)
            self.remoteVideoTrack = nil
            self.controlChannel?.close()
            self.inputChannel?.close()
            self.messageChannel?.close()
            self.chatChannel?.close()
            self.peerConnection?.close()
            self.peerConnection = nil
        }

        emitState(.idle)
    }

    func updateGamepadState(_ state: GamepadState) {
        workQueue.async { [weak self] in
            guard let self else { return }
            let changed = (state != self.latestGamepadState)
            self.latestGamepadState = state
            if changed {
                self.sendGamepadPacketIfReady(force: true)
            }
        }
    }

    // MARK: - WebRTC Setup & Negotiation

    private func setupPeerConnectionAndNegotiate(sessionPath: String) async throws {
        let config = RTCConfiguration()
        config.iceServers = [
            RTCIceServer(urlStrings: [
                "stun:stun.l.google.com:19302",
                "stun:stun1.l.google.com:19302",
                "stun:stun.cloudflare.com:3478",
            ]),
        ]
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherContinually

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw XboxSignalingError.httpError(500, "Failed to create RTCPeerConnection")
        }
        self.peerConnection = pc

        // Audio & Video transceivers (matches Xbox xHome SDP order: audio mid=0, video mid=1)
        let audioInit = RTCRtpTransceiverInit()
        audioInit.direction = .sendRecv
        pc.addTransceiver(of: .audio, init: audioInit)

        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .recvOnly
        pc.addTransceiver(of: .video, init: videoInit)

        // Create the 4 Xbox data channels
        self.chatChannel = createChannel(pc: pc, label: "chat", protocolName: "chatV1", ordered: true)
        self.controlChannel = createChannel(pc: pc, label: "control", protocolName: "controlV1", ordered: true)
        self.inputChannel = createChannel(pc: pc, label: "input", protocolName: "1.0", ordered: true)
        self.messageChannel = createChannel(pc: pc, label: "message", protocolName: "messageV1", ordered: true)

        let offerConstraints = RTCMediaConstraints(
            mandatoryConstraints: [
                "OfferToReceiveAudio": "true",
                "OfferToReceiveVideo": "true",
            ],
            optionalConstraints: nil
        )

        let rawOffer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.offer(for: offerConstraints) { sdp, error in
                if let error { cont.resume(throwing: error) }
                else if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: XboxSignalingError.decodingError("Nil SDP offer")) }
            }
        }

        // Enable stereo Opus in local SDP
        let modifiedSdp = rawOffer.sdp.replacingOccurrences(
            of: "useinbandfec=1",
            with: "useinbandfec=1; stereo=1"
        )
        let localOffer = RTCSessionDescription(type: .offer, sdp: modifiedSdp)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(localOffer) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }

        let remoteSdpString = try await signaling.exchangeSDP(sessionPath: sessionPath, sdp: localOffer.sdp)
        let remoteAnswer = RTCSessionDescription(type: .answer, sdp: remoteSdpString)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(remoteAnswer) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }

        // Give STUN a brief moment to gather public IPv4 srflx candidates
        try await Task.sleep(nanoseconds: 400_000_000)

        let candidateStrings: [String] = workQueue.sync {
            localCandidates.compactMap { c in
                let obj: [String: Any] = [
                    "candidate": c.sdp,
                    "sdpMid": c.sdpMid ?? "",
                    "sdpMLineIndex": c.sdpMLineIndex,
                ]
                guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
                return String(data: data, encoding: .utf8)
            }
        }

        let remoteCandidates = try await signaling.exchangeICE(sessionPath: sessionPath, candidates: candidateStrings)
        for remote in remoteCandidates {
            if remote.candidate == "a=end-of-candidates" { continue }
            let parts = remote.candidate.split(separator: " ").map(String.init)
            var candidateLine = remote.candidate

            if parts.count > 4, parts[4].lowercased().hasPrefix("2001"), let teredo = XboxTeredo(ipv6Address: parts[4]) {
                let directMapped = RTCIceCandidate(
                    sdp: "a=candidate:11 1 UDP 2130706431 \(teredo.ipv4Address) \(teredo.ipv4Port) typ host",
                    sdpMLineIndex: remote.sdpMLineIndex ?? 0,
                    sdpMid: remote.sdpMid
                )
                let direct9002 = RTCIceCandidate(
                    sdp: "a=candidate:10 1 UDP 2130706430 \(teredo.ipv4Address) 9002 typ host",
                    sdpMLineIndex: remote.sdpMLineIndex ?? 0,
                    sdpMid: remote.sdpMid
                )
                try? await pc.add(directMapped)
                try? await pc.add(direct9002)

                // Demote Teredo IPv6 relay so direct IPv4 P2P always wins
                var demoted = parts
                demoted[3] = "1"
                candidateLine = demoted.joined(separator: " ")
            }

            let candidate = RTCIceCandidate(
                sdp: candidateLine,
                sdpMLineIndex: remote.sdpMLineIndex ?? 0,
                sdpMid: remote.sdpMid
            )
            try? await pc.add(candidate)
        }
    }

    private func createChannel(pc: RTCPeerConnection, label: String, protocolName: String, ordered: Bool) -> RTCDataChannel? {
        let cfg = RTCDataChannelConfiguration()
        cfg.isOrdered = ordered
        cfg.protocol = protocolName
        let channel = pc.dataChannel(forLabel: label, configuration: cfg)
        channel?.delegate = self
        return channel
    }

    // MARK: - Xbox Data Channel Protocol

    private func sendMessageHandshake() {
        let payload: [String: Any] = [
            "type": "Handshake",
            "version": "messageV1",
            "id": UUID().uuidString.lowercased(),
            "cv": "0",
        ]
        sendJSON(payload, on: messageChannel)
    }

    private func completeHandshakeAndStartInput() {
        guard !hasAuthorized else { return }
        hasAuthorized = true

        // 1. Control authorization + gamepad attach
        sendJSON([
            "message": "authorizationRequest",
            "accessKey": "4BDB3609-C1F1-4195-9B37-FEFF45DA8B8E",
        ], on: controlChannel)
        sendGamepadStateChange(index: 0, wasAdded: true)

        // 2. Input metadata handshake
        let metaPacket = XboxInputPacket.makeClientMetadata(sequence: nextInputSequence())
        inputChannel?.sendData(RTCDataBuffer(data: metaPacket, isBinary: true))

        // 3. Display & system UI config on message channel
        sendMessageTarget("/streaming/systemUi/configuration", content: [
            "version": [0, 2, 0],
            "systemUis": [],
        ])
        sendMessageTarget("/streaming/properties/clientappinstallidchanged", content: [
            "clientAppInstallId": UUID().uuidString.lowercased(),
        ])
        sendMessageTarget("/streaming/characteristics/orientationchanged", content: [
            "orientation": 0,
        ])
        sendMessageTarget("/streaming/characteristics/touchinputenabledchanged", content: [
            "touchInputEnabled": false,
        ])
        sendMessageTarget("/streaming/characteristics/clientdevicecapabilities", content: [:])
        sendMessageTarget("/streaming/characteristics/dimensionschanged", content: [
            "horizontal": 1920,
            "vertical": 1080,
            "preferredWidth": 1920,
            "preferredHeight": 1080,
            "safeAreaLeft": 0,
            "safeAreaTop": 0,
            "safeAreaRight": 1920,
            "safeAreaBottom": 1080,
            "supportsCustomResolution": true,
        ])

        // 4. Start 125Hz (8ms) gamepad loop
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.sendGamepadPacketIfReady(force: false)
        }
        timer.resume()
        self.inputTimer = timer
    }

    private func sendGamepadStateChange(index: Int, wasAdded: Bool) {
        sendJSON([
            "message": "gamepadChanged",
            "gamepadIndex": index,
            "wasAdded": wasAdded,
        ], on: controlChannel)
    }

    private func sendGamepadPacketIfReady(force: Bool) {
        guard let inputChannel, inputChannel.readyState == .open else { return }
        let state = latestGamepadState
        if !force && state == .neutral && lastSentGamepadState == .neutral {
            return
        }
        let packet = XboxInputPacket.makeGamepadFrame(sequence: nextInputSequence(), gamepadIndex: 0, state: state)
        inputChannel.sendData(RTCDataBuffer(data: packet, isBinary: true))
        lastSentGamepadState = state
    }

    private func nextInputSequence() -> UInt32 {
        inputSequence &+= 1
        return inputSequence
    }

    private func sendMessageTarget(_ target: String, content: [String: Any]) {
        guard
            let contentData = try? JSONSerialization.data(withJSONObject: content),
            let contentString = String(data: contentData, encoding: .utf8)
        else { return }

        sendJSON([
            "type": "Message",
            "content": contentString,
            "id": UUID().uuidString.lowercased(),
            "target": target,
            "cv": "",
        ], on: messageChannel)
    }

    private func sendJSON(_ object: [String: Any], on channel: RTCDataChannel?) {
        guard
            let channel,
            channel.readyState == .open,
            let data = try? JSONSerialization.data(withJSONObject: object)
        else { return }
        channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    // MARK: - Keepalive & Stats

    private func startKeepaliveLoop(sessionPath: String) {
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, !self.isStopped else { return }
                _ = try? await self.signaling.sendKeepalive(sessionPath: sessionPath)
            }
        }
    }

    private func startStatsLoop() {
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !self.isStopped, let pc = self.peerConnection else { return }
                pc.statistics { [weak self] report in
                    guard let self else { return }
                    var stats = StreamStats()
                    stats.fps = self.measuredFps

                    var remoteCandidatesById: [String: String] = [:]
                    for (_, stat) in report.statistics {
                        if stat.type == "remote-candidate" {
                            let ip = (stat.values["ip"] as? String) ?? (stat.values["address"] as? String) ?? ""
                            let port = stat.values["port"].map { "\($0)" } ?? ""
                            remoteCandidatesById[stat.id] = "\(ip):\(port)"
                        }
                    }

                    for (_, stat) in report.statistics {
                        if stat.type == "candidate-pair", (stat.values["nominated"] as? Bool) == true || (stat.values["state"] as? String) == "succeeded" {
                            if let rtt = stat.values["currentRoundTripTime"] as? Double {
                                stats.rttMs = rtt * 1000.0
                            }
                            if let remoteId = stat.values["remoteCandidateId"] as? String, let addr = remoteCandidatesById[remoteId] {
                                stats.remoteAddress = addr
                            }
                        } else if stat.type == "inbound-rtp", (stat.values["kind"] as? String) == "video" {
                            if let w = stat.values["frameWidth"] as? Int { stats.width = w }
                            if let h = stat.values["frameHeight"] as? Int { stats.height = h }
                            if let fps = stat.values["framesPerSecond"] as? Double, fps > 0 { stats.fps = fps }
                            stats.codec = "H.264 (VideoToolbox)"
                        }
                    }

                    DispatchQueue.main.async {
                        self.onStatsUpdate?(stats)
                    }
                }
            }
        }
    }

    private func emitState(_ state: StreamConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?(state)
        }
    }
}

// MARK: - RTCPeerConnectionDelegate

extension XboxWebRTCSession: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if let track = stream.videoTracks.first {
            attachVideoTrack(track)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        if let track = transceiver.receiver.track as? RTCVideoTrack {
            attachVideoTrack(track)
        }
    }

    private func attachVideoTrack(_ track: RTCVideoTrack) {
        workQueue.async { [weak self] in
            guard let self else { return }
            if self.remoteVideoTrack === track { return }
            self.remoteVideoTrack?.remove(self)
            self.remoteVideoTrack = track
            track.add(self)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        switch newState {
        case .connected, .completed:
            emitState(.connected)
        case .failed:
            emitState(.failed("ICE connection failed"))
        case .disconnected:
            emitState(.connecting("Reconnecting…"))
        default:
            break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        workQueue.async { [weak self] in
            self?.localCandidates.append(candidate)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

// MARK: - RTCDataChannelDelegate

extension XboxWebRTCSession: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.label == "message", dataChannel.readyState == .open {
            sendMessageHandshake()
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if dataChannel.label == "message", !buffer.isBinary {
            guard
                let json = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
                let type = json["type"] as? String
            else { return }

            if type == "HandshakeAck" {
                workQueue.async { [weak self] in
                    self?.completeHandshakeAndStartInput()
                }
            }
        } else if dataChannel.label == "input", buffer.isBinary {
            if let rumble = XboxInputPacket.parseVibration(from: buffer.data) {
                DispatchQueue.main.async { [weak self] in
                    self?.onRumble?(rumble)
                }
            }
        }
    }
}

// MARK: - RTCVideoRenderer (Zero-Copy VideoToolbox CVPixelBuffer -> Metal)

extension XboxWebRTCSession: RTCVideoRenderer {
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

        if let cvBuffer = frame.buffer as? RTCCVPixelBuffer {
            onVideoFrame?(cvBuffer.pixelBuffer)
        }
    }
}
