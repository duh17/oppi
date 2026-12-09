import Foundation

/// Why a pasted `.conf` cannot be used, in words a person can act on: the line
/// and the key it is about, when there is one.
struct WireGuardConfigError: LocalizedError, Equatable, Sendable {
    /// The 1-based line the problem is on; nil for something missing.
    let line: Int?
    /// The key as written, when the problem is one key's.
    let key: String?
    let reason: String

    var errorDescription: String? {
        line.map { String(localized: "Line \($0): \(reason)") } ?? reason
    }
}

/// Reads a wg-quick `.conf`: one `[Interface]` and one or more `[Peer]`
/// sections of `Key = Value` lines. Keys are case-insensitive, whitespace
/// around them and blank lines do not matter, and `#` or `;` starts a comment.
///
/// wg-quick's own keys that act on a computer's network (`PostUp`, `Table`,
/// `ListenPort`, …) do not apply here: they are skipped and reported in
/// `ignoredKeys`. Any other key Oppi does not know is an error, so a typo
/// never silently drops a setting.
enum WireGuardConfigParser {
    struct Parsed: Equatable, Sendable {
        var configuration: WireGuardConfiguration
        /// The wg-quick keys the configuration had and Oppi skipped, once each,
        /// in the order they first appeared.
        var ignoredKeys: [String]
    }

    /// wg-quick's `[Interface]` keys that are not the tunnel's, by their
    /// lowercased name, with the spelling the docs use.
    private static let ignoredInterfaceKeys: [String: String] = [
        "postup": "PostUp", "postdown": "PostDown", "preup": "PreUp", "predown": "PreDown",
        "table": "Table", "saveconfig": "SaveConfig", "fwmark": "FwMark", "listenport": "ListenPort",
    ]

    private enum Section { case interface, peer }

    private struct PeerDraft {
        let line: Int
        var publicKey: WireGuardKey?
        var presharedKey: WireGuardKey?
        var endpoint: WireGuardEndpoint?
        var allowedIPs: [WireGuardIPPrefix] = []
        var persistentKeepalive: Int?
        var seen: Set<String> = []
    }

    static func parse(_ text: String) throws -> Parsed {
        var section: Section?
        var hasInterface = false
        var interfaceSeen: Set<String> = []
        var privateKey: WireGuardKey?
        var addresses: [WireGuardIPPrefix] = []
        var dns: [String] = []
        var mtu: Int?
        var peers: [PeerDraft] = []
        var ignored: [String] = []

        // A file saved by some editors starts with a byte-order mark, which is not text.
        let unmarked = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : Substring(text)
        // "\r\n" is one Character, so lines split on it only once it is "\n".
        let lines = unmarked.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        for (index, rawLine) in lines.enumerated() {
            let number = index + 1
            let uncommented = rawLine.firstIndex { $0 == "#" || $0 == ";" }.map { rawLine[..<$0] } ?? rawLine
            let line = uncommented.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("[") {
                guard line.hasSuffix("]") else {
                    throw WireGuardConfigError(line: number, key: nil, reason: String(localized: "A section header looks like [Interface] or [Peer]."))
                }
                let name = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                switch name.lowercased() {
                case "interface":
                    guard !hasInterface else {
                        throw WireGuardConfigError(line: number, key: nil, reason: String(localized: "There can be only one [Interface] section."))
                    }
                    hasInterface = true
                    section = .interface
                case "peer":
                    peers.append(PeerDraft(line: number))
                    section = .peer
                default:
                    throw WireGuardConfigError(line: number, key: nil, reason: String(localized: "Unknown section [\(name)]."))
                }
                continue
            }

            guard let equals = line.firstIndex(of: "=") else {
                throw WireGuardConfigError(line: number, key: nil, reason: String(localized: "Expected Key = Value."))
            }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let name = key.lowercased()
            guard !key.isEmpty else {
                throw WireGuardConfigError(line: number, key: nil, reason: String(localized: "Expected Key = Value."))
            }
            guard let section else {
                throw WireGuardConfigError(line: number, key: key, reason: String(localized: "\(key) must be inside [Interface] or [Peer]."))
            }

            if section == .interface, let canonical = ignoredInterfaceKeys[name] {
                if !ignored.contains(canonical) { ignored.append(canonical) }
                continue
            }
            guard !value.isEmpty else {
                throw WireGuardConfigError(line: number, key: key, reason: String(localized: "\(key) has no value."))
            }

            switch section {
            case .interface:
                guard ["privatekey", "address", "dns", "mtu"].contains(name) else {
                    throw unknownKey(key, in: "[Interface]", line: number)
                }
                // Address and DNS may repeat; wg-quick adds them up.
                if name == "privatekey" || name == "mtu" {
                    guard interfaceSeen.insert(name).inserted else { throw duplicate(key, line: number) }
                }
                switch name {
                case "privatekey":
                    privateKey = try self.key(value, named: key, line: number)
                case "address":
                    addresses += try prefixes(value, named: key, line: number)
                case "dns":
                    dns += list(value)
                default:
                    guard let bytes = Int(value), (576...65_535).contains(bytes) else {
                        throw WireGuardConfigError(line: number, key: key, reason: String(localized: "\(key) must be a number from 576 to 65535."))
                    }
                    mtu = bytes
                }
            case .peer:
                guard ["publickey", "presharedkey", "endpoint", "allowedips", "persistentkeepalive"].contains(name) else {
                    throw unknownKey(key, in: "[Peer]", line: number)
                }
                var peer = peers[peers.count - 1]
                if name != "allowedips" {
                    guard peer.seen.insert(name).inserted else { throw duplicate(key, line: number) }
                }
                switch name {
                case "publickey":
                    peer.publicKey = try self.key(value, named: key, line: number)
                case "presharedkey":
                    peer.presharedKey = try self.key(value, named: key, line: number)
                case "endpoint":
                    guard let endpoint = WireGuardEndpoint(value) else {
                        throw WireGuardConfigError(line: number, key: key, reason: String(localized: "\(key) must be host:port, or [IPv6 address]:port."))
                    }
                    peer.endpoint = endpoint
                case "allowedips":
                    peer.allowedIPs += try prefixes(value, named: key, line: number)
                default:
                    if value.lowercased() == "off" {
                        peer.persistentKeepalive = nil
                    } else {
                        guard let seconds = Int(value), (0...65_535).contains(seconds) else {
                            throw WireGuardConfigError(line: number, key: key, reason: String(localized: "\(key) must be off or a number of seconds from 0 to 65535."))
                        }
                        peer.persistentKeepalive = seconds == 0 ? nil : seconds
                    }
                }
                peers[peers.count - 1] = peer
            }
        }

        guard hasInterface else {
            throw WireGuardConfigError(line: nil, key: nil, reason: String(localized: "The configuration has no [Interface] section."))
        }
        guard let privateKey else {
            throw WireGuardConfigError(line: nil, key: "PrivateKey", reason: String(localized: "[Interface] has no PrivateKey."))
        }
        guard !addresses.isEmpty else {
            throw WireGuardConfigError(line: nil, key: "Address", reason: String(localized: "[Interface] has no Address."))
        }
        guard !peers.isEmpty else {
            throw WireGuardConfigError(line: nil, key: nil, reason: String(localized: "The configuration has no [Peer] section."))
        }
        let finished = try peers.map { peer in
            guard let publicKey = peer.publicKey else {
                throw WireGuardConfigError(line: peer.line, key: "PublicKey", reason: String(localized: "This [Peer] has no PublicKey."))
            }
            guard let endpoint = peer.endpoint else {
                throw WireGuardConfigError(line: peer.line, key: "Endpoint", reason: String(localized: "This [Peer] has no Endpoint."))
            }
            return WireGuardConfiguration.Peer(
                publicKey: publicKey,
                presharedKey: peer.presharedKey,
                endpoint: endpoint,
                allowedIPs: peer.allowedIPs,
                persistentKeepalive: peer.persistentKeepalive
            )
        }
        return Parsed(
            configuration: WireGuardConfiguration(
                privateKey: privateKey, addresses: addresses, dns: dns, mtu: mtu, peers: finished
            ),
            ignoredKeys: ignored
        )
    }

    private static func key(_ value: String, named key: String, line: Int) throws -> WireGuardKey {
        guard let parsed = WireGuardKey(base64: value) else {
            throw WireGuardConfigError(line: line, key: key, reason: String(localized: "\(key) must be a 32-byte key in base64."))
        }
        return parsed
    }

    private static func prefixes(_ value: String, named key: String, line: Int) throws -> [WireGuardIPPrefix] {
        try list(value).map { item in
            guard let prefix = WireGuardIPPrefix(item) else {
                throw WireGuardConfigError(line: line, key: key, reason: String(localized: "\u{201C}\(item)\u{201D} in \(key) is not an IP address or range."))
            }
            return prefix
        }
    }

    private static func list(_ value: String) -> [String] {
        value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func unknownKey(_ key: String, in section: String, line: Int) -> WireGuardConfigError {
        WireGuardConfigError(line: line, key: key, reason: String(localized: "Unknown key \(key) in \(section)."))
    }

    private static func duplicate(_ key: String, line: Int) -> WireGuardConfigError {
        WireGuardConfigError(line: line, key: key, reason: String(localized: "\(key) appears more than once."))
    }
}
