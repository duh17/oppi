import CryptoKit
import Darwin
import Foundation

/// A WireGuard interface as a wg-quick `.conf` describes it, after
/// `WireGuardConfigParser` checked it: this device's private key and
/// addresses, and the peers it talks to. Only what the in-app tunnel uses is
/// kept; wg-quick's host-side keys (`PostUp`, `Table`, …) are not.
///
/// The private key and any preshared key are secrets: a configuration is stored
/// only in the Keychain (`WireGuardProfileKeychain`), and its keys print
/// redacted.
struct WireGuardConfiguration: Codable, Hashable, Sendable {
    var privateKey: WireGuardKey
    /// This device's addresses inside the tunnel.
    var addresses: [WireGuardIPPrefix]
    /// Kept as written (servers or search domains); the tunnel does not use them yet.
    var dns: [String]
    var mtu: Int?
    var peers: [Peer]

    struct Peer: Codable, Hashable, Sendable {
        var publicKey: WireGuardKey
        var presharedKey: WireGuardKey?
        var endpoint: WireGuardEndpoint
        /// The addresses this peer routes for.
        var allowedIPs: [WireGuardIPPrefix]
        /// Seconds between keepalives; nil is off.
        var persistentKeepalive: Int?
    }

    /// This device's public key, which the peers know it by.
    var publicKey: WireGuardKey {
        // A `WireGuardKey` is always 32 bytes, the only size X25519 refuses not to take.
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey.rawValue),
              let publicKey = WireGuardKey(rawValue: key.publicKey.rawRepresentation) else {
            preconditionFailure("A 32-byte WireGuard key is a valid X25519 private key")
        }
        return publicKey
    }
}

/// A 32-byte Curve25519 key, written as base64 in a `.conf`. It prints
/// redacted, so a private key cannot reach a log through string
/// interpolation; `base64` is the one way to its text.
struct WireGuardKey: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let rawValue: Data

    init?(rawValue: Data) {
        guard rawValue.count == 32 else { return nil }
        self.rawValue = rawValue
    }

    init?(base64: String) {
        guard let data = Data(base64Encoded: base64) else { return nil }
        self.init(rawValue: data)
    }

    var base64: String { rawValue.base64EncodedString() }

    var description: String { "WireGuardKey(redacted)" }
    var debugDescription: String { description }

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let key = Self(base64: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a 32-byte base64 key"))
        }
        self = key
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(base64)
    }
}

/// An IPv4 or IPv6 address with a prefix length (`10.0.0.2/32`,
/// `fd00::/64`), as `Address` and `AllowedIPs` take them. An address written
/// without one is a single host (`/32`, `/128`), as wg-quick reads it. The
/// address is kept in its canonical form.
struct WireGuardIPPrefix: Codable, Hashable, Sendable, CustomStringConvertible {
    let address: String
    let length: Int
    let isIPv6: Bool

    init?(_ text: String) {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first else { return nil }
        let host = String(first)
        if let v4 = Self.canonical(host, family: AF_INET) {
            address = v4
            isIPv6 = false
        } else if let v6 = Self.canonical(host, family: AF_INET6) {
            address = v6
            isIPv6 = true
        } else {
            return nil
        }
        let maximum = isIPv6 ? 128 : 32
        if parts.count == 2 {
            // Digits only: `Int("+8")` would take a sign.
            guard !parts[1].isEmpty, parts[1].allSatisfy(\.isASCIIDigit),
                  let length = Int(parts[1]), length <= maximum else { return nil }
            self.length = length
        } else {
            length = maximum
        }
    }

    var description: String { "\(address)/\(length)" }

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let prefix = Self(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an IP prefix"))
        }
        self = prefix
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    /// `text` in `family`'s canonical form, or nil when it is not such an address.
    private static func canonical(_ text: String, family: Int32) -> String? {
        var storage = in6_addr()
        guard inet_pton(family, text, &storage) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(family, &storage, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

/// A peer's `host:port`. An IPv6 host is written in brackets (`[fd00::1]:51820`).
struct WireGuardEndpoint: Codable, Hashable, Sendable, CustomStringConvertible {
    let host: String
    let port: Int

    init?(_ text: String) {
        let host: Substring
        let port: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
            port = rest.dropFirst()
        } else {
            guard let colon = text.lastIndex(of: ":") else { return nil }
            host = text[..<colon]
            port = text[text.index(after: colon)...]
            // A bare IPv6 address needs its brackets: its last colon is not a port's.
            guard !host.contains(":") else { return nil }
        }
        guard !host.isEmpty, !host.contains(where: \.isWhitespace),
              !port.isEmpty, port.allSatisfy(\.isASCIIDigit),
              let number = Int(port), (1...65_535).contains(number) else { return nil }
        self.host = String(host)
        self.port = number
    }

    var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
