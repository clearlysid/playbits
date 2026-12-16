import CChiaki
import Foundation

enum PlayStationPairingError: LocalizedError {
    case invalidAccountId
    case invalidPin
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .invalidAccountId: return "PSN Account ID must be a valid 8-byte base64 string (e.g. 12 chars ending in ==)."
        case .invalidPin: return "PIN must be an 8-digit number from PS5 Settings → System → Remote Play → Link Device."
        case .failed(let msg): return msg
        }
    }
}

/// PlayStation 4 / 5 Remote Play source backed by libchiaki (chiaki-ng),
/// supporting both direct LAN/IP pairing and PSN OAuth + RUDP Internet Remote Play.
final class PlayStationStreamSource: StreamSource {
    let platform: ConsolePlatform = .playstation
    let psnAuth = PSNAuthManager()
    private let store = PlayStationRegistrationStore()

    var isAvailable: Bool { true }
    var statusText: String {
        let count = psnAuth.accounts.count
        if count > 1 {
            return "PSN Signed In (\(count) accounts)"
        } else if count == 1 {
            return "PSN Signed In (Internet + LAN)"
        }
        return "PlayStation Remote Play (libchiaki)"
    }

    func fetchConsoles() async throws -> [StreamConsole] {
        var stored = store.load()
        let signedInAccounts = psnAuth.accounts

        // Discover PS5 & PS4 consoles and live PSN presence across all signed-in PSN accounts
        var firstAccountError: Error?
        var anyAccountSucceeded = false
        var liveStatusByAccountId: [String: String] = [:]
        for account in signedInAccounts {
            do {
                let tokens = try await psnAuth.getValidTokens(forAccountId: account.psnAccountIdBase64)
                let remoteDevices = listPSNDevices(accessToken: tokens.accessToken)
                anyAccountSucceeded = true
                if let presenceStatus = await fetchPSNLiveStatus(accessToken: tokens.accessToken) {
                    liveStatusByAccountId[tokens.psnAccountIdBase64] = presenceStatus
                }
                for dev in remoteDevices {
                    if let idx = stored.firstIndex(where: {
                        $0.duidHex == dev.duidHex &&
                        ($0.psnAccountIdBase64 == tokens.psnAccountIdBase64 || $0.psnAccountIdBase64.isEmpty)
                    }) {
                        if stored[idx].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            stored[idx].name = dev.name
                        }
                        stored[idx].psnAccountIdBase64 = tokens.psnAccountIdBase64
                    } else {
                        stored.append(RegisteredPlayStationConsole(
                            name: dev.name,
                            host: "PSN Internet",
                            duidHex: dev.duidHex,
                            isPS5: dev.isPS5,
                            psnAccountIdBase64: tokens.psnAccountIdBase64,
                            registKeyHex: "",
                            morningBase64: ""
                        ))
                    }
                }
            } catch {
                if firstAccountError == nil {
                    firstAccountError = error
                }
            }
        }

        if anyAccountSucceeded {
            store.save(stored)
        } else if let firstAccountError, stored.isEmpty {
            throw firstAccountError
        }

        let accountsById = Dictionary(uniqueKeysWithValues: psnAuth.accounts.map { ($0.psnAccountIdBase64, $0) })
        return stored.map { reg in
            let owner = accountsById[reg.psnAccountIdBase64]
            let subtitle: String
            if reg.duidHex != nil {
                if let owner, signedInAccounts.count > 1 || owner.onlineId != nil {
                    subtitle = "Internet (RUDP) · \(owner.displayName)"
                } else {
                    subtitle = "Internet (RUDP)"
                }
            } else {
                subtitle = reg.host
            }
            let liveStatus = liveStatusByAccountId[reg.psnAccountIdBase64] ?? (reg.duidHex == nil ? "Online" : "Unavailable")
            return StreamConsole(
                id: reg.id,
                name: reg.name,
                model: reg.isPS5 ? "PlayStation 5" : "PlayStation 4",
                platform: .playstation,
                powerState: reg.duidHex != nil ? "PSN Remote" : "LAN Ready",
                subtitle: subtitle,
                accountId: reg.psnAccountIdBase64.isEmpty ? nil : reg.psnAccountIdBase64,
                liveStatus: liveStatus
            )
        }
    }

    private struct PSNProfile2DTO: Decodable {
        struct Profile: Decodable {
            struct Presence: Decodable {
                let onlineStatus: String?
                let platform: String?
                let titleName: String?
            }
            let presences: [Presence]?
        }
        let profile: Profile?
    }

    private func fetchPSNLiveStatus(accessToken: String) async -> String? {
        guard let url = URL(string: "https://us-prof.np.community.playstation.net/userProfile/v1/users/me/profile2?fields=onlineId,presences(@titleInfo,hasBroadcastData)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("en-US", forHTTPHeaderField: "Accept-Language")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let dto = try? JSONDecoder().decode(PSNProfile2DTO.self, from: data),
              let presence = dto.profile?.presences?.first
        else { return nil }

        let online = (presence.onlineStatus ?? "").lowercased() == "online"
        if online {
            if let title = presence.titleName?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return "Playing \(title)"
            }
            return "Online"
        }
        return "Unavailable"
    }

    func createSession(for console: StreamConsole) -> StreamSession {
        let reg = store.load().first(where: { $0.id == console.id }) ?? RegisteredPlayStationConsole(
            name: console.name,
            host: console.subtitle,
            isPS5: true,
            psnAccountIdBase64: "",
            registKeyHex: "",
            morningBase64: ""
        )
        return PlayStationSession(console: console, registration: reg, psnAuth: psnAuth, store: store)
    }

    func saveManualConsole(_ console: RegisteredPlayStationConsole) {
        store.upsert(console)
    }

    private struct DiscoveredPSNDevice {
        let name: String
        let duidHex: String
        let isPS5: Bool
    }

    private func listPSNDevices(accessToken: String) -> [DiscoveredPSNDevice] {
        playbits_chiaki_init_global()
        var log = ChiakiLog()
        chiaki_log_init(&log, UInt32(CHIAKI_LOG_ERROR.rawValue | CHIAKI_LOG_WARNING.rawValue), nil, nil)

        var found: [DiscoveredPSNDevice] = []
        let types: [(ChiakiHolepunchConsoleType, Bool)] = [
            (CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS5, true),
            (CHIAKI_HOLEPUNCH_CONSOLE_TYPE_PS4, false),
        ]

        for (consoleType, isPS5) in types {
            var devicesPtr: UnsafeMutablePointer<ChiakiHolepunchDeviceInfo>? = nil
            var count: Int = 0
            let err = accessToken.withCString { tokenPtr in
                chiaki_holepunch_list_devices(tokenPtr, consoleType, &devicesPtr, &count, &log)
            }
            if err == CHIAKI_ERR_SUCCESS, let ptr = devicesPtr, count > 0 {
                for i in 0..<count {
                    let info = ptr[i]
                    var nameTuple = info.device_name
                    let name = withUnsafeBytes(of: &nameTuple) { raw -> String in
                        let bytes = raw.prefix { $0 != 0 }
                        return String(bytes: bytes, encoding: .utf8) ?? (isPS5 ? "PlayStation 5" : "PlayStation 4")
                    }
                    var uidTuple = info.device_uid
                    let duidHex = withUnsafeBytes(of: &uidTuple) { raw in
                        raw.map { String(format: "%02x", $0) }.joined()
                    }
                    if info.remoteplay_enabled {
                        found.append(DiscoveredPSNDevice(
                            name: name.isEmpty ? (isPS5 ? "PlayStation 5" : "PlayStation 4") : name,
                            duidHex: duidHex,
                            isPS5: isPS5
                        ))
                    }
                }
                chiaki_holepunch_free_device_list(&devicesPtr)
            }
        }
        return found
    }

    /// Pairs Playbits with a PS5/PS4 using libchiaki's standard 8-digit Link Device PIN protocol.
    func pairConsole(
        name: String,
        host: String,
        isPS5: Bool,
        psnAccountIdBase64: String,
        pinString: String
    ) async throws -> RegisteredPlayStationConsole {
        guard let accountData = Data(base64Encoded: psnAccountIdBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              accountData.count == Int(CHIAKI_PSN_ACCOUNT_ID_SIZE)
        else {
            throw PlayStationPairingError.invalidAccountId
        }

        guard let pin = UInt32(pinString.trimmingCharacters(in: .whitespacesAndNewlines)),
              pinString.trimmingCharacters(in: .whitespacesAndNewlines).count == 8
        else {
            throw PlayStationPairingError.invalidPin
        }

        playbits_chiaki_init_global()
        let storeRef = self.store

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var log = ChiakiLog()
                chiaki_log_init(&log, UInt32(CHIAKI_LOG_ERROR.rawValue | CHIAKI_LOG_WARNING.rawValue), nil, nil)

                var info = ChiakiRegistInfo()
                info.target = isPS5 ? CHIAKI_TARGET_PS5_1 : CHIAKI_TARGET_PS4_10
                info.broadcast = false
                info.psn_online_id = nil
                info.pin = pin
                info.console_pin = 0
                info.holepunch_info = nil

                withUnsafeMutableBytes(of: &info.psn_account_id) { dst in
                    for i in 0..<min(dst.count, accountData.count) {
                        dst[i] = accountData[i]
                    }
                }

                final class PairBox {
                    var continuation: CheckedContinuation<RegisteredPlayStationConsole, Error>?
                    let name: String
                    let host: String
                    let isPS5: Bool
                    let psnAccountIdBase64: String
                    let store: PlayStationRegistrationStore
                    init(
                        continuation: CheckedContinuation<RegisteredPlayStationConsole, Error>,
                        name: String,
                        host: String,
                        isPS5: Bool,
                        psnAccountIdBase64: String,
                        store: PlayStationRegistrationStore
                    ) {
                        self.continuation = continuation
                        self.name = name
                        self.host = host
                        self.isPS5 = isPS5
                        self.psnAccountIdBase64 = psnAccountIdBase64
                        self.store = store
                    }
                }

                let box = PairBox(
                    continuation: continuation,
                    name: name,
                    host: host,
                    isPS5: isPS5,
                    psnAccountIdBase64: psnAccountIdBase64,
                    store: storeRef
                )
                let boxPtr = Unmanaged.passRetained(box).toOpaque()
                var regist = ChiakiRegist()

                let err = host.withCString { hostPtr -> ChiakiErrorCode in
                    info.host = hostPtr
                    return chiaki_regist_start(&regist, &log, &info, { eventPtr, user in
                        guard let user else { return }
                        let box = Unmanaged<PairBox>.fromOpaque(user).takeRetainedValue()
                        guard let event = eventPtr?.pointee else {
                            box.continuation?.resume(throwing: PlayStationPairingError.failed("Empty registration event"))
                            return
                        }

                        if event.type == CHIAKI_REGIST_EVENT_TYPE_FINISHED_SUCCESS, let hostInfo = event.registered_host?.pointee {
                            var registKeyTuple = hostInfo.rp_regist_key
                            let registKeyData = withUnsafeBytes(of: &registKeyTuple) { Data($0) }
                            let registKeyStr = String(data: registKeyData, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                                ?? registKeyData.map { String(format: "%02x", $0) }.joined()

                            var rpKeyTuple = hostInfo.rp_key
                            let morningData = withUnsafeBytes(of: &rpKeyTuple) { Data($0) }

                            var nickTuple = hostInfo.server_nickname
                            let nick = withUnsafeBytes(of: &nickTuple) { raw -> String in
                                let bytes = raw.prefix { $0 != 0 }
                                return String(bytes: bytes, encoding: .utf8) ?? ""
                            }

                            let reg = RegisteredPlayStationConsole(
                                name: box.name.isEmpty ? (nick.isEmpty ? "PlayStation 5" : nick) : box.name,
                                host: box.host,
                                isPS5: box.isPS5,
                                psnAccountIdBase64: box.psnAccountIdBase64,
                                registKeyHex: registKeyStr,
                                morningBase64: morningData.base64EncodedString()
                            )
                            box.store.upsert(reg)
                            box.continuation?.resume(returning: reg)
                        } else {
                            box.continuation?.resume(throwing: PlayStationPairingError.failed("PS5 pairing failed. Check IP, PSN Account ID, and 8-digit Link Device PIN."))
                        }
                    }, boxPtr)
                }

                if err != CHIAKI_ERR_SUCCESS {
                    let recovered = Unmanaged<PairBox>.fromOpaque(boxPtr).takeRetainedValue()
                    recovered.continuation?.resume(throwing: PlayStationPairingError.failed(String(cString: chiaki_error_string(err))))
                }
            }
        }
    }
}
