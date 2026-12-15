import CChiaki
import CoreVideo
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

    private var chiakiLog = ChiakiLog()
    private var chiakiSession = ChiakiSession()
    private var opusDecoder = ChiakiOpusDecoder()
    private var holepunchSession: ChiakiHolepunchSession?
    private var holepunchOwnedBySession = false
    private var sessionInitialized = false
    private var resolvedHost = ""
    private let logLock = NSLock()
    private var lastChiakiError: String? = nil
    private let chiakiLogURL = PlaybitsStorage.fileURL("chiaki.log")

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
    private var isStopped = false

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
        self.decoder.onPixelBuffer = { [weak self] pixelBuffer in
            guard let self else { return }
            self.lastWidth = CVPixelBufferGetWidth(pixelBuffer)
            self.lastHeight = CVPixelBufferGetHeight(pixelBuffer)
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
        isStopped = false
        logLock.lock()
        lastChiakiError = nil
        logLock.unlock()
        try? "".write(to: chiakiLogURL, atomically: true, encoding: .utf8)

        playbits_chiaki_init_global()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let mask = UInt32(
            CHIAKI_LOG_ERROR.rawValue |
            CHIAKI_LOG_WARNING.rawValue |
            CHIAKI_LOG_INFO.rawValue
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

    private func recordChiakiLog(level: ChiakiLogLevel, message: String) {
        let levelChar = String(UnicodeScalar(UInt8(chiaki_log_level_char(level))))
        let line = "[\(levelChar)] \(message)\n"
        logLock.lock()
        if level == CHIAKI_LOG_ERROR {
            lastChiakiError = message
        }
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: chiakiLogURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: chiakiLogURL)
            }
        }
        logLock.unlock()
    }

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

            emitState(.connecting("Refreshing PSN token…"))
            do {
                let tokens = try await psnAuth.getValidTokens(forAccountId: ownerAccountId)

                emitState(.connecting("Initializing PSN remote session…"))
                let hp: ChiakiHolepunchSession? = tokens.accessToken.withCString { tokenPtr in
                    chiaki_holepunch_session_init(tokenPtr, &chiakiLog)
                }
                guard let hp else {
                    emitState(.failed("Failed to initialize PSN holepunch session"))
                    return
                }
                holepunchSession = hp
                activeHolepunch = hp

                emitState(.connecting("Waking PS5 & punching NAT hole…"))
                _ = chiaki_holepunch_upnp_discover(hp)

                var err = chiaki_holepunch_session_create(hp)
                guard err == CHIAKI_ERR_SUCCESS else {
                    emitState(.failed("PSN session create failed: \(String(cString: chiaki_error_string(err)))"))
                    return
                }

                err = holepunch_session_create_offer(hp)
                guard err == CHIAKI_ERR_SUCCESS else {
                    emitState(.failed("PSN offer creation failed: \(String(cString: chiaki_error_string(err)))"))
                    return
                }

                let duidBytes = Self.parseHexBytes(duidHex)
                let consoleType = registration.isPS5 ? CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS5 : CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS4
                err = duidBytes.withUnsafeBytes { raw in
                    chiaki_holepunch_session_start(hp, raw.bindMemory(to: UInt8.self).baseAddress, consoleType)
                }
                guard err == CHIAKI_ERR_SUCCESS else {
                    emitState(.failed("PSN session start failed: \(String(cString: chiaki_error_string(err)))"))
                    return
                }

                err = chiaki_holepunch_session_punch_hole(hp, CHIAKI_HOLEPUNCH_PORT_TYPE_CTRL)
                guard err == CHIAKI_ERR_SUCCESS else {
                    emitState(.failed("PSN control holepunch failed: \(String(cString: chiaki_error_string(err)))"))
                    return
                }

                var ipBuf = [CChar](repeating: 0, count: 64)
                chiaki_get_ps_selected_addr(hp, &ipBuf)
                let selectedIP = String(cString: ipBuf)
                if !selectedIP.isEmpty {
                    targetHost = selectedIP
                    resolvedHost = selectedIP
                }
                rudpSock = chiaki_get_holepunch_sock(hp, CHIAKI_HOLEPUNCH_PORT_TYPE_CTRL)
            } catch {
                emitState(.failed(error.localizedDescription))
                return
            }
        }

        guard !isStopped else { return }
        emitState(.connecting("Starting stream from \(registration.name)…"))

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

        // Once passed to chiaki_session_init, libchiaki takes ownership of holepunch_session
        // and calls chiaki_holepunch_session_fini on both init failure and chiaki_session_fini.
        if activeHolepunch != nil {
            holepunchOwnedBySession = true
        }

        let initResult: ChiakiErrorCode = targetHost.withCString { hostPtr in
            connectInfo.host = hostPtr
            return chiaki_session_init(&chiakiSession, &connectInfo, &chiakiLog)
        }

        guard initResult == CHIAKI_ERR_SUCCESS else {
            if holepunchOwnedBySession {
                holepunchSession = nil
                holepunchOwnedBySession = false
            }
            let errText = String(cString: chiaki_error_string(initResult))
            emitState(.failed("libchiaki init failed: \(errText)"))
            return
        }
        sessionInitialized = true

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

        let startErr = chiaki_session_start(&chiakiSession)
        guard startErr == CHIAKI_ERR_SUCCESS else {
            let errText = String(cString: chiaki_error_string(startErr))
            emitState(.failed("libchiaki start failed: \(errText)"))
            return
        }

        startStatsLoop()
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        connectTask?.cancel()
        statsTask?.cancel()
        audioPlayer.stop()
        decoder.invalidate()

        if let hp = holepunchSession {
            chiaki_holepunch_main_thread_cancel(hp, true)
        }

        if sessionInitialized {
            chiaki_session_stop(&chiakiSession)
            chiaki_session_join(&chiakiSession)
            chiaki_session_fini(&chiakiSession)
            chiaki_opus_decoder_fini(&opusDecoder)
            sessionInitialized = false
            if holepunchOwnedBySession {
                holepunchSession = nil
                holepunchOwnedBySession = false
            }
        }

        if let hp = holepunchSession {
            if !holepunchOwnedBySession {
                chiaki_holepunch_session_fini(hp)
            }
            holepunchSession = nil
            holepunchOwnedBySession = false
        }

        emitState(.idle)
    }

    func updateGamepadState(_ state: GamepadState) {
        guard sessionInitialized, !isStopped else { return }
        var cs = ChiakiControllerState()
        chiaki_controller_state_set_idle(&cs)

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
        if state.view { buttons |= CHIAKI_CONTROLLER_BUTTON_TOUCHPAD.rawValue }
        if state.nexus { buttons |= CHIAKI_CONTROLLER_BUTTON_PS.rawValue }

        cs.buttons = buttons
        cs.l2_state = UInt8(max(0, min(255, state.leftTrigger * 255.0)))
        cs.r2_state = UInt8(max(0, min(255, state.rightTrigger * 255.0)))
        cs.left_x = Int16(max(-32767, min(32767, state.leftStickX * 32767.0)))
        cs.left_y = Int16(max(-32767, min(32767, state.leftStickY * 32767.0)))
        cs.right_x = Int16(max(-32767, min(32767, state.rightStickX * 32767.0)))
        cs.right_y = Int16(max(-32767, min(32767, state.rightStickY * 32767.0)))

        chiaki_session_set_controller_state(&chiakiSession, &cs)
    }

    func submitLoginPIN(_ pin: String) {
        guard sessionInitialized, !isStopped else { return }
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
            emitState(.connected)
        case CHIAKI_EVENT_REGIST:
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
            let rumble = RumbleEvent(
                leftMotor: Float(event.rumble.left) / 255.0,
                rightMotor: Float(event.rumble.right) / 255.0,
                leftTrigger: 0,
                rightTrigger: 0,
                durationMs: 120
            )
            DispatchQueue.main.async { [weak self] in
                self?.onRumble?(rumble)
            }
        case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
            emitState(.needsLoginPIN(pinIncorrect: event.login_pin_request.pin_incorrect))
        case CHIAKI_EVENT_QUIT:
            let reason = event.quit.reason
            if reason != CHIAKI_QUIT_REASON_STOPPED {
                var text = String(cString: chiaki_quit_reason_string(reason))
                if let reasonStrPtr = event.quit.reason_str {
                    let detail = String(cString: reasonStrPtr)
                    if !detail.isEmpty {
                        text += " (\(detail))"
                    }
                } else {
                    logLock.lock()
                    let errLine = lastChiakiError
                    logLock.unlock()
                    if let errLine, !errLine.isEmpty {
                        text += " — \(errLine)"
                    }
                }
                emitState(.failed(text))
            } else if !isStopped {
                emitState(.failed("Console closed the connection before stream started."))
            } else {
                emitState(.idle)
            }
        default:
            break
        }
    }

    private func startStatsLoop() {
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !self.isStopped, self.sessionInitialized else { return }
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
}
