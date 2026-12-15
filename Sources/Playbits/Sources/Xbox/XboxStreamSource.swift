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
                let consoles = try await client.fetchConsoles()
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

                    let tagged = StreamConsole(
                        id: uniqueId,
                        name: console.name,
                        model: console.model,
                        platform: .xbox,
                        powerState: console.powerState,
                        subtitle: subtitle,
                        accountId: resolvedAccountId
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
}
