import Foundation

/// Decodes an Xbox Teredo IPv6 address (2001:0:...) into its underlying public IPv4 address and UDP port.
struct XboxTeredo {
    let ipv4Address: String
    let ipv4Port: UInt16

    init?(ipv6Address: String) {
        let parts = ipv6Address.split(separator: ":").map(String.init)
        guard parts.count >= 8, parts[0].lowercased() == "2001" else {
            return nil
        }

        let portHex = String(repeating: "0", count: max(0, 4 - parts[5].count)) + parts[5]
        let ipHiHex = String(repeating: "0", count: max(0, 4 - parts[6].count)) + parts[6]
        let ipLoHex = String(repeating: "0", count: max(0, 4 - parts[7].count)) + parts[7]
        let ipv4Hex = ipHiHex + ipLoHex

        guard
            ipv4Hex.count == 8,
            let rawPort = UInt16(portHex, radix: 16),
            let b1 = UInt8(ipv4Hex.prefix(2), radix: 16),
            let b2 = UInt8(ipv4Hex.dropFirst(2).prefix(2), radix: 16),
            let b3 = UInt8(ipv4Hex.dropFirst(4).prefix(2), radix: 16),
            let b4 = UInt8(ipv4Hex.dropFirst(6).prefix(2), radix: 16)
        else {
            return nil
        }

        self.ipv4Address = "\(b1 ^ 0xFF).\(b2 ^ 0xFF).\(b3 ^ 0xFF).\(b4 ^ 0xFF)"
        self.ipv4Port = rawPort ^ 0xFFFF
    }
}
