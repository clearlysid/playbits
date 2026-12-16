import Foundation

/// Standalone multi-account Xbox Remote Play (xHome) source talking directly to Xbox Live APIs.
final class XboxStreamSource: StreamSource {
    let platform: ConsolePlatform = .xbox
    let auth = XboxAuthManager()

    private let mapLock = NSLock()
    /// Maps `StreamConsole.id` -> `(serverId, accountId)` so sessions always authenticate with the owning Xbox account.
    private var consoleOwners: [String: (serverId: String, accountId: String)] = [:]

    var isAvailable: Bool { true }
    var statusText: String {
        let count = auth.accounts.count
        if count > 1 {
            return "Xbox Signed In (\(count) accounts)"
        } else if count == 1 {
            return "Xbox Signed In (Direct)"
        }
        return "Xbox Remote Play"
    }

    func fetchConsoles() async throws -> [StreamConsole] {
        let signedInAccounts = auth.accounts
        guard !signedInAccounts.isEmpty else {
            mapLock.withLock { consoleOwners.removeAll() }
            return []
        }

        var discovered: [StreamConsole] = []
        var newOwners: [String: (serverId: String, accountId: String)] = [:]
        var seenConsoleIds: Set<String> = []
        var firstError: Error?

        for account in signedInAccounts {
            // If this account was migrated from legacy xbox_auth.json, resolve its XUID/gamertag first
            let resolvedAccountId = await auth.resolveIdentityIfNeeded(forAccountId: account.accountId)
            let client = XboxSignalingClient(auth: auth, accountId: resolvedAccountId)
            do {
                async let consolesTask = client.fetchConsoles()
                async let presenceTask = fetchXboxPresence(forAccountId: resolvedAccountId)
                let consoles = try await consolesTask
                let presence = await presenceTask
                let ownerDisplay = auth.account(forAccountId: resolvedAccountId)?.displayName ?? account.displayName
                for console in consoles {
                    let uniqueId: String
                    if seenConsoleIds.contains(console.id) {
                        uniqueId = "\(console.id)@\(resolvedAccountId)"
                    } else {
                        uniqueId = console.id
                    }
                    seenConsoleIds.insert(uniqueId)

                    let subtitle: String
                    if signedInAccounts.count > 1 || ownerDisplay != "Xbox Account" {
                        subtitle = "\(ownerDisplay) · \(console.id)"
                    } else {
                        subtitle = console.subtitle
                    }

                    let liveStatus = Self.resolveLiveStatus(powerState: console.powerState, presence: presence)

                    let tagged = StreamConsole(
                        id: uniqueId,
                        name: console.name,
                        model: console.model,
                        platform: .xbox,
                        powerState: console.powerState,
                        subtitle: subtitle,
                        accountId: resolvedAccountId,
                        liveStatus: liveStatus
                    )
                    discovered.append(tagged)
                    newOwners[uniqueId] = (serverId: console.id, accountId: resolvedAccountId)
                }
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }

        mapLock.withLock {
            consoleOwners = newOwners
        }

        if discovered.isEmpty, let firstError {
            throw firstError
        }
        return discovered
    }

    func createSession(for console: StreamConsole) -> StreamSession {
        mapLock.lock()
        let owner = consoleOwners[console.id]
        mapLock.unlock()

        let serverId = owner?.serverId ?? console.id
        let accountId = owner?.accountId ?? console.accountId ?? ""
        let client = XboxSignalingClient(auth: auth, accountId: accountId)
        return XboxWebRTCSession(console: console, serverId: serverId, signaling: client)
    }

    // MARK: - Live Presence

    private struct XboxPresenceInfo {
        let isOnline: Bool
        let activeGame: String?
    }

    private struct XboxPresenceDTO: Decodable {
        struct Device: Decodable {
            struct Title: Decodable {
                let name: String?
                let placement: String?
                let state: String?
            }
            let type: String?
            let titles: [Title]?
        }
        let state: String?
        let devices: [Device]?
    }

    private static let ignoredXboxTitles: Set<String> = [
        "home", "dashboard", "xbox app", "xbox guide", "settings", "microsoft store", "store", "online", ""
    ]

    private func fetchXboxPresence(forAccountId accountId: String) async -> XboxPresenceInfo? {
        guard let authHeader = try? await auth.getXboxLiveAuthHeader(forAccountId: accountId) else {
            return nil
        }
        guard let url = URL(string: "https://userpresence.xboxlive.com/users/me?level=all") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("3", forHTTPHeaderField: "x-xbl-contract-version")
        req.setValue("en-US", forHTTPHeaderField: "Accept-Language")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let dto = try? JSONDecoder().decode(XboxPresenceDTO.self, from: data)
        else { return nil }

        let isOnline = (dto.state ?? "").lowercased() == "online"
        var activeGame: String? = nil

        if isOnline, let devices = dto.devices {
            // Prefer Xbox console devices (Scarlett = Series X/S, XboxOne, Xbox360)
            let consoleDevices = devices.filter {
                let t = ($0.type ?? "").lowercased()
                return t.contains("scarlett") || t.contains("xbox")
            }
            for dev in (consoleDevices.isEmpty ? devices : consoleDevices) {
                if let title = dev.titles?.first(where: { t in
                    let active = (t.state ?? "").lowercased() == "active"
                    let full = (t.placement ?? "").lowercased() == "full"
                    let name = (t.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return active && full && !Self.ignoredXboxTitles.contains(name.lowercased())
                }), let name = title.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    activeGame = name
                    break
                }
            }
        }
        return XboxPresenceInfo(isOnline: isOnline, activeGame: activeGame)
    }

    private static func resolveLiveStatus(powerState: String, presence: XboxPresenceInfo?) -> String {
        let pwr = powerState.lowercased()
        let consoleReachable = (pwr == "on" || pwr == "connectedstandby" || pwr == "standby")
        if let game = presence?.activeGame, !game.isEmpty, pwr == "on" || (presence?.isOnline == true) {
            return "Playing \(game)"
        }
        if consoleReachable || (presence?.isOnline == true) {
            return "Online"
        }
        return "Unavailable"
    }
}
