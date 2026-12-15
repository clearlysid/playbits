#if os(macOS)
import AppKit
#endif
import Foundation

/// Centralized, portable storage for Playbits tokens, credentials, and paired consoles.
/// Lives at `~/Library/Application Support/Playbits` on macOS and `<AppSandbox>/Library/Application Support/Playbits` on iOS/iPadOS.
/// On first launch (e.g. fresh iPad install), automatically seeds any JSON files bundled in `SeedData/`.
enum PlaybitsStorage {
    private static let seedLock = NSLock()
    private static var didSeed = false

    static var dataDirectory: URL {
        let dir: URL
        if let customPath = ProcessInfo.processInfo.environment["PLAYBITS_DATA_DIR"], !customPath.isEmpty {
            dir = URL(fileURLWithPath: (customPath as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = appSupport.appendingPathComponent("Playbits", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        seedBundledDataIfNeeded(into: dir)
        return dir
    }

    static func fileURL(_ filename: String) -> URL {
        dataDirectory.appendingPathComponent(filename)
    }

    static var prettyEncoder: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    private static func seedBundledDataIfNeeded(into dir: URL) {
        seedLock.lock()
        defer { seedLock.unlock() }
        guard !didSeed else { return }
        didSeed = true

        let fm = FileManager.default
        let filenames = [
            "xbox_accounts.json",
            "xbox_auth.json",
            "psn_accounts.json",
            "psn_auth.json",
            "playstation.json",
            "gfn_accounts.json",
            "gfn_auth.json",
            "cf_turn.json",
        ]
        for name in filenames {
            let dest = dir.appendingPathComponent(name)
            guard !fm.fileExists(atPath: dest.path) else { continue }
            let stem = (name as NSString).deletingPathExtension
            let seedURL =
                Bundle.main.url(forResource: stem, withExtension: "json", subdirectory: "SeedData") ??
                Bundle.main.url(forResource: stem, withExtension: "json")
            if let seedURL {
                try? fm.copyItem(at: seedURL, to: dest)
            }
        }
    }

    #if os(macOS)
    @MainActor
    static func openDataFolderInFinder() {
        NSWorkspace.shared.open(dataDirectory)
    }
    #endif
}
