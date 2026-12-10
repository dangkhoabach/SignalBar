import Foundation

/// An IPv4 or IPv6 address or network, as a firewall rule's source.
///
/// Parsed with `inet_pton` and written back in canonical form, so the text
/// that ends up in a ufw command is always produced here, never the text
/// someone typed. Host bits are cleared the way ufw clears them
/// (`203.0.113.5/24` is stored as `203.0.113.0/24`), and a full-length
/// prefix is dropped, so a rule read back from the server compares equal
/// to the one that was sent.
public struct FirewallAddress: Equatable, Sendable {
    public let family: FirewallFamily
    let bytes: [UInt8]
    public let prefixLength: Int

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= 2 else { return nil }

        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, parts[0], &v4) == 1 {
            family = .ipv4
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, parts[0], &v6) == 1 {
            family = .ipv6
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
        let maxLength = bytes.count * 8
        if parts.count == 2 {
            guard let length = Int(parts[1]), String(length) == parts[1], (0...maxLength).contains(length) else { return nil }
            prefixLength = length
        } else {
            prefixLength = maxLength
        }
    }

    private init(family: FirewallFamily, bytes: [UInt8], prefixLength: Int) {
        self.family = family
        self.bytes = bytes
        self.prefixLength = prefixLength
    }

    /// `0.0.0.0/0`, `::/0` and the word `any`, as ufw writes "anywhere".
    public static func isAny(_ text: String) -> Bool {
        text == "any" || text == "0.0.0.0/0" || text == "::/0"
    }

    private var network: [UInt8] {
        bytes.enumerated().map { index, byte in
            let bitsInByte = max(0, min(8, prefixLength - index * 8))
            return bitsInByte == 0 ? 0 : byte & UInt8(truncatingIfNeeded: 0xFF << (8 - bitsInByte))
        }
    }

    public var canonical: String {
        let address = Self.format(network, family: family)
        return prefixLength == bytes.count * 8 ? address : "\(address)/\(prefixLength)"
    }

    public func contains(_ other: FirewallAddress) -> Bool {
        guard other.family == family, other.prefixLength >= prefixLength else { return false }
        return FirewallAddress(family: family, bytes: other.bytes, prefixLength: prefixLength).network == network
    }

    private static func format(_ bytes: [UInt8], family: FirewallFamily) -> String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var bytes = bytes
        let result = bytes.withUnsafeMutableBytes { raw in
            inet_ntop(family == .ipv4 ? AF_INET : AF_INET6, raw.baseAddress, &buffer, socklen_t(buffer.count))
        }
        guard result != nil else { return "" }
        return String(cString: buffer)
    }
}
