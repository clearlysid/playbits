import Foundation

public struct RegisteredPlayStationConsole: Identifiable, Codable, Hashable, Sendable {
    public var id: String {
        if let duidHex, !duidHex.isEmpty {
            if !psnAccountIdBase64.isEmpty {
                return "psn:\(duidHex):\(psnAccountIdBase64)"
            }
            return "psn:\(duidHex)"
        }
        return "lan:\(host):\(psnAccountIdBase64)"
    }
    public var name: String
    public var host: String
    public var duidHex: String?           // 32-byte console DUID (64 hex chars) for PSN Internet Remote Play
    public var isPS5: Bool
    public var psnAccountIdBase64: String // 8-byte PSN Account ID (base64)
    public var registKeyHex: String       // 16-byte registration key (hex or ascii)
    public var morningBase64: String      // 16-byte rp-key (base64)

    public init(
        name: String,
        host: String,
        duidHex: String? = nil,
        isPS5: Bool = true,
        psnAccountIdBase64: String,
        registKeyHex: String,
        morningBase64: String
    ) {
        self.name = name
        self.host = host
        self.duidHex = duidHex
        self.isPS5 = isPS5
        self.psnAccountIdBase64 = psnAccountIdBase64
        self.registKeyHex = registKeyHex
        self.morningBase64 = morningBase64
    }
}

/// Persists Playbits' own paired PlayStation consoles under Application Support/Playbits/playstation.json.
final class PlayStationRegistrationStore: @unchecked Sendable {
    private let fileURL: URL

    init() {
        self.fileURL = PlaybitsStorage.fileURL("playstation.json")
    }

    func load() -> [RegisteredPlayStationConsole] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([RegisteredPlayStationConsole].self, from: data)
        else {
            return []
        }
        return list
    }

    func save(_ consoles: [RegisteredPlayStationConsole]) {
        guard let data = try? PlaybitsStorage.prettyEncoder.encode(consoles) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func upsert(_ console: RegisteredPlayStationConsole) {
        var list = load()
        list.removeAll { $0.id == console.id }
        list.append(console)
        save(list)
    }

    func remove(id: String) {
        var list = load()
        list.removeAll { $0.id == id }
        save(list)
    }
}
