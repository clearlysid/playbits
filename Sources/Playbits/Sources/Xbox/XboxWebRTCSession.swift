#if os(iOS)
import AVFoundation
#endif
import CoreVideo
import Foundation
import Network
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
    private var disconnectGraceTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var inputTimer: DispatchSourceTimer?

    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.playbits.xbox.netpath")
    private let stateLock = NSLock()
    private var isNetworkSatisfied = true
    private var lastNetworkSignature: String?
    private var networkWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var iceConnectWaiter: CheckedContinuation<Void, Error>?

    private var hasEverConnected = false
    private var isReconnecting = false
    private var peerGeneration = 0

    private var inputSequence: UInt32 = 0
    private var latestGamepadState = GamepadState.neutral
    private var lastSentGamepadState = GamepadState.neutral
    private var hasAuthorized = false
    private var isStopped = false

    var supportsInPlaceReconnect: Bool { true }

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
        hasEverConnected = false
        isReconnecting = false
        guard !signaling.accountId.isEmpty, signaling.auth.account(forAccountId: signaling.accountId) != nil else {
            emitState(.failed("Sign in to the Xbox account that owns \(console.name)"))
            return
        }
        startNetworkMonitor()
        emitState(.connecting("Requesting Xbox session…"))

        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.establishSession(isReconnect: false, allowUnexpectedStateRetry: true)
            } catch is CancellationError {
                // Normal cancellation on stop()
            } catch {
                await self.teardownSession(deleteRemoteSession: true)
                if !self.isStopped {
                    self.emitState(.failed(error.localizedDescription))
                }
            }
        }
    }

    func reconnect() {
        guard !signaling.accountId.isEmpty, signaling.auth.account(forAccountId: signaling.accountId) != nil else {
            emitState(.failed("Sign in to the Xbox account that owns \(console.name)"))
            return
        }
        isStopped = false
        startNetworkMonitor()
        triggerReconnect(forceRestart: true)
    }

    func stop() {
        isStopped = true
        isReconnecting = false
        connectTask?.cancel()
        connectTask = nil
        disconnectGraceTask?.cancel()
        disconnectGraceTask = nil
        stopNetworkMonitor()
        failAllNetworkWaiters(CancellationError())
        resolveICEConnectWaiter(throwing: CancellationError())

        let pathToDelete = takeSessionPath()
        teardownLocalPeerAndLoops(wait: false)
        if let pathToDelete {
            let client = signaling
            Task {
                await client.deleteSession(sessionPath: pathToDelete)
            }
        }

        emitState(.idle)
    }

    // MARK: - Session Establishment & Recovery

    private func establishSession(isReconnect: Bool, allowUnexpectedStateRetry: Bool) async throws {
        try Task.checkCancellation()

        if !isReconnect {
            emitState(.connecting("Requesting Xbox session…"))
        }

        let startResponse = try await signaling.startHomeSession(serverId: serverId)
        setSessionPath(startResponse.sessionPath)

        if !isReconnect {
            emitState(.connecting("Waking console & provisioning…"))
        }

        var sentMSAL = false
        var isProvisioned = false
        for _ in 0..<60 {
            try Task.checkCancellation()
            let stateDTO = try await signaling.fetchSessionState(sessionPath: startResponse.sessionPath)
            let state = stateDTO.state
            if state == "ReadyToConnect" && !sentMSAL {
                sentMSAL = true
                if !isReconnect {
                    emitState(.connecting("Authenticating with console…"))
                }
                let msalToken = try await signaling.fetchMSALToken()
                try await signaling.sendMSALConnect(sessionPath: startResponse.sessionPath, userToken: msalToken)
            } else if state == "Provisioned" {
                isProvisioned = true
                break
            } else if state == "Failed" || state == "Stopped" || state == "Terminated" {
                let code = stateDTO.errorDetails?.code ?? (state == "Failed" ? "ProvisioningFailed" : "SessionTerminated")
                let msg = stateDTO.errorDetails?.message
                throw XboxSignalingError.provisioningFailed(code: code, message: msg)
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }

        guard isProvisioned else {
            throw XboxSignalingError.timeout("console provisioning (the console may be busy with another session)")
        }

        if !isReconnect {
            emitState(.connecting("Negotiating WebRTC…"))
        }

        do {
            try await setupPeerConnectionAndNegotiate(sessionPath: startResponse.sessionPath)
        } catch let sigError as XboxSignalingError where sigError.isSessionInUnexpectedState {
            // Check if the session transitioned to Failed with a more specific reason
            if let stateDTO = try? await signaling.fetchSessionState(sessionPath: startResponse.sessionPath),
               stateDTO.state == "Failed",
               let code = stateDTO.errorDetails?.code, !code.isEmpty {
                await teardownSession(deleteRemoteSession: true)
                throw XboxSignalingError.provisioningFailed(code: code, message: stateDTO.errorDetails?.message)
            }

            if allowUnexpectedStateRetry {
                await teardownSession(deleteRemoteSession: true)
                emitState(.connecting(isReconnect ? "Reconnecting…" : "Console busy — retrying…"))
                try await Task.sleep(nanoseconds: 1_500_000_000)
                try await establishSession(isReconnect: isReconnect, allowUnexpectedStateRetry: false)
                return
            }
            throw sigError
        }

        startKeepaliveLoop(sessionPath: startResponse.sessionPath)
        startStatsLoop()
    }

    private func triggerReconnect(forceRestart: Bool = false) {
        stateLock.lock()
        if isStopped {
            stateLock.unlock()
            return
        }
        if isReconnecting && !forceRestart {
            stateLock.unlock()
            return
        }
        isReconnecting = true
        stateLock.unlock()

        disconnectGraceTask?.cancel()
        disconnectGraceTask = nil
        connectTask?.cancel()

        connectTask = Task { [weak self] in
            guard let self else { return }
            let maxAttempts = 3
            let retryDelaysNs: [UInt64] = [1_500_000_000, 3_000_000_000, 5_000_000_000]

            for attempt in 1...maxAttempts {
                if Task.isCancelled || self.isStopped { return }

                await self.teardownSession(deleteRemoteSession: true)

                if !self.currentNetworkSatisfied() {
                    self.emitState(.connecting("Waiting for network…"))
                    do {
                        try await self.waitForNetworkSatisfied(timeoutSeconds: 45)
                    } catch is CancellationError {
                        return
                    } catch {
                        self.setReconnecting(false)
                        if !self.isStopped {
                            self.emitState(.failed("No internet connection. Reconnect when your network is back."))
                        }
                        return
                    }
                }

                if Task.isCancelled || self.isStopped { return }

                let label = attempt == 1 ? "Reconnecting…" : "Reconnecting (\(attempt)/\(maxAttempts))…"
                self.emitState(.connecting(label))

                do {
                    try await self.establishSession(isReconnect: true, allowUnexpectedStateRetry: false)
                    try await self.waitForICEConnected(timeoutSeconds: 12)
                    self.setReconnecting(false)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    if attempt < maxAttempts {
                        let delay = retryDelaysNs[min(attempt - 1, retryDelaysNs.count - 1)]
                        try? await Task.sleep(nanoseconds: delay)
                    } else {
                        await self.teardownSession(deleteRemoteSession: true)
                        self.setReconnecting(false)
                        if !self.isStopped {
                            self.emitState(.failed("Connection lost — network changed or interrupted."))
                        }
                    }
                }
            }
        }
    }

    private func teardownSession(deleteRemoteSession: Bool) async {
        resolveICEConnectWaiter(throwing: CancellationError())
        let pathToDelete = takeSessionPath()
        teardownLocalPeerAndLoops()
        if deleteRemoteSession, let pathToDelete, currentNetworkSatisfied() {
            await signaling.deleteSession(sessionPath: pathToDelete)
        }
    }

    private func teardownLocalPeerAndLoops(wait: Bool = true) {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        statsTask?.cancel()
        statsTask = nil
        inputTimer?.cancel()
        inputTimer = nil

        let detachBlock: () -> Void = {
            self.peerGeneration &+= 1
            let oldVideoTrack = self.remoteVideoTrack
            let oldChannels = [
                self.controlChannel,
                self.inputChannel,
                self.messageChannel,
                self.chatChannel,
            ].compactMap { $0 }
            let oldPeerConnection = self.peerConnection

            self.remoteVideoTrack = nil
            self.controlChannel = nil
            self.inputChannel = nil
            self.messageChannel = nil
            self.chatChannel = nil
            self.peerConnection = nil
            self.localCandidates.removeAll()
            self.hasAuthorized = false
            self.lastSentGamepadState = .neutral

            // Close WebRTC objects off workQueue and off the main thread so a slow/blocked
            // RTCPeerConnection.close() can never stall workQueue or beachball the UI.
            if oldVideoTrack != nil || !oldChannels.isEmpty || oldPeerConnection != nil {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    if let self {
                        oldVideoTrack?.remove(self)
                    }
                    for ch in oldChannels {
                        ch.close()
                    }
                    oldPeerConnection?.close()
                }
            }
        }

        if wait && !Thread.isMainThread {
            workQueue.sync(execute: detachBlock)
        } else {
            workQueue.async(execute: detachBlock)
        }
    }

    private func setSessionPath(_ path: String?) {
        stateLock.lock()
        sessionPath = path
        stateLock.unlock()
    }

    private func takeSessionPath() -> String? {
        stateLock.lock()
        let path = sessionPath
        sessionPath = nil
        stateLock.unlock()
        return path
    }

    private func setReconnecting(_ value: Bool) {
        stateLock.lock()
        isReconnecting = value
        stateLock.unlock()
    }

    private func currentReconnecting() -> Bool {
        stateLock.lock()
        let val = isReconnecting
        stateLock.unlock()
        return val
    }

    private func currentNetworkSatisfied() -> Bool {
        stateLock.lock()
        let val = isNetworkSatisfied
        stateLock.unlock()
        return val
    }

    // MARK: - Network Path Monitoring

    private func startNetworkMonitor() {
        stopNetworkMonitor()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handleNetworkPathUpdate(path)
        }
        monitor.start(queue: pathQueue)
        pathMonitor = monitor
    }

    private func stopNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleNetworkPathUpdate(_ path: NWPath) {
        let satisfied = (path.status == .satisfied)
        let signature = path.availableInterfaces
            .map { "\($0.name):\($0.type)" }
            .sorted()
            .joined(separator: ",")

        stateLock.lock()
        let wasOffline = !isNetworkSatisfied
        let previousSignature = lastNetworkSignature
        isNetworkSatisfied = satisfied
        if satisfied {
            lastNetworkSignature = signature
        }
        let waiters = satisfied ? Array(networkWaiters.values) : []
        if satisfied {
            networkWaiters.removeAll()
        }
        let reconnecting = isReconnecting
        let connectedBefore = hasEverConnected
        let stopped = isStopped
        stateLock.unlock()

        for waiter in waiters {
            waiter.resume()
        }

        guard connectedBefore, !stopped else { return }

        if !satisfied {
            if !reconnecting {
                emitState(.connecting("Waiting for network…"))
            }
            return
        }

        let interfaceChanged = (previousSignature != nil && previousSignature != signature)
        if (wasOffline || interfaceChanged) && !reconnecting {
            scheduleDisconnectGraceReconnect(delayNanoseconds: wasOffline ? 500_000_000 : 1_500_000_000, requireUnhealthyICE: !wasOffline)
        }
    }

    private func waitForNetworkSatisfied(timeoutSeconds: UInt64) async throws {
        if currentNetworkSatisfied() { return }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                stateLock.lock()
                if isNetworkSatisfied {
                    stateLock.unlock()
                    cont.resume()
                    return
                }
                if isStopped {
                    stateLock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                networkWaiters[waiterId] = cont
                stateLock.unlock()

                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    self?.timeoutNetworkWaiter(id: waiterId)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelNetworkWaiter(id: waiterId)
        }
    }

    private func timeoutNetworkWaiter(id: UUID) {
        stateLock.lock()
        let cont = networkWaiters.removeValue(forKey: id)
        stateLock.unlock()
        cont?.resume(throwing: XboxSignalingError.timeout("network connectivity"))
    }

    private func cancelNetworkWaiter(id: UUID) {
        stateLock.lock()
        let cont = networkWaiters.removeValue(forKey: id)
        stateLock.unlock()
        cont?.resume(throwing: CancellationError())
    }

    private func failAllNetworkWaiters(_ error: Error) {
        stateLock.lock()
        let waiters = Array(networkWaiters.values)
        networkWaiters.removeAll()
        stateLock.unlock()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }

    private func waitForICEConnected(timeoutSeconds: UInt64) async throws {
        let alreadyConnected: Bool = workQueue.sync {
            guard let state = peerConnection?.iceConnectionState else { return false }
            return state == .connected || state == .completed
        }
        if alreadyConnected { return }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                stateLock.lock()
                iceConnectWaiter?.resume(throwing: CancellationError())
                iceConnectWaiter = cont
                stateLock.unlock()

                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    self?.resolveICEConnectWaiter(throwing: XboxSignalingError.timeout("WebRTC connection"))
                }
            }
        } onCancel: { [weak self] in
            self?.resolveICEConnectWaiter(throwing: CancellationError())
        }
    }

    private func resolveICEConnectWaiter(throwing error: Error? = nil) {
        stateLock.lock()
        let cont = iceConnectWaiter
        iceConnectWaiter = nil
        stateLock.unlock()
        if let error {
            cont?.resume(throwing: error)
        } else {
            cont?.resume()
        }
    }

    private func scheduleDisconnectGraceReconnect(delayNanoseconds: UInt64, requireUnhealthyICE: Bool) {
        disconnectGraceTask?.cancel()
        disconnectGraceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self, !Task.isCancelled, !self.isStopped, !self.currentReconnecting() else { return }
            if requireUnhealthyICE {
                let isHealthy: Bool = self.workQueue.sync {
                    guard let state = self.peerConnection?.iceConnectionState else { return false }
                    return state == .connected || state == .completed
                }
                if isHealthy { return }
            }
            self.triggerReconnect()
        }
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
        workQueue.sync {
            self.peerConnection = pc
            self.localCandidates.removeAll()
        }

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
        let isCurrentPeer: Bool = workQueue.sync {
            peerConnection === self.peerConnection
        }
        guard isCurrentPeer, !isStopped else { return }

        switch newState {
        case .connected, .completed:
            disconnectGraceTask?.cancel()
            disconnectGraceTask = nil
            stateLock.lock()
            hasEverConnected = true
            isReconnecting = false
            stateLock.unlock()
            resolveICEConnectWaiter()
            emitState(.connected)

        case .disconnected:
            if currentReconnecting() { return }
            if currentNetworkSatisfied() {
                emitState(.connecting("Connection interrupted…"))
                scheduleDisconnectGraceReconnect(delayNanoseconds: 2_500_000_000, requireUnhealthyICE: true)
            } else {
                emitState(.connecting("Waiting for network…"))
                triggerReconnect()
            }

        case .failed:
            disconnectGraceTask?.cancel()
            disconnectGraceTask = nil
            if currentReconnecting() {
                resolveICEConnectWaiter(throwing: XboxSignalingError.httpError(500, "ICE connection failed"))
                return
            }
            stateLock.lock()
            let connectedBefore = hasEverConnected
            stateLock.unlock()

            if connectedBefore {
                triggerReconnect()
            } else {
                Task { [weak self] in
                    guard let self else { return }
                    await self.teardownSession(deleteRemoteSession: true)
                    if !self.isStopped {
                        self.emitState(.failed("Couldn't establish a video connection with your Xbox. Check your network and try again."))
                    }
                }
            }

        default:
            break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        workQueue.async { [weak self] in
            guard let self, peerConnection === self.peerConnection else { return }
            self.localCandidates.append(candidate)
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
