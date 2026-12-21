import CChiaki
import CoreVideo
import Darwin
import Foundation
import QuartzCore

/// Native PlayStation 4/5 Remote Play session backed by libchiaki (chiaki-ng),
/// supporting both LAN and PSN RUDP Internet Holepunching, Apple VideoToolbox hardware decoding,
/// and Playbits' MetalFX renderer.
final class PlayStationSession: StreamSession {
    let console: StreamConsole
    private var registration: RegisteredPlayStationConsole
    private let psnAuth: PSNAuthManager
    private let store: PlayStationRegistrationStore

    var onVideoFrame: ((CVPixelBuffer) -> Void)?
    var onStateChange: ((StreamConnectionState) -> Void)?
    var onStatsUpdate: ((StreamStats) -> Void)?
    var onRumble: ((RumbleEvent) -> Void)?
    var onTriggerEffects: ((TriggerEffectCommand) -> Void)?
    var onLEDColor: ((ControllerLEDColor) -> Void)?
    var onHapticAudio: ((HapticAudioFrame) -> Void)?

    private var chiakiLog = ChiakiLog()
    private var chiakiSession = ChiakiSession()
    private var opusDecoder = ChiakiOpusDecoder()
    private var controllerState = ChiakiControllerState()
    private var primaryTouchId: Int8 = -1
    private var secondaryTouchId: Int8 = -1
    private var hapticsSampleRate: Double = 3000.0
    private var hapticsChannels: Int = 2
    private var hapticIntensityScale: Float = 1.0
    private var triggerIntensityScale: Float = 1.0
    private var didLogFirstHapticsFrame = false
    private var didLogNonZeroHapticsFrame = false
    private var didLogFirstRumbleEvent = false

    // Lifecycle & C-resource ownership (all guarded by lifecycleLock)
    private let lifecycleLock = NSLock()
    private let holepunchGroup = DispatchGroup()
    private let teardownQueue = DispatchQueue(label: "com.playbits.ps.teardown", qos: .utility)
    private var holepunchSession: ChiakiHolepunchSession?
    private var holepunchOwnedBySession = false
    private var sessionInitialized = false
    private var opusInitialized = false
    private var isStopped = false
    private var hasEnteredConnected = false
    private var activeSessionUsedTURN = false
    private var activeSessionDuidHex: String? = nil
    private var didRetryDataHolepunchWithTURN = false

    private var resolvedHost = ""
    private var sessionStartTime = CACurrentMediaTime()
    private let logLock = NSLock()
    private var lastChiakiError: String? = nil
    private let chiakiLogURL = PlaybitsStorage.fileURL("chiaki.log")
    private let chiakiPrevLogURL = PlaybitsStorage.fileURL("chiaki.prev.log")

    private let decoder: VideoToolboxDecoder
    private let audioPlayer = PCMStreamAudioPlayer()
    private var audioChannels = 2

    private var connectTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var frameCounter = 0
    private var lastFpsSample = CACurrentMediaTime()
    private var measuredFps: Double = 0
    private var lastWidth = 1920
    private var lastHeight = 1080
    private var didLogFirstFrame = false

    init(
        console: StreamConsole,
        registration: RegisteredPlayStationConsole,
        psnAuth: PSNAuthManager,
        store: PlayStationRegistrationStore
    ) {
        self.console = console
        self.registration = registration
        self.psnAuth = psnAuth
        self.store = store
        self.resolvedHost = registration.host
        self.decoder = VideoToolboxDecoder(codec: registration.isPS5 ? .hevc : .h264)
        self.decoder.onDecodeError = { [weak self] status in
            self?.recordInternalLog("VideoToolbox decode error OSStatus=\(status)")
        }
        self.decoder.onPixelBuffer = { [weak self] pixelBuffer in
            guard let self else { return }
            self.lastWidth = CVPixelBufferGetWidth(pixelBuffer)
            self.lastHeight = CVPixelBufferGetHeight(pixelBuffer)
            if !self.didLogFirstFrame {
                self.didLogFirstFrame = true
                self.recordInternalLog("First decoded video frame: \(self.lastWidth)x\(self.lastHeight)")
            }
            self.frameCounter += 1
            let now = CACurrentMediaTime()
            if now - self.lastFpsSample >= 1.0 {
                self.measuredFps = Double(self.frameCounter) / (now - self.lastFpsSample)
                self.frameCounter = 0
                self.lastFpsSample = now
            }
            self.onVideoFrame?(pixelBuffer)
        }
    }

    deinit {
        stop()
    }

    func start() {
        lifecycleLock.lock()
        isStopped = false
        hasEnteredConnected = false
        activeSessionUsedTURN = false
        activeSessionDuidHex = nil
        didRetryDataHolepunchWithTURN = false
        lifecycleLock.unlock()

        didLogFirstFrame = false
        sessionStartTime = CACurrentMediaTime()
        chiaki_controller_state_set_idle(&controllerState)
        primaryTouchId = -1
        secondaryTouchId = -1
        hapticsSampleRate = 3000.0
        hapticsChannels = 2
        hapticIntensityScale = 1.0
        triggerIntensityScale = 1.0
        didLogFirstHapticsFrame = false
        didLogNonZeroHapticsFrame = false
        didLogFirstRumbleEvent = false

        logLock.lock()
        lastChiakiError = nil
        // Preserve previous session log so retries don't wipe diagnostics
        let fm = FileManager.default
        if fm.fileExists(atPath: chiakiLogURL.path) {
            try? fm.removeItem(at: chiakiPrevLogURL)
            try? fm.moveItem(at: chiakiLogURL, to: chiakiPrevLogURL)
        }
        try? "".write(to: chiakiLogURL, atomically: true, encoding: .utf8)
        logLock.unlock()

        playbits_chiaki_init_global()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let mask = UInt32(
            CHIAKI_LOG_ERROR.rawValue |
            CHIAKI_LOG_WARNING.rawValue |
            CHIAKI_LOG_INFO.rawValue |
            CHIAKI_LOG_DEBUG.rawValue
        )
        chiaki_log_init(&chiakiLog, mask, { level, msgPtr, user in
            guard let msgPtr, let user else { return }
            let session = Unmanaged<PlayStationSession>.fromOpaque(user).takeUnretainedValue()
            let msg = String(cString: msgPtr)
            session.recordChiakiLog(level: level, message: msg)
        }, selfPtr)

        connectTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.connectSequence()
        }
    }

    private func isSessionStopped() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return isStopped
    }

    private func elapsedMs() -> Int {
        Int((CACurrentMediaTime() - sessionStartTime) * 1000.0)
    }

    private func recordInternalLog(_ message: String) {
        let line = String(format: "+%06dms [P] %@\n", elapsedMs(), message)
        logLock.lock()
        appendLogLineLocked(line)
        logLock.unlock()
    }

    private func recordChiakiLog(level: ChiakiLogLevel, message: String) {
        let levelChar = String(UnicodeScalar(UInt8(chiaki_log_level_char(level))))
        let line = String(format: "+%06dms [%@] %@\n", elapsedMs(), levelChar, message)
        logLock.lock()
        if level == CHIAKI_LOG_ERROR {
            lastChiakiError = message
        }
        appendLogLineLocked(line)
        logLock.unlock()

        // Surface key internal libchiaki milestones in the bootup UI while still connecting
        lifecycleLock.lock()
        let stillConnecting = !isStopped && !hasEnteredConnected && sessionInitialized
        lifecycleLock.unlock()

        if stillConnecting {
            let lower = message.lowercased()
            if lower.contains("punching hole for data") || lower.contains("data connection") && lower.contains("candidate") {
                emitState(.connecting("Punching NAT hole (video stream)…"))
            } else if lower.contains("takion") && lower.contains("connected") {
                emitState(.connecting("Starting video stream…"))
            }
        }
    }

    private func appendLogLineLocked(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: chiakiLogURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: chiakiLogURL)
        }
    }

    private func currentLastChiakiError() -> String? {
        logLock.lock()
        defer { logLock.unlock() }
        return lastChiakiError
    }

    private func clearLastChiakiError() {
        logLock.lock()
        lastChiakiError = nil
        logLock.unlock()
    }

    // MARK: - Connection Sequence

    private func connectSequence() async {
        var targetHost = registration.host
        var activeHolepunch: ChiakiHolepunchSession? = nil
        var rudpSock: UnsafeMutablePointer<chiaki_socket_t>? = nil

        // If this console was discovered via PSN, perform RUDP holepunching over the Internet
        if let duidHex = registration.duidHex, !duidHex.isEmpty {
            let ownerAccountId = registration.psnAccountIdBase64.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ownerAccountId.isEmpty, psnAuth.account(forAccountId: ownerAccountId) != nil else {
                emitState(.failed("Sign in to the PSN account that owns \(registration.name)"))
                return
            }

            emitState(.connecting("Checking PSN credentials…"))
            let accessToken: String
            do {
                let tokens = try await psnAuth.getValidTokens(forAccountId: ownerAccountId)
                accessToken = tokens.accessToken
            } catch {
                if !isSessionStopped() {
                    emitState(.failed(error.localizedDescription))
                }
                return
            }

            guard !isSessionStopped() else { return }

            let hasTURNConfig = Self.hasCloudflareTURNConfig()
            var useTURNRelay = hasTURNConfig && Self.prefersTURN(for: duidHex)
            var didFallbackToTURN = useTURNRelay

            // Fast 350ms SSDP pre-check only needed for direct P2P (TURN bypasses UPnP/STUN)
            let hasUPnP: Bool
            if useTURNRelay {
                hasUPnP = false
                recordInternalLog("Sticky TURN active for \(registration.name); skipping direct P2P & UPnP")
            } else {
                hasUPnP = Self.hasLocalUPnPIGD(timeoutMs: 350)
                recordInternalLog("Fast SSDP UPnP pre-check: \(hasUPnP ? "IGD found" : "no IGD, skipping 7s UPnP wait")")
            }

            let maxWakeAttempts = 2
            var attempt = 1
            var punchedOK = false

            while attempt <= maxWakeAttempts && !isSessionStopped() {
                clearLastChiakiError()
                let isRetry = attempt > 1 || (useTURNRelay && !Self.prefersTURN(for: duidHex))
                var turnCreds: CloudflareTURNCredentials? = nil
                if useTURNRelay {
                    emitState(.connecting("Connecting to Cloudflare relay…"))
                    do {
                        let (creds, fromCache) = try await Self.getOrMintCloudflareTURNCredentials()
                        turnCreds = creds
                        recordInternalLog("\(fromCache ? "Using cached" : "Minted") Cloudflare TURN credentials (\(creds.host):\(creds.port))")
                    } catch {
                        if !isSessionStopped() {
                            emitState(.failed("Cloudflare relay failed: \(error.localizedDescription)"))
                        }
                        return
                    }
                }

                let outcome = await runPSNHolepunchAttempt(
                    accessToken: accessToken,
                    duidHex: duidHex,
                    runUPnP: hasUPnP && !useTURNRelay,
                    isRetry: isRetry,
                    turnCreds: turnCreds
                )

                switch outcome {
                case .success(let hp, let selectedIP, let sock):
                    activeHolepunch = hp
                    if !selectedIP.isEmpty {
                        targetHost = selectedIP
                        resolvedHost = selectedIP
                    }
                    rudpSock = sock
                    punchedOK = true
                    lifecycleLock.lock()
                    activeSessionUsedTURN = useTURNRelay
                    activeSessionDuidHex = duidHex
                    lifecycleLock.unlock()
                    Self.setPrefersTURN(useTURNRelay, for: duidHex)

                case .retryableWakeTimeout(let hp, let detail):
                    finalizeUnownedHolepunch(hp)
                    if attempt < maxWakeAttempts && !isSessionStopped() {
                        recordInternalLog("Wake attempt \(attempt) timed out (\(detail)); retrying in 2s")
                        emitState(.connecting("Still waking \(registration.name) — retrying…"))
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        attempt += 1
                    } else if !isSessionStopped() {
                        emitState(.failed("\(registration.name) didn't respond to wake signal (\(detail)). Make sure Rest Mode network wake is enabled."))
                        return
                    }

                case .natBlocked(let hp, let detail):
                    finalizeUnownedHolepunch(hp)
                    if !didFallbackToTURN && hasTURNConfig && !isSessionStopped() {
                        didFallbackToTURN = true
                        useTURNRelay = true
                        recordInternalLog("Direct CTRL holepunch blocked (\(detail)); falling back to Cloudflare TURN relay")
                        emitState(.connecting("Direct NAT blocked — switching to relay…"))
                    } else if !isSessionStopped() {
                        if useTURNRelay {
                            // Clear sticky TURN if relay itself failed so next run can re-evaluate
                            Self.setPrefersTURN(false, for: duidHex)
                            Self.invalidateCachedTURNCredentials()
                        }
                        emitState(.failed("Could not punch NAT hole to \(registration.name) (\(detail)). Router or ISP CGNAT may be blocking UDP."))
                        return
                    }

                case .fatal(let hp, let message):
                    finalizeUnownedHolepunch(hp)
                    if !isSessionStopped() {
                        emitState(.failed(message))
                    }
                    return
                }

                if punchedOK { break }
            }

            guard punchedOK, !isSessionStopped() else { return }
        }

        guard !isSessionStopped() else {
            if let hp = activeHolepunch {
                finalizeUnownedHolepunch(hp)
            }
            return
        }

        emitState(.connecting("Authenticating with \(registration.name)…"))

        var connectInfo = ChiakiConnectInfo()
        connectInfo.ps5 = registration.isPS5
        connectInfo.enable_dualsense = registration.isPS5
        connectInfo.enable_keyboard = false
        connectInfo.video_profile_auto_downgrade = true
        connectInfo.packet_loss_max = 0.05
        connectInfo.enable_idr_on_fec_failure = true
        connectInfo.holepunch_session = activeHolepunch
        connectInfo.rudp_sock = rudpSock
        connectInfo.auto_regist = (activeHolepunch != nil && registration.registKeyHex.isEmpty)

        chiaki_connect_video_profile_preset(
            &connectInfo.video_profile,
            CHIAKI_VIDEO_RESOLUTION_PRESET_1080p,
            CHIAKI_VIDEO_FPS_PRESET_60
        )
        connectInfo.video_profile.codec = registration.isPS5 ? CHIAKI_CODEC_H265 : CHIAKI_CODEC_H264
        // Cap initial bitrate over PSN Internet (WAN) to avoid oversized IDR UDP bursts
        // triggering an FEC failure / black-screen loop on residential links.
        if activeHolepunch != nil && (connectInfo.video_profile.bitrate == 0 || connectInfo.video_profile.bitrate > 10_000) {
            connectInfo.video_profile.bitrate = 10_000
        }
        recordInternalLog("Video profile: \(connectInfo.video_profile.width)x\(connectInfo.video_profile.height)@\(connectInfo.video_profile.max_fps) bitrate=\(connectInfo.video_profile.bitrate)kbps wan=\(activeHolepunch != nil)")

        // Fill regist_key (16 bytes, zero-padded)
        let registBytes = Self.decodeRegistKey(registration.registKeyHex)
        withUnsafeMutableBytes(of: &connectInfo.regist_key) { dst in
            dst.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<min(dst.count, registBytes.count) {
                dst[i] = registBytes[i]
            }
        }

        // Fill morning / rp-key (16 bytes)
        let morningBytes = Data(base64Encoded: registration.morningBase64) ?? Data()
        withUnsafeMutableBytes(of: &connectInfo.morning) { dst in
            dst.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<min(dst.count, morningBytes.count) {
                dst[i] = morningBytes[i]
            }
        }

        // Fill psn_account_id (8 bytes)
        let accountBytes = Data(base64Encoded: registration.psnAccountIdBase64) ?? Data()
        withUnsafeMutableBytes(of: &connectInfo.psn_account_id) { dst in
            dst.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<min(dst.count, accountBytes.count) {
                dst[i] = accountBytes[i]
            }
        }

        // Atomically transfer holepunch ownership to chiaki_session_init unless stop() already ran.
        lifecycleLock.lock()
        if isStopped {
            lifecycleLock.unlock()
            if let hp = activeHolepunch {
                finalizeUnownedHolepunch(hp)
            }
            return
        }
        if activeHolepunch != nil {
            holepunchOwnedBySession = true
        }
        let initResult: ChiakiErrorCode = targetHost.withCString { hostPtr in
            connectInfo.host = hostPtr
            return chiaki_session_init(&chiakiSession, &connectInfo, &chiakiLog)
        }
        if initResult != CHIAKI_ERR_SUCCESS {
            if holepunchOwnedBySession {
                // chiaki_session_init frees holepunch_session on failure
                holepunchSession = nil
                holepunchOwnedBySession = false
            }
            lifecycleLock.unlock()
            let errText = String(cString: chiaki_error_string(initResult))
            emitState(.failed("PlayStation session init failed: \(errText)"))
            return
        }
        sessionInitialized = true
        lifecycleLock.unlock()

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        chiaki_session_set_event_cb(&chiakiSession, { eventPtr, user in
            guard let eventPtr, let user else { return }
            let session = Unmanaged<PlayStationSession>.fromOpaque(user).takeUnretainedValue()
            session.handleChiakiEvent(eventPtr.pointee)
        }, selfPtr)

        chiaki_session_set_video_sample_cb(&chiakiSession, { buf, bufSize, _, _, user -> Bool in
            guard let buf, bufSize > 0, let user else { return true }
            let session = Unmanaged<PlayStationSession>.fromOpaque(user).takeUnretainedValue()
            session.decoder.decodeAnnexB(buf, length: Int(bufSize))
            return true
        }, selfPtr)

        chiaki_opus_decoder_init(&opusDecoder, &chiakiLog)
        lifecycleLock.lock()
        opusInitialized = true
        lifecycleLock.unlock()

        chiaki_opus_decoder_set_cb(
            &opusDecoder,
            { channels, rate, user in
                guard let user else { return }
                let session = Unmanaged<PlayStationSession>.fromOpaque(user).takeUnretainedValue()
                session.audioChannels = Int(channels)
                session.audioPlayer.configure(sampleRate: Double(rate), channels: channels)
            },
            { samples, sampleCount, user in
                guard let samples, sampleCount > 0, let user else { return }
                let session = Unmanaged<PlayStationSession>.fromOpaque(user).takeUnretainedValue()
                session.audioPlayer.enqueueInt16Interleaved(samples, frameCount: Int(sampleCount), channels: session.audioChannels)
            },
            selfPtr
        )

        var audioSink = ChiakiAudioSink()
        chiaki_opus_decoder_get_sink(&opusDecoder, &audioSink)
        chiaki_session_set_audio_sink(&chiakiSession, &audioSink)

        if registration.isPS5 {
            var hapticsSink = ChiakiAudioSink()
            hapticsSink.user = selfPtr
            hapticsSink.header_cb = { header, user in
                guard let header, let user else { return }
                let session = Unmanaged<PlayStationSession>.fromOpaque(user).takeUnretainedValue()
                let rate = Double(header.pointee.rate)
                let channels = Int(header.pointee.channels)
                if rate > 0 { session.hapticsSampleRate = rate }
                if channels > 0 { session.hapticsChannels = channels }
                session.recordInternalLog("DualSense haptics stream: \(Int(session.hapticsSampleRate))Hz \(session.hapticsChannels)ch")
            }
            hapticsSink.frame_cb = { buf, bufSize, user in
                guard let buf, bufSize >= 2, let user else { return }
                let session = Unmanaged<PlayStationSession>.fromOpaque(user).takeUnretainedValue()
                let scale = session.hapticIntensityScale
                guard scale > 0.001 else { return }
                let sampleCount = bufSize / MemoryLayout<Int16>.size
                var samples = [Int16](repeating: 0, count: sampleCount)
                samples.withUnsafeMutableBytes { dst in
                    if let base = dst.baseAddress {
                        memcpy(base, buf, sampleCount * MemoryLayout<Int16>.size)
                    }
                }
                if !session.didLogFirstHapticsFrame {
                    session.didLogFirstHapticsFrame = true
                    session.recordInternalLog("First DualSense haptics PCM frame: \(bufSize) bytes (\(sampleCount) samples) @ \(Int(session.hapticsSampleRate))Hz")
                }
                if !session.didLogNonZeroHapticsFrame {
                    var peak: Int32 = 0
                    for s in samples {
                        let a = abs(Int32(s))
                        if a > peak { peak = a }
                    }
                    if peak > 0 {
                        session.didLogNonZeroHapticsFrame = true
                        let preview = samples.prefix(8).map { String($0) }.joined(separator: ",")
                        session.recordInternalLog("First non-zero haptics PCM: peak=\(peak) samples=[\(preview)] scale=\(scale)")
                    }
                }
                let frame = HapticAudioFrame(
                    samples: samples,
                    sampleRate: session.hapticsSampleRate,
                    channels: session.hapticsChannels,
                    intensityScale: scale
                )
                session.onHapticAudio?(frame)
            }
            chiaki_session_set_haptics_sink(&chiakiSession, &hapticsSink)
        }

        guard !isSessionStopped() else { return }

        let startErr = chiaki_session_start(&chiakiSession)
        guard startErr == CHIAKI_ERR_SUCCESS else {
            let errText = String(cString: chiaki_error_string(startErr))
            emitState(.failed("PlayStation session start failed: \(errText)"))
            return
        }

        startStatsLoop()
    }

    private enum HolepunchAttemptOutcome {
        case success(ChiakiHolepunchSession, selectedIP: String, rudpSock: UnsafeMutablePointer<chiaki_socket_t>?)
        case retryableWakeTimeout(ChiakiHolepunchSession, detail: String)
        case natBlocked(ChiakiHolepunchSession, detail: String)
        case fatal(ChiakiHolepunchSession?, message: String)
    }

    private struct CloudflareTURNCredentials {
        let host: String
        let port: UInt16
        let username: String
        let credential: String
    }

    private func runPSNHolepunchAttempt(
        accessToken: String,
        duidHex: String,
        runUPnP: Bool,
        isRetry: Bool,
        turnCreds: CloudflareTURNCredentials?
    ) async -> HolepunchAttemptOutcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                self.holepunchGroup.enter()
                defer { self.holepunchGroup.leave() }

                if self.isSessionStopped() {
                    continuation.resume(returning: .fatal(nil, message: "Cancelled"))
                    return
                }

                self.emitState(.connecting(isRetry ? "Reconnecting to PlayStation Network…" : "Connecting to PlayStation Network…"))
                let hp: ChiakiHolepunchSession? = accessToken.withCString { tokenPtr in
                    chiaki_holepunch_session_init(tokenPtr, &self.chiakiLog)
                }
                guard let hp else {
                    continuation.resume(returning: .fatal(nil, message: "Failed to initialize PSN remote session"))
                    return
                }

                self.lifecycleLock.lock()
                if self.isStopped {
                    self.lifecycleLock.unlock()
                    continuation.resume(returning: .fatal(hp, message: "Cancelled"))
                    return
                }
                self.holepunchSession = hp
                self.holepunchOwnedBySession = false
                self.lifecycleLock.unlock()

                if let tc = turnCreds {
                    tc.host.withCString { hPtr in
                        tc.username.withCString { uPtr in
                            tc.credential.withCString { cPtr in
                                chiaki_holepunch_session_set_turn_relay(hp, hPtr, tc.port, uPtr, cPtr)
                            }
                        }
                    }
                }

                if runUPnP {
                    _ = chiaki_holepunch_upnp_discover(hp)
                    if self.isSessionStopped() {
                        continuation.resume(returning: .fatal(hp, message: "Cancelled"))
                        return
                    }
                }

                var err = chiaki_holepunch_session_create(hp)
                if err != CHIAKI_ERR_SUCCESS {
                    let errStr = String(cString: chiaki_error_string(err))
                    continuation.resume(returning: .fatal(hp, message: "PSN session create failed: \(errStr)"))
                    return
                }
                if self.isSessionStopped() {
                    continuation.resume(returning: .fatal(hp, message: "Cancelled"))
                    return
                }

                self.emitState(.connecting(isRetry ? "Re-checking network & NAT…" : "Checking network & NAT…"))
                err = holepunch_session_create_offer(hp)
                if err != CHIAKI_ERR_SUCCESS {
                    let errStr = String(cString: chiaki_error_string(err))
                    continuation.resume(returning: .fatal(hp, message: "Network/STUN check failed: \(errStr)"))
                    return
                }
                if self.isSessionStopped() {
                    continuation.resume(returning: .fatal(hp, message: "Cancelled"))
                    return
                }

                self.emitState(.connecting(isRetry ? "Waking \(self.registration.name) (retry)…" : "Waking \(self.registration.name)…"))
                let duidBytes = Self.parseHexBytes(duidHex)
                let consoleType = self.registration.isPS5 ? CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS5 : CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS4
                err = duidBytes.withUnsafeBytes { raw in
                    chiaki_holepunch_session_start(hp, raw.bindMemory(to: UInt8.self).baseAddress, consoleType)
                }
                if err != CHIAKI_ERR_SUCCESS {
                    if self.isSessionStopped() {
                        continuation.resume(returning: .fatal(hp, message: "Cancelled"))
                        return
                    }
                    let errStr = String(cString: chiaki_error_string(err))
                    let lastErr = self.currentLastChiakiError() ?? ""
                    if lastErr.contains("HTTP code 404") {
                        continuation.resume(returning: .fatal(
                            hp,
                            message: "Couldn't reach \(self.registration.name) (HTTP 404). Make sure it's in Rest Mode with network wake enabled and linked to this PSN account."
                        ))
                        return
                    }
                    // Cold Rest Mode wakes often barely miss libchiaki's 30s cutoff ("Host is down" / timeout)
                    let isWakeTimeout =
                        err == CHIAKI_ERR_TIMEOUT ||
                        errStr.lowercased().contains("host is down") ||
                        errStr.lowercased().contains("timed out") ||
                        lastErr.lowercased().contains("timed out")
                    if isWakeTimeout {
                        continuation.resume(returning: .retryableWakeTimeout(hp, detail: errStr))
                        return
                    }
                    let detail = lastErr.isEmpty ? errStr : "\(errStr) — \(lastErr)"
                    continuation.resume(returning: .fatal(hp, message: "Failed to wake \(self.registration.name): \(detail)"))
                    return
                }
                if self.isSessionStopped() {
                    continuation.resume(returning: .fatal(hp, message: "Cancelled"))
                    return
                }

                self.emitState(.connecting(turnCreds != nil ? "Connecting via Cloudflare relay…" : "Punching NAT hole (control)…"))
                err = chiaki_holepunch_session_punch_hole(hp, CHIAKI_HOLEPUNCH_PORT_TYPE_CTRL)
                if err != CHIAKI_ERR_SUCCESS {
                    if self.isSessionStopped() {
                        continuation.resume(returning: .fatal(hp, message: "Cancelled"))
                        return
                    }
                    let errStr = String(cString: chiaki_error_string(err))
                    continuation.resume(returning: .natBlocked(hp, detail: errStr))
                    return
                }

                var ipBuf = [CChar](repeating: 0, count: 64)
                chiaki_get_ps_selected_addr(hp, &ipBuf)
                let selectedIP = String(cString: ipBuf)
                let sock = chiaki_get_holepunch_sock(hp, CHIAKI_HOLEPUNCH_PORT_TYPE_CTRL)
                continuation.resume(returning: .success(hp, selectedIP: selectedIP, rudpSock: sock))
            }
        }
    }

    private func finalizeUnownedHolepunch(_ hp: ChiakiHolepunchSession?) {
        guard let hp else { return }
        lifecycleLock.lock()
        let shouldFini: Bool
        if holepunchSession == hp && !holepunchOwnedBySession {
            holepunchSession = nil
            shouldFini = true
        } else {
            shouldFini = false
        }
        lifecycleLock.unlock()

        if shouldFini {
            chiaki_holepunch_session_fini(hp)
        }
    }

    // MARK: - Stop & Thread-Safe Teardown

    func stop() {
        lifecycleLock.lock()
        if isStopped {
            lifecycleLock.unlock()
            return
        }
        isStopped = true
        let activeHP = holepunchSession
        let sessInit = sessionInitialized
        lifecycleLock.unlock()

        connectTask?.cancel()
        statsTask?.cancel()
        audioPlayer.stop()
        decoder.invalidate()

        // Unblock any in-flight C holepunch or session calls immediately
        if let activeHP {
            chiaki_holepunch_main_thread_cancel(activeHP, true)
        }
        if sessInit {
            chiaki_session_stop(&chiakiSession)
        }

        // Wait for any in-flight holepunch worker to exit before freeing C handles
        teardownQueue.async { [weak self] in
            guard let self else { return }
            self.holepunchGroup.wait()

            self.lifecycleLock.lock()
            let needSessionFini = self.sessionInitialized
            let needOpusFini = self.opusInitialized
            let unownedHP = (!self.holepunchOwnedBySession) ? self.holepunchSession : nil
            self.sessionInitialized = false
            self.opusInitialized = false
            self.holepunchSession = nil
            self.holepunchOwnedBySession = false
            self.lifecycleLock.unlock()

            if needSessionFini {
                chiaki_session_stop(&self.chiakiSession)
                chiaki_session_join(&self.chiakiSession)
                chiaki_session_fini(&self.chiakiSession)
            }
            if needOpusFini {
                chiaki_opus_decoder_fini(&self.opusDecoder)
            }
            if let unownedHP {
                chiaki_holepunch_session_fini(unownedHP)
            }
        }

        emitState(.idle)
    }

    // MARK: - Input & Events

    func updateGamepadState(_ state: GamepadState) {
        lifecycleLock.lock()
        let active = sessionInitialized && !isStopped
        lifecycleLock.unlock()
        guard active else { return }

        var buttons: UInt32 = 0
        if state.a { buttons |= CHIAKI_CONTROLLER_BUTTON_CROSS.rawValue }
        if state.b { buttons |= CHIAKI_CONTROLLER_BUTTON_MOON.rawValue }
        if state.x { buttons |= CHIAKI_CONTROLLER_BUTTON_BOX.rawValue }
        if state.y { buttons |= CHIAKI_CONTROLLER_BUTTON_PYRAMID.rawValue }
        if state.dpadLeft { buttons |= CHIAKI_CONTROLLER_BUTTON_DPAD_LEFT.rawValue }
        if state.dpadRight { buttons |= CHIAKI_CONTROLLER_BUTTON_DPAD_RIGHT.rawValue }
        if state.dpadUp { buttons |= CHIAKI_CONTROLLER_BUTTON_DPAD_UP.rawValue }
        if state.dpadDown { buttons |= CHIAKI_CONTROLLER_BUTTON_DPAD_DOWN.rawValue }
        if state.leftShoulder { buttons |= CHIAKI_CONTROLLER_BUTTON_L1.rawValue }
        if state.rightShoulder { buttons |= CHIAKI_CONTROLLER_BUTTON_R1.rawValue }
        if state.leftThumb { buttons |= CHIAKI_CONTROLLER_BUTTON_L3.rawValue }
        if state.rightThumb { buttons |= CHIAKI_CONTROLLER_BUTTON_R3.rawValue }
        if state.menu { buttons |= CHIAKI_CONTROLLER_BUTTON_OPTIONS.rawValue }
        if state.hasDedicatedTouchpad {
            if state.touchpadButton { buttons |= CHIAKI_CONTROLLER_BUTTON_TOUCHPAD.rawValue }
            if state.view { buttons |= CHIAKI_CONTROLLER_BUTTON_SHARE.rawValue }
        } else {
            if state.view { buttons |= CHIAKI_CONTROLLER_BUTTON_TOUCHPAD.rawValue }
        }
        if state.nexus { buttons |= CHIAKI_CONTROLLER_BUTTON_PS.rawValue }

        controllerState.buttons = buttons
        controllerState.l2_state = UInt8(max(0, min(255, state.leftTrigger * 255.0)))
        controllerState.r2_state = UInt8(max(0, min(255, state.rightTrigger * 255.0)))
        controllerState.left_x = Int16(max(-32767, min(32767, state.leftStickX * 32767.0)))
        controllerState.left_y = Int16(max(-32767, min(32767, state.leftStickY * 32767.0)))
        controllerState.right_x = Int16(max(-32767, min(32767, state.rightStickX * 32767.0)))
        controllerState.right_y = Int16(max(-32767, min(32767, state.rightStickY * 32767.0)))

        // Multi-touch DualSense / DualShock touchpad coordinates (0..1920 x 0..942)
        updateTouchSlot(touch: state.touchPrimary, touchId: &primaryTouchId)
        updateTouchSlot(touch: state.touchSecondary, touchId: &secondaryTouchId)

        // Motion sensors (gyro, accelerometer, orientation)
        if state.motion.valid {
            controllerState.gyro_x = state.motion.gyroX
            controllerState.gyro_y = state.motion.gyroY
            controllerState.gyro_z = state.motion.gyroZ
            controllerState.accel_x = state.motion.accelX
            controllerState.accel_y = state.motion.accelY
            controllerState.accel_z = state.motion.accelZ
            controllerState.orient_x = state.motion.orientX
            controllerState.orient_y = state.motion.orientY
            controllerState.orient_z = state.motion.orientZ
            controllerState.orient_w = state.motion.orientW
        }

        chiaki_session_set_controller_state(&chiakiSession, &controllerState)
    }

    private func updateTouchSlot(touch: TouchPoint, touchId: inout Int8) {
        if touch.active {
            let x = UInt16(max(0, min(1920, ((touch.x + 1.0) * 0.5) * 1920.0)))
            let y = UInt16(max(0, min(942, ((1.0 - touch.y) * 0.5) * 942.0)))
            if touchId < 0 {
                touchId = chiaki_controller_state_start_touch(&controllerState, x, y)
            } else {
                chiaki_controller_state_set_touch_pos(&controllerState, UInt8(touchId), x, y)
            }
        } else if touchId >= 0 {
            chiaki_controller_state_stop_touch(&controllerState, UInt8(touchId))
            touchId = -1
        }
    }

    func submitLoginPIN(_ pin: String) {
        lifecycleLock.lock()
        let active = sessionInitialized && !isStopped
        lifecycleLock.unlock()
        guard active else { return }

        let bytes = Array(pin.utf8)
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { ptr in
            _ = chiaki_session_set_login_pin(&chiakiSession, ptr.baseAddress, ptr.count)
        }
        emitState(.connecting("Verifying login PIN…"))
    }

    private func handleChiakiEvent(_ event: ChiakiEvent) {
        switch event.type {
        case CHIAKI_EVENT_CONNECTED:
            lifecycleLock.lock()
            hasEnteredConnected = true
            lifecycleLock.unlock()
            recordInternalLog("CHIAKI_EVENT_CONNECTED")
            emitState(.connected)
        case CHIAKI_EVENT_REGIST:
            emitState(.connecting("Saving registration keys…"))
            // Persist auto-registered PSN console keys for faster future reconnects
            var hostInfo = event.host
            let registKeyData = withUnsafeBytes(of: &hostInfo.rp_regist_key) { Data($0) }
            let registKeyStr = String(data: registKeyData, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                ?? registKeyData.map { String(format: "%02x", $0) }.joined()
            let morningData = withUnsafeBytes(of: &hostInfo.rp_key) { Data($0) }
            registration.registKeyHex = registKeyStr
            registration.morningBase64 = morningData.base64EncodedString()
            store.upsert(registration)
        case CHIAKI_EVENT_RUMBLE:
            if !didLogFirstRumbleEvent {
                didLogFirstRumbleEvent = true
                recordInternalLog("First rumble event: L=\(event.rumble.left) R=\(event.rumble.right)")
            }
            let scale = hapticIntensityScale
            let rumble = RumbleEvent(
                leftMotor: (Float(event.rumble.left) / 255.0) * scale,
                rightMotor: (Float(event.rumble.right) / 255.0) * scale,
                leftTrigger: 0,
                rightTrigger: 0,
                durationMs: 120
            )
            DispatchQueue.main.async { [weak self] in
                self?.onRumble?(rumble)
            }
        case CHIAKI_EVENT_TRIGGER_EFFECTS:
            var te = event.trigger_effects
            let leftParams = withUnsafeBytes(of: &te.left) { Array($0) }
            let rightParams = withUnsafeBytes(of: &te.right) { Array($0) }
            let command = TriggerEffectCommand(
                typeLeft: te.type_left,
                typeRight: te.type_right,
                leftParams: leftParams,
                rightParams: rightParams,
                intensityScale: triggerIntensityScale
            )
            DispatchQueue.main.async { [weak self] in
                self?.onTriggerEffects?(command)
            }
        case CHIAKI_EVENT_LED_COLOR:
            var led = event.led_state
            let rgb = withUnsafeBytes(of: &led) { Array($0) }
            if rgb.count >= 3 {
                let color = ControllerLEDColor(
                    red: Float(rgb[0]) / 255.0,
                    green: Float(rgb[1]) / 255.0,
                    blue: Float(rgb[2]) / 255.0
                )
                DispatchQueue.main.async { [weak self] in
                    self?.onLEDColor?(color)
                }
            }
        case CHIAKI_EVENT_HAPTIC_INTENSITY:
            hapticIntensityScale = Self.intensityScale(for: event.intensity)
            recordInternalLog("DualSense haptic intensity scale: \(hapticIntensityScale)")
        case CHIAKI_EVENT_TRIGGER_INTENSITY:
            triggerIntensityScale = Self.intensityScale(for: event.intensity)
            recordInternalLog("DualSense trigger intensity scale: \(triggerIntensityScale)")
        case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
            emitState(.needsLoginPIN(pinIncorrect: event.login_pin_request.pin_incorrect))
        case CHIAKI_EVENT_QUIT:
            let reason = event.quit.reason
            if reason == CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_IN_USE {
                emitState(.failed("Another Remote Play session is already active on \(registration.name)."))
            } else if reason != CHIAKI_QUIT_REASON_STOPPED {
                var text = String(cString: chiaki_quit_reason_string(reason))
                if let reasonStrPtr = event.quit.reason_str {
                    let detail = String(cString: reasonStrPtr)
                    if !detail.isEmpty {
                        text += " (\(detail))"
                    }
                } else if let errLine = currentLastChiakiError(), !errLine.isEmpty {
                    text += " — \(errLine)"
                }

                // Phase 2 (DATA) holepunch fallback: CTRL can succeed over direct P2P on symmetric
                // NAT / CGNAT (e.g. Airtel, Jio) while the second UDP DATA socket gets blocked.
                // Automatically tear down the direct session and retry over Cloudflare TURN relay.
                let isDataHolepunchError =
                    text.localizedCaseInsensitiveContains("punch hole") ||
                    text.localizedCaseInsensitiveContains("data connection")

                lifecycleLock.lock()
                let canRetryWithTURN = isDataHolepunchError &&
                    !isStopped &&
                    !hasEnteredConnected &&
                    !activeSessionUsedTURN &&
                    !didRetryDataHolepunchWithTURN &&
                    activeSessionDuidHex != nil &&
                    Self.hasCloudflareTURNConfig()
                let duidForTURN = activeSessionDuidHex
                let usedTURN = activeSessionUsedTURN
                if canRetryWithTURN {
                    didRetryDataHolepunchWithTURN = true
                }
                lifecycleLock.unlock()

                if canRetryWithTURN, let duidHex = duidForTURN {
                    Self.setPrefersTURN(true, for: duidHex)
                    recordInternalLog("Direct DATA holepunch blocked (\(text)); retrying via Cloudflare TURN relay")
                    emitState(.connecting("Direct data NAT blocked — switching to relay…"))
                    retrySessionWithTURN()
                } else {
                    if usedTURN && !hasEnteredConnected, let duidHex = duidForTURN {
                        Self.setPrefersTURN(false, for: duidHex)
                        Self.invalidateCachedTURNCredentials()
                    }
                    emitState(.failed(text))
                }
            } else if !isSessionStopped() {
                emitState(.failed("Console closed the connection before stream started."))
            } else {
                emitState(.idle)
            }
        default:
            break
        }
    }

    /// Tears down the failed direct P2P libchiaki session off the callback thread, then restarts
    /// `connectSequence()` (which now sees sticky `prefersTURN == true` and uses Cloudflare TURN).
    private func retrySessionWithTURN() {
        statsTask?.cancel()
        audioPlayer.stop()
        decoder.invalidate()

        teardownQueue.async { [weak self] in
            guard let self else { return }
            self.holepunchGroup.wait()

            self.lifecycleLock.lock()
            let stopped = self.isStopped
            let needSessionFini = self.sessionInitialized
            let needOpusFini = self.opusInitialized
            let unownedHP = (!self.holepunchOwnedBySession) ? self.holepunchSession : nil
            self.sessionInitialized = false
            self.opusInitialized = false
            self.holepunchSession = nil
            self.holepunchOwnedBySession = false
            self.lifecycleLock.unlock()

            if needSessionFini {
                chiaki_session_stop(&self.chiakiSession)
                chiaki_session_join(&self.chiakiSession)
                chiaki_session_fini(&self.chiakiSession)
            }
            if needOpusFini {
                chiaki_opus_decoder_fini(&self.opusDecoder)
            }
            if let unownedHP {
                chiaki_holepunch_session_fini(unownedHP)
            }

            guard !stopped, !self.isSessionStopped() else { return }
            self.clearLastChiakiError()
            self.connectTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.connectSequence()
            }
        }
    }

    private func startStatsLoop() {
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.lifecycleLock.lock()
                let active = !self.isStopped && self.sessionInitialized
                self.lifecycleLock.unlock()
                guard active else { return }

                var stats = StreamStats()
                stats.rttMs = Double(self.chiakiSession.rtt_us) / 1000.0
                stats.fps = self.measuredFps
                stats.width = self.lastWidth
                stats.height = self.lastHeight
                stats.codec = self.registration.isPS5 ? "HEVC (VideoToolbox)" : "H.264 (VideoToolbox)"
                stats.remoteAddress = self.resolvedHost
                let callback = self.onStatsUpdate
                DispatchQueue.main.async {
                    callback?(stats)
                }
            }
        }
    }

    private func emitState(_ state: StreamConnectionState) {
        let callback = self.onStateChange
        DispatchQueue.main.async {
            callback?(state)
        }
    }

    // MARK: - Helpers

    private static func loadCloudflareTURNConfig() -> (keyId: String, apiToken: String)? {
        if let envKey = ProcessInfo.processInfo.environment["CF_TURN_KEY_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty,
           let envTok = ProcessInfo.processInfo.environment["CF_TURN_API_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envTok.isEmpty {
            return (envKey, envTok)
        }
        struct CFTurnConfig: Decodable {
            let keyId: String
            let apiToken: String
        }
        let cfgURL = PlaybitsStorage.fileURL("cf_turn.json")
        guard let data = try? Data(contentsOf: cfgURL),
              let cfg = try? JSONDecoder().decode(CFTurnConfig.self, from: data),
              !cfg.keyId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !cfg.apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return (cfg.keyId.trimmingCharacters(in: .whitespacesAndNewlines), cfg.apiToken.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static let turnCacheLock = NSLock()
    private static var cachedTURNCreds: (creds: CloudflareTURNCredentials, expiresAt: Date)? = nil

    private static func stickyTURNKey(for duidHex: String) -> String {
        "playbits.ps.prefersTURN.\(duidHex.lowercased())"
    }

    private static func prefersTURN(for duidHex: String) -> Bool {
        let ts = UserDefaults.standard.double(forKey: stickyTURNKey(for: duidHex))
        guard ts > 0 else { return false }
        // Re-evaluate direct P2P once every 7 days in case router/ISP changed
        return Date().timeIntervalSince1970 - ts < 7 * 24 * 3600
    }

    private static func setPrefersTURN(_ prefers: Bool, for duidHex: String) {
        let key = stickyTURNKey(for: duidHex)
        if prefers {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func invalidateCachedTURNCredentials() {
        turnCacheLock.lock()
        cachedTURNCreds = nil
        turnCacheLock.unlock()
    }

    private static func getOrMintCloudflareTURNCredentials() async throws -> (CloudflareTURNCredentials, Bool) {
        turnCacheLock.lock()
        if let entry = cachedTURNCreds, entry.expiresAt > Date() {
            let creds = entry.creds
            turnCacheLock.unlock()
            return (creds, true)
        }
        turnCacheLock.unlock()

        let creds = try await mintCloudflareTURNCredentials()
        turnCacheLock.lock()
        // Tokens are minted with ttl=7200s (2h); cache for 90 minutes.
        cachedTURNCreds = (creds, Date().addingTimeInterval(5400))
        turnCacheLock.unlock()
        return (creds, false)
    }

    private static let defaultTURNWorkerURL = "https://playbits-turn.clearlysid-tjff.workers.dev/turn"

    private static func hasCloudflareTURNConfig() -> Bool {
        true
    }

    private static func mintCloudflareTURNCredentials() async throws -> CloudflareTURNCredentials {
        var req: URLRequest
        if let cfg = loadCloudflareTURNConfig() {
            req = URLRequest(url: URL(string: "https://rtc.live.cloudflare.com/v1/turn/keys/\(cfg.keyId)/credentials/generate-ice-servers")!)
            req.setValue("Bearer \(cfg.apiToken)", forHTTPHeaderField: "Authorization")
        } else {
            let workerURLString = ProcessInfo.processInfo.environment["CF_TURN_WORKER_URL"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let urlStr = (workerURLString?.isEmpty == false) ? workerURLString! : defaultTURNWorkerURL
            guard let url = URL(string: urlStr) else {
                throw NSError(domain: "CFTurn", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid TURN worker URL."])
            }
            req = URLRequest(url: url)
            req.setValue("playbits", forHTTPHeaderField: "X-Playbits-Client")
        }
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Playbits/1.0", forHTTPHeaderField: "User-Agent")
        req.httpBody = Data("{\"ttl\":7200}".utf8)

        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "CFTurn", code: code, userInfo: [NSLocalizedDescriptionKey: "Cloudflare TURN HTTP \(code): \(text)"])
        }
        struct IceEntry: Decodable {
            let username: String?
            let credential: String?
        }
        struct IceResp: Decodable {
            let iceServers: [IceEntry]
        }
        let decoded = try JSONDecoder().decode(IceResp.self, from: data)
        guard let entry = decoded.iceServers.first(where: { $0.username != nil && $0.credential != nil }),
              let user = entry.username, let cred = entry.credential
        else {
            throw NSError(domain: "CFTurn", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing TURN credentials in Cloudflare response"])
        }
        return CloudflareTURNCredentials(host: "turn.cloudflare.com", port: 3478, username: user, credential: cred)
    }

    /// Fast SSDP multicast probe (default 350ms) to check if a UPnP Internet Gateway Device
    /// exists on the local LAN before invoking libchiaki's blocking 7s miniupnpc discovery.
    private static func hasLocalUPnPIGD(timeoutMs: Int = 350) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var tv = timeval(tv_sec: 0, tv_usec: Int32(min(max(timeoutMs, 100), 999) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &addr.sin_addr)

        let msearch =
            "M-SEARCH * HTTP/1.1\r\n" +
            "HOST: 239.255.255.250:1900\r\n" +
            "MAN: \"ssdp:discover\"\r\n" +
            "MX: 1\r\n" +
            "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n"
        let bytes = Array(msearch.utf8)

        let sent = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(fd, bytes, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent > 0 else { return false }

        var buf = [UInt8](repeating: 0, count: 1024)
        let received = recv(fd, &buf, buf.count, 0)
        return received > 0
    }

    private static func parseHexBytes(_ hex: String) -> Data {
        var bytes = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            if let b = UInt8(hex[idx..<next], radix: 16) {
                bytes.append(b)
            }
            idx = next
        }
        return bytes
    }

    private static func decodeRegistKey(_ input: String) -> Data {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return Data() }
        if trimmed.count == 16, let ascii = trimmed.data(using: .utf8) {
            return ascii
        }
        let parsed = parseHexBytes(trimmed)
        return parsed.isEmpty ? Data(trimmed.utf8) : parsed
    }

    private static func intensityScale(for intensity: ChiakiDualSenseEffectIntensity) -> Float {
        switch intensity {
        case Off: return 0.0
        case Weak: return 0.4
        case Medium: return 0.7
        case Strong: return 1.0
        default: return 1.0
        }
    }
}
